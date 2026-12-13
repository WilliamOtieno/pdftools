//! Private keys for signing: RSA keys (PKCS #1 or PKCS #8, 2048 to 4096
//! bits) and EC P-256/P-384 keys (SEC1 or PKCS #8), in PEM or DER, plain or
//! password-protected (encrypted PKCS #8, traditional OpenSSL PEM
//! encryption, PKCS #12); RSA PKCS #1 v1.5 signatures computed with the
//! CRT, and ECDSA.

const std = @import("std");
const Allocator = std.mem.Allocator;
const der = @import("der.zig");
const x509 = @import("x509.zig");
const pbe = @import("pbe.zig");
const pkcs12 = @import("pkcs12.zig");
const Curve = x509.Curve;
const HashAlg = x509.HashAlg;

pub const Error = error{
    InvalidKey,
    /// The key is encrypted and no password was given (the empty password
    /// was tried).
    PasswordRequired,
    WrongPassword,
    /// A PKCS #12 file that the password decrypts but whose MAC does not
    /// match: damaged or altered.
    MacMismatch,
    /// An encryption or MAC algorithm, or a PKCS #12 mode, not supported.
    UnsupportedEncryption,
    /// The file asks for more key-derivation iterations than allowed.
    TooManyIterations,
    UnsupportedKey,
    KeyTooSmall,
    KeyTooLarge,
} || Allocator.Error;

/// Passwords longer than this are refused (as wrong) instead of hashed.
pub const max_password_len = 1024;

pub const PrivateKey = union(enum) {
    rsa: Rsa,
    ec: Ec,

    pub const Rsa = struct {
        n: []const u8,
        e: []const u8,
        d: []const u8,
        p: []const u8,
        q: []const u8,
        dp: []const u8,
        dq: []const u8,
        qinv: []const u8,
    };

    pub const Ec = struct {
        curve: Curve,
        /// Secret scalar, big-endian, the curve's scalar length.
        d: []const u8,
    };

    /// Overwrite the secret parts, which point into memory `load`
    /// allocated (or into the text it was given, when that was DER), once
    /// the key is no longer needed.
    pub fn wipe(k: *const PrivateKey) void {
        switch (k.*) {
            .rsa => |r| for ([_][]const u8{ r.d, r.p, r.q, r.dp, r.dq, r.qinv }) |part| std.crypto.secureZero(u8, @constCast(part)),
            .ec => |e| std.crypto.secureZero(u8, @constCast(e.d)),
        }
    }

    /// The signature algorithm used with SHA-256.
    pub fn scheme(k: PrivateKey) x509.Scheme {
        return switch (k) {
            .rsa => .{ .rsa_pkcs1 = .sha256 },
            .ec => .{ .ecdsa = .sha256 },
        };
    }

    /// Upper bound of the signature length in bytes.
    pub fn maxSignatureLen(k: PrivateKey) usize {
        return switch (k) {
            .rsa => |r| r.n.len,
            .ec => |e| switch (e.curve) {
                .p256 => x509.EcdsaP256.Signature.der_encoded_length_max,
                .p384 => x509.EcdsaP384.Signature.der_encoded_length_max,
            },
        };
    }

    /// Whether `pk` (from a certificate) is this key's public half.
    pub fn matches(k: PrivateKey, pk: x509.PublicKey) bool {
        switch (k) {
            .rsa => |r| return pk == .rsa and std.mem.eql(u8, pk.rsa.n, r.n) and std.mem.eql(u8, pk.rsa.e, r.e),
            .ec => |e| {
                if (pk != .ec or pk.ec.curve != e.curve) return false;
                return switch (e.curve) {
                    .p256 => ecMatches(x509.EcdsaP256, e.d, pk.ec.point),
                    .p384 => ecMatches(x509.EcdsaP384, e.d, pk.ec.point),
                };
            },
        }
    }

    /// Sign a SHA-256 `digest`. `io` provides the ECDSA noise.
    pub fn sign(k: PrivateKey, a: Allocator, io: std.Io, digest: []const u8) (Error || error{SigningFailed})![]u8 {
        switch (k) {
            .rsa => |r| {
                const em = try a.alloc(u8, r.n.len);
                x509.pkcs1Encode(em, .sha256, digest) catch return error.KeyTooSmall;
                return rsaSign(a, r, em);
            },
            .ec => |e| return switch (e.curve) {
                .p256 => ecdsaSign(x509.EcdsaP256, a, io, e.d, digest),
                .p384 => ecdsaSign(x509.EcdsaP384, a, io, e.d, digest),
            },
        }
    }
};

fn ecMatches(comptime E: type, d: []const u8, point: []const u8) bool {
    const sk = E.SecretKey.fromBytes(d[0..E.SecretKey.encoded_length].*) catch return false;
    const kp = E.KeyPair.fromSecretKey(sk) catch return false;
    const pk = E.PublicKey.fromSec1(point) catch return false;
    return std.mem.eql(u8, &kp.public_key.toUncompressedSec1(), &pk.toUncompressedSec1());
}

fn ecdsaSign(comptime E: type, a: Allocator, io: std.Io, d: []const u8, digest: []const u8) (Error || error{SigningFailed})![]u8 {
    const sk = E.SecretKey.fromBytes(d[0..E.SecretKey.encoded_length].*) catch return error.InvalidKey;
    const kp = E.KeyPair.fromSecretKey(sk) catch return error.InvalidKey;
    var noise: [E.noise_length]u8 = undefined;
    io.random(&noise);
    const sig = kp.signPrehashed(x509.ecdsaInput(E, digest), noise) catch return error.SigningFailed;
    var buf: [E.Signature.der_encoded_length_max]u8 = undefined;
    return a.dupe(u8, sig.toDer(&buf));
}

const Modulus = std.crypto.ff.Modulus(4096);
const Uint = std.crypto.ff.Uint(4096);

/// m^d mod n through the CRT, checked against the public exponent so a
/// fault cannot leak the key.
fn rsaSign(a: Allocator, k: PrivateKey.Rsa, em: []const u8) (Error || error{SigningFailed})![]u8 {
    const n = Modulus.fromBytes(k.n, .big) catch return error.InvalidKey;
    const p = Modulus.fromBytes(k.p, .big) catch return error.InvalidKey;
    const q = Modulus.fromBytes(k.q, .big) catch return error.InvalidKey;
    const m_int = Uint.fromBytes(em, .big) catch return error.InvalidKey;
    const m = Modulus.Fe.fromBytes(n, em, .big) catch return error.InvalidKey;

    const s1 = p.powWithEncodedExponent(p.reduce(m_int), k.dp, .big) catch return error.InvalidKey;
    const s2 = q.powWithEncodedExponent(q.reduce(m_int), k.dq, .big) catch return error.InvalidKey;
    // h = qinv (s1 - s2) mod p; s = s2 + h q.
    const qinv = Modulus.Fe.fromBytes(p, k.qinv, .big) catch return error.InvalidKey;
    const h = p.mul(p.sub(s1, p.reduce(s2.v)), qinv);
    var buf: [512]u8 = undefined;
    const hb = buf[0..k.p.len];
    h.toBytes(hb, .big) catch return error.SigningFailed;
    const h_n = Modulus.Fe.fromBytes(n, hb, .big) catch return error.SigningFailed;
    const q_n = Modulus.Fe.fromBytes(n, k.q, .big) catch return error.InvalidKey;
    const s2b = buf[0..k.q.len];
    s2.toBytes(s2b, .big) catch return error.SigningFailed;
    const s2_n = Modulus.Fe.fromBytes(n, s2b, .big) catch return error.SigningFailed;
    const s = n.add(s2_n, n.mul(h_n, q_n));

    const check = n.powWithEncodedPublicExponent(s, k.e, .big) catch return error.InvalidKey;
    if (!check.eql(m)) return error.SigningFailed;
    const out = try a.alloc(u8, k.n.len);
    s.toBytes(out, .big) catch return error.SigningFailed;
    return out;
}

// Parsing

/// Read a private key from PEM text or DER, unencrypted (see `load`).
pub fn parse(a: Allocator, text: []const u8) Error!PrivateKey {
    return (try load(a, text, null)).key;
}

/// A key file's private key and the certificates it carries.
pub const Bundle = struct {
    key: PrivateKey,
    /// DER of the PEM CERTIFICATE blocks or PKCS #12 certificate bags; the
    /// certificate of the key first when there is one.
    certs: []const []const u8,
};

/// Read the private key, and any certificates, of a key file: PEM (PKCS #1,
/// SEC1, PKCS #8, encrypted PKCS #8, traditional "Proc-Type: 4,ENCRYPTED"),
/// DER (the same, unlabeled) or PKCS #12. `password` (null: none given)
/// opens an encrypted key; without one the empty password is tried, and
/// error.PasswordRequired returned if it fails. Every allocation is made
/// in `a`, decrypted key material included: give an arena that the
/// caller clears (the server's zeroes freed memory).
pub fn load(a: Allocator, text: []const u8, password: ?[]const u8) Error!Bundle {
    if (password) |p| if (p.len > max_password_len) return error.WrongPassword;
    if (pkcs12.looksLikePfx(text)) return loadPkcs12(a, text, password);
    const blocks = der.pemBlocks(a, text) catch return error.InvalidKey;
    var key: ?PrivateKey = null;
    var certs: std.ArrayList([]const u8) = .empty;
    for (blocks) |b| {
        if (std.mem.eql(u8, b.label, "CERTIFICATE") or std.mem.eql(u8, b.label, "TRUSTED CERTIFICATE")) {
            try certs.append(a, b.der);
        } else if (key == null and (std.mem.endsWith(u8, b.label, "PRIVATE KEY") or b.label.len == 0)) {
            key = try keyBlock(a, b, password);
        }
    }
    const k = key orelse return error.InvalidKey;
    return .{ .key = k, .certs = try ownFirst(a, k, certs.items) };
}

/// `certs` with the first whose public key is `k`'s moved to the front.
fn ownFirst(a: Allocator, k: PrivateKey, certs: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.dupe([]const u8, certs);
    for (out, 0..) |c, i| {
        const cert = x509.Certificate.parse(c) catch continue;
        if (!k.matches(cert.public_key)) continue;
        std.mem.copyBackwards([]const u8, out[1 .. i + 1], out[0..i]);
        out[0] = c;
        break;
    }
    return out;
}

fn loadPkcs12(a: Allocator, bytes: []const u8, password: ?[]const u8) Error!Bundle {
    const contents = try pkcs12.parse(a, bytes, password);
    // The key whose certificate is in the file, else the first.
    var key: ?PrivateKey = null;
    var used: ?usize = null;
    // The decrypted keys that are not used are wiped.
    defer for (contents.keys, 0..) |pki, i| if (used != i) std.crypto.secureZero(u8, @constCast(pki));
    for (contents.keys, 0..) |pki, i| {
        const k = parsePkcs8(a, pki) catch |err| {
            if (key == null and contents.keys.len == 1) return err;
            continue;
        };
        if (key == null) {
            key = k;
            used = i;
        }
        for (contents.certs) |c| {
            const cert = x509.Certificate.parse(c) catch continue;
            if (k.matches(cert.public_key)) {
                used = i;
                return .{ .key = k, .certs = try ownFirst(a, k, contents.certs) };
            }
        }
    }
    const k = key orelse return error.InvalidKey;
    return .{ .key = k, .certs = try ownFirst(a, k, contents.certs) };
}

/// One PEM (or unlabeled DER) block holding a private key.
fn keyBlock(a: Allocator, b: der.PemBlock, password: ?[]const u8) Error!PrivateKey {
    var budget: pbe.Budget = .{};
    const pw = password orelse "";
    if (std.mem.eql(u8, b.label, "ENCRYPTED PRIVATE KEY") or (b.label.len == 0 and isEncryptedPkcs8(b.der))) {
        return decryptPkcs8(a, b.der, pw, &budget) catch |err| wrong(password, err);
    }
    if (std.mem.indexOf(u8, b.headers, "ENCRYPTED") != null and std.mem.indexOf(u8, b.headers, "Proc-Type:") != null) {
        const buf = try a.dupe(u8, b.der);
        const plain = pbe.decryptPem(b.headers, buf, pw, &budget) catch |err| return wrong(password, err);
        return plainKey(a, b.label, plain) catch |err| {
            std.crypto.secureZero(u8, buf);
            return switch (err) {
                // Valid padding by chance under a wrong password.
                error.InvalidKey => wrong(password, error.WrongPassword),
                else => |e| e,
            };
        };
    }
    return plainKey(a, b.label, b.der);
}

/// Without a password only the empty one was tried: a wrong guess means
/// a password is needed.
fn wrong(password: ?[]const u8, err: Error) Error {
    return if (password == null and err == error.WrongPassword) error.PasswordRequired else err;
}

fn plainKey(a: Allocator, label: []const u8, bytes: []const u8) Error!PrivateKey {
    if (std.mem.eql(u8, label, "RSA PRIVATE KEY")) return parseRsa(bytes);
    if (std.mem.eql(u8, label, "EC PRIVATE KEY")) return parseSec1(a, bytes, null);
    return parsePkcs8(a, bytes);
}

/// EncryptedPrivateKeyInfo: SEQUENCE { SEQUENCE { OID, ... }, OCTET STRING }.
fn isEncryptedPkcs8(bytes: []const u8) bool {
    const top = der.parse(bytes) catch return false;
    var r = top.reader();
    const alg = r.expect(der.tag.sequence) catch return false;
    _ = alg.child(der.tag.oid) catch return false;
    return r.peekTag() == der.tag.octet_string;
}

fn decryptPkcs8(a: Allocator, bytes: []const u8, pw: []const u8, budget: *pbe.Budget) Error!PrivateKey {
    const top = der.parse(bytes) catch return error.InvalidKey;
    var r = top.reader();
    const alg = r.expect(der.tag.sequence) catch return error.InvalidKey;
    const enc = r.expect(der.tag.octet_string) catch return error.InvalidKey;
    const bmp = try pbe.bmpString(a, pw, false);
    defer std.crypto.secureZero(u8, bmp);
    const plain = try pbe.decrypt(a, alg, enc.body, .{ .utf8 = pw, .bmp = bmp }, budget);
    return parsePkcs8(a, plain) catch |err| {
        std.crypto.secureZero(u8, plain);
        return switch (err) {
            error.InvalidKey => error.WrongPassword,
            else => |e| e,
        };
    };
}

fn parsePkcs8(a: Allocator, bytes: []const u8) Error!PrivateKey {
    const top = der.parse(bytes) catch return error.InvalidKey;
    var r = top.reader();
    const first = r.next() catch return error.InvalidKey;
    if (first.tag != der.tag.integer) return error.InvalidKey;
    // Unlabeled DER may also be PKCS #1 (INTEGER after the version) or SEC1
    // (OCTET STRING after it).
    if (r.peekTag() == der.tag.integer) return parseRsa(bytes);
    if (r.peekTag() == der.tag.octet_string) return parseSec1(a, bytes, null);
    const alg = r.expect(der.tag.sequence) catch return error.InvalidKey;
    const key = r.expect(der.tag.octet_string) catch return error.InvalidKey;
    var ar = alg.reader();
    const o = ar.expect(der.tag.oid) catch return error.InvalidKey;
    if (o.isOid(x509.oids.rsa_encryption)) return parseRsa(key.body);
    if (o.isOid(x509.oids.ec_public_key)) {
        const params = ar.expect(der.tag.oid) catch return error.UnsupportedKey;
        const curve = Curve.fromOid(params.body) orelse return error.UnsupportedKey;
        return parseSec1(a, key.body, curve);
    }
    return error.UnsupportedKey;
}

fn parseRsa(bytes: []const u8) Error!PrivateKey {
    const top = der.parse(bytes) catch return error.InvalidKey;
    var r = top.reader();
    var fields: [9][]const u8 = undefined;
    for (&fields) |*f| {
        const e = r.expect(der.tag.integer) catch return error.InvalidKey;
        f.* = e.unsignedInt() catch return error.InvalidKey;
    }
    const k: PrivateKey.Rsa = .{
        .n = fields[1],
        .e = fields[2],
        .d = fields[3],
        .p = fields[4],
        .q = fields[5],
        .dp = fields[6],
        .dq = fields[7],
        .qinv = fields[8],
    };
    var bits = k.n.len * 8;
    if (k.n.len > 0) bits -= @clz(k.n[0]);
    if (bits < 2048) return error.KeyTooSmall;
    if (bits > 4096) return error.KeyTooLarge;
    if (k.e.len > 8 or k.p.len > k.n.len or k.q.len > k.n.len) return error.InvalidKey;
    return .{ .rsa = k };
}

/// ECPrivateKey (RFC 5915). `curve` comes from the PKCS #8 wrapper when
/// the inner structure omits its parameters.
fn parseSec1(a: Allocator, bytes: []const u8, curve_in: ?Curve) Error!PrivateKey {
    const top = der.parse(bytes) catch return error.InvalidKey;
    var r = top.reader();
    _ = r.expect(der.tag.integer) catch return error.InvalidKey;
    const d = r.expect(der.tag.octet_string) catch return error.InvalidKey;
    var curve = curve_in;
    if (r.optional(der.tag.context(0, true)) catch return error.InvalidKey) |params| {
        const o = params.child(der.tag.oid) catch return error.UnsupportedKey;
        curve = Curve.fromOid(o.body) orelse return error.UnsupportedKey;
    }
    const c = curve orelse return error.UnsupportedKey;
    if (d.body.len > c.scalarLen() or d.body.len == 0) return error.InvalidKey;
    // Left-pad to the scalar length (some encoders drop leading zeros).
    const padded = try a.alloc(u8, c.scalarLen());
    @memset(padded, 0);
    @memcpy(padded[padded.len - d.body.len ..], d.body);
    return .{ .ec = .{ .curve = c, .d = padded } };
}

/// A file of tests/fixtures/sign (see make.sh there), or null when the
/// tests do not run from the repository root.
pub fn readFixture(a: Allocator, name: []const u8) ?[]u8 {
    const io = std.testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/sign", .{}) catch return null;
    defer dir.close(io);
    const bytes = dir.readFileAlloc(io, name, a, .unlimited) catch return null;
    // The test keys are stored as "TESTING KEY" PEM blocks so that secret
    // scanners don't take them for real keys (tests/fixtures/sign/make.sh).
    if (std.mem.endsWith(u8, name, ".key")) {
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, bytes, i, "TESTING KEY-----")) |at| : (i = at + 1) {
            @memcpy(bytes[at..][0.."PRIVATE".len], "PRIVATE");
        }
    }
    return bytes;
}

test "fixture keys sign and match their certificates" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pairs = [_][2][]const u8{
        .{ "signer-rsa.key", "signer-rsa.pem" },
        .{ "signer-rsa-pkcs1.key", "signer-rsa.pem" },
        .{ "signer-ec.key", "signer-ec.pem" },
        .{ "signer-ec-pkcs8.key", "signer-ec.pem" },
        .{ "signer-p384.key", "signer-p384.pem" },
        .{ "self.key", "self.pem" },
    };
    for (pairs) |pair| {
        const key_text = readFixture(a, pair[0]) orelse return error.SkipZigTest;
        const k = try parse(a, key_text);
        const cert = try x509.Certificate.parse((try der.pemBlocks(a, readFixture(a, pair[1]).?))[0].der);
        try t.expect(k.matches(cert.public_key));
        var out: [HashAlg.max_len]u8 = undefined;
        const d = HashAlg.sha256.digest(&.{pair[0]}, &out);
        const sig = try k.sign(a, t.io, d);
        try t.expect(sig.len <= k.maxSignatureLen());
        try x509.verifyDigest(cert.public_key, k.scheme(), .sha256, d, sig);
        d[0] ^= 1;
        try t.expectError(error.BadSignature, x509.verifyDigest(cert.public_key, k.scheme(), .sha256, d, sig));
    }
    // The RSA key is not the EC certificate's.
    const rsa = try parse(a, readFixture(a, "signer-rsa.key").?);
    const ec_cert = try x509.Certificate.parse((try der.pemBlocks(a, readFixture(a, "signer-ec.pem").?))[0].der);
    try t.expect(!rsa.matches(ec_cert.public_key));
    try t.expectError(error.PasswordRequired, parse(a, readFixture(a, "encrypted.key").?));
    try t.expectError(error.PasswordRequired, parse(a, readFixture(a, "signer.p12").?));
}

test "password-protected keys and PKCS #12 files" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { file: []const u8, cert: []const u8, certs: usize }{
        .{ .file = "encrypted.key", .cert = "signer-ec.pem", .certs = 0 },
        .{ .file = "encrypted-legacy.key", .cert = "signer-rsa.pem", .certs = 0 },
        .{ .file = "encrypted-rsa-aes128.key", .cert = "signer-rsa.pem", .certs = 0 },
        .{ .file = "encrypted-p384-aes256.key", .cert = "signer-p384.pem", .certs = 0 },
        .{ .file = "encrypted-ec-des3.key", .cert = "signer-ec.pem", .certs = 0 },
        .{ .file = "signer.p12", .cert = "signer-rsa.pem", .certs = 1 },
        .{ .file = "signer-legacy.p12", .cert = "signer-rsa.pem", .certs = 2 },
        .{ .file = "signer-ec.p12", .cert = "signer-ec.pem", .certs = 3 },
        .{ .file = "signer-pbmac1.p12", .cert = "signer-ec.pem", .certs = 1 },
    };
    for (cases) |c| {
        errdefer std.debug.print("fixture {s}\n", .{c.file});
        const bytes = readFixture(a, c.file) orelse return error.SkipZigTest;
        const cert_der = (try der.pemBlocks(a, readFixture(a, c.cert).?))[0].der;
        const cert = try x509.Certificate.parse(cert_der);
        try t.expectError(error.PasswordRequired, load(a, bytes, null));
        try t.expectError(error.WrongPassword, load(a, bytes, "Secret"));
        const b = try load(a, bytes, "secret");
        try t.expect(b.key.matches(cert.public_key));
        try t.expectEqual(c.certs, b.certs.len);
        // The key's own certificate comes first, the chain after it.
        if (c.certs > 0) try t.expectEqualSlices(u8, cert_der, b.certs[0]);
        var out: [HashAlg.max_len]u8 = undefined;
        const d = HashAlg.sha256.digest(&.{c.file}, &out);
        try x509.verifyDigest(cert.public_key, b.key.scheme(), .sha256, d, try b.key.sign(a, t.io, d));
    }
    // An empty password opens without one.
    const nopass = readFixture(a, "signer-nopass.p12") orelse return error.SkipZigTest;
    _ = try load(a, nopass, null);
    _ = try load(a, nopass, "");
    try t.expectError(error.WrongPassword, load(a, nopass, "secret"));
}

test "damaged PKCS #12 files and encrypted keys fail cleanly" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "signer-ec.p12", "signer-legacy.p12" }) |name| {
        const good = readFixture(a, name) orelse return error.SkipZigTest;
        // MacData ends with the digest, an 8-byte salt and the count 2048:
        // change the digest's last byte.
        const bad = try a.dupe(u8, good);
        try t.expectEqualSlices(u8, &.{ 0x04, 0x08 }, bad[bad.len - 14 ..][0..2]);
        bad[bad.len - 15] ^= 1;
        try t.expectError(error.MacMismatch, load(a, bad, "secret"));
        // Without the password it cannot tell damage from a password.
        try t.expectError(error.PasswordRequired, load(a, bad, null));
        // Truncations and flipped bytes give errors, never crashes.
        var len: usize = 0;
        while (len < good.len) : (len += 37) {
            if (load(a, good[0..len], "secret")) |_| return error.TestUnexpectedResult else |_| {}
        }
        var prng: std.Random.DefaultPrng = .init(len);
        const rnd = prng.random();
        for (0..50) |_| {
            const m = try a.dupe(u8, good);
            for (0..1 + rnd.uintLessThan(usize, 4)) |_| m[rnd.uintLessThan(usize, m.len)] = rnd.int(u8);
            _ = load(a, m, "secret") catch {};
        }
    }
    for ([_][]const u8{ "encrypted.key", "encrypted-rsa-aes128.key", "encrypted-ec-des3.key" }) |name| {
        const good = readFixture(a, name) orelse return error.SkipZigTest;
        var len: usize = 0;
        while (len < good.len) : (len += 11) {
            if (load(a, good[0..len], "secret")) |_| return error.TestUnexpectedResult else |_| {}
        }
    }
    try t.expectError(error.InvalidKey, load(a, &.{ 0x30, 0x03, 0x02, 0x01, 0x03 }, null));
    const long: [max_password_len + 1]u8 = @splat('x');
    try t.expectError(error.WrongPassword, load(a, readFixture(a, "encrypted.key").?, &long));
}

test "ECDSA keys sign and verify" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ x509.EcdsaP256, x509.EcdsaP384 }, .{ Curve.p256, Curve.p384 }) |E, curve| {
        const kp = E.KeyPair.generate(t.io);
        const sk = kp.secret_key.toBytes();
        const k: PrivateKey = .{ .ec = .{ .curve = curve, .d = &sk } };
        var out: [HashAlg.max_len]u8 = undefined;
        const d = HashAlg.sha256.digest(&.{"hello"}, &out);
        const sig = try k.sign(a, t.io, d);
        const point = kp.public_key.toUncompressedSec1();
        const pk: x509.PublicKey = .{ .ec = .{ .curve = curve, .point = &point } };
        try t.expect(k.matches(pk));
        try x509.verifyDigest(pk, k.scheme(), .sha256, d, sig);
        try t.expectError(error.BadSignature, x509.verifyDigest(pk, k.scheme(), .sha256, out[1..33], sig));
    }
}

test "key formats" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.InvalidKey, parse(a, "-----BEGIN ENCRYPTED PRIVATE KEY-----\nMAA=\n-----END ENCRYPTED PRIVATE KEY-----\n"));
    try t.expectError(error.InvalidKey, parse(a, "not a key"));
    try t.expectError(error.InvalidKey, parse(a, "-----BEGIN PRIVATE KEY-----\nMAA=\n-----END PRIVATE KEY-----\n"));
}
