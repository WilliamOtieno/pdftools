//! PKCS #12 (RFC 7292) files, .p12 or .pfx: the private keys and
//! certificates of a password-integrity PFX. The MAC is checked (HMAC with
//! the PKCS #12 key derivation, or PBMAC1 as RFC 9579 has it) and the bags
//! are decrypted with the algorithms of pbe.zig: the OpenSSL 3 default
//! (PBES2, PBKDF2-HMAC-SHA256, AES-256-CBC, SHA-256 MAC) and the legacy
//! forms (triple DES keys, 40-bit RC2 certificates, SHA-1 MAC).
//! Public-key integrity and privacy modes are not supported.

const std = @import("std");
const Allocator = std.mem.Allocator;
const der = @import("der.zig");
const pbe = @import("pbe.zig");

pub const Error = pbe.Error || error{
    /// No password was given and the empty password does not open it.
    PasswordRequired,
    /// The password decrypts the contents but the MAC does not match: the
    /// file is damaged or was altered.
    MacMismatch,
};

/// The decrypted contents.
pub const Contents = struct {
    /// PrivateKeyInfo (PKCS #8) DER of each key bag, in file order.
    keys: []const []const u8,
    /// Certificate DER of each X.509 certificate bag, in file order.
    certs: []const []const u8,
};

const oids = struct {
    const data = der.oid("1.2.840.113549.1.7.1");
    const encrypted_data = der.oid("1.2.840.113549.1.7.6");
    const key_bag = der.oid("1.2.840.113549.1.12.10.1.1");
    const shrouded_key_bag = der.oid("1.2.840.113549.1.12.10.1.2");
    const cert_bag = der.oid("1.2.840.113549.1.12.10.1.3");
    const safe_contents_bag = der.oid("1.2.840.113549.1.12.10.1.6");
    const x509_certificate = der.oid("1.2.840.113549.1.9.22.1");
};

/// More bags than any real file has; the rest are ignored work.
const max_bags = 256;

/// Whether `bytes` looks like a PFX: SEQUENCE { INTEGER 3, SEQUENCE ... }.
pub fn looksLikePfx(bytes: []const u8) bool {
    const top = der.parse(bytes) catch return false;
    if (top.tag != der.tag.sequence) return false;
    var r = top.reader();
    const v = r.expect(der.tag.integer) catch return false;
    return (v.smallInt() catch return false) == 3 and r.peekTag() == der.tag.sequence;
}

/// Read the keys and certificates of the PFX `bytes` with `password`
/// (null: none given; the empty password is tried). Allocations are made
/// in `a`, an arena the caller clears.
pub fn parse(a: Allocator, bytes: []const u8, password: ?[]const u8) Error!Contents {
    const top = der.parse(bytes) catch return error.InvalidKey;
    if (top.tag != der.tag.sequence) return error.InvalidKey;
    var r = top.reader();
    const version = r.expect(der.tag.integer) catch return error.InvalidKey;
    if ((version.smallInt() catch return error.InvalidKey) != 3) return error.InvalidKey;
    const auth_safe = r.expect(der.tag.sequence) catch return error.InvalidKey;
    const mac_data = r.optional(der.tag.sequence) catch return error.InvalidKey;
    const auth = try dataContent(a, auth_safe);

    var budget: pbe.Budget = .{};
    const utf8 = password orelse "";
    // The PKCS #12 KDF takes a BMPString; "no password" is the empty
    // string for some writers and an empty BMPString (just the
    // terminator) for others. OpenSSL before 1.1.0 turned non-ASCII bytes
    // into characters one by one.
    var candidates: std.ArrayList([]const u8) = .empty;
    // The password's encodings are wiped once the file is open.
    defer for (candidates.items) |c| if (c.len > 0) std.crypto.secureZero(u8, @constCast(c));
    try candidates.append(a, try pbe.bmpString(a, utf8, false));
    if (password == null) try candidates.append(a, "");
    if (!isAscii(utf8)) try candidates.append(a, try pbe.bmpString(a, utf8, true));

    var chosen: ?[]const u8 = null;
    if (mac_data) |md| {
        // PBMAC1 keys come from the UTF-8 password only: one try.
        const tries = if (isPbmac1(md)) candidates.items[0..1] else candidates.items;
        for (tries) |bmp| {
            if (try macMatches(a, md, auth, utf8, bmp, &budget)) {
                chosen = bmp;
                break;
            }
        }
    } else chosen = candidates.items[0];

    const pw: pbe.Password = .{ .utf8 = utf8, .bmp = chosen orelse candidates.items[0] };
    var out: Out = .{};
    readAuthSafe(a, auth, pw, &budget, &out) catch |err| switch (err) {
        error.WrongPassword => return if (password == null) error.PasswordRequired else error.WrongPassword,
        else => |e| return e,
    };
    if (chosen == null) {
        // The MAC failed. If the password decrypted something, it is right
        // and the file is damaged; with nothing encrypted it cannot tell.
        if (out.decrypted) return error.MacMismatch;
        return if (password == null) error.PasswordRequired else error.WrongPassword;
    }
    return .{ .keys = out.keys.items, .certs = out.certs.items };
}

/// The element inside an explicit tag.
fn inner(e: der.Element) ?der.Element {
    var r = e.reader();
    return r.next() catch null;
}

fn isAscii(s: []const u8) bool {
    for (s) |b| if (b >= 0x80) return false;
    return true;
}

const Out = struct {
    keys: std.ArrayList([]const u8) = .empty,
    certs: std.ArrayList([]const u8) = .empty,
    bags: usize = 0,
    decrypted: bool = false,
};

/// The octets of a ContentInfo of type data.
fn dataContent(a: Allocator, ci: der.Element) Error![]const u8 {
    var r = ci.reader();
    const ct = r.expect(der.tag.oid) catch return error.InvalidKey;
    if (!ct.isOid(oids.data)) return error.UnsupportedEncryption;
    const wrapped = r.expect(der.tag.context(0, true)) catch return error.InvalidKey;
    const os = inner(wrapped) orelse return error.InvalidKey;
    return os.octets(a) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidKey,
    };
}

fn isPbmac1(md: der.Element) bool {
    const digest_info = md.child(der.tag.sequence) catch return false;
    const alg = digest_info.child(der.tag.sequence) catch return false;
    const o = alg.child(der.tag.oid) catch return false;
    return o.isOid(pbe.oids.pbmac1);
}

fn macMatches(a: Allocator, md: der.Element, auth: []const u8, utf8: []const u8, bmp: []const u8, budget: *pbe.Budget) Error!bool {
    var r = md.reader();
    const digest_info = r.expect(der.tag.sequence) catch return error.InvalidKey;
    const salt = (r.expect(der.tag.octet_string) catch return error.InvalidKey).body;
    var iterations: u64 = 1;
    if (r.optional(der.tag.integer) catch return error.InvalidKey) |it| iterations = try pbe.count(it);
    var dr = digest_info.reader();
    const alg = dr.expect(der.tag.sequence) catch return error.InvalidKey;
    const expected = (dr.expect(der.tag.octet_string) catch return error.InvalidKey).body;
    var ar = alg.reader();
    const o = ar.expect(der.tag.oid) catch return error.InvalidKey;

    var key: [64]u8 = undefined;
    defer std.crypto.secureZero(u8, &key);
    var mac: [64]u8 = undefined;
    var d: pbe.Digest = undefined;
    var key_len: usize = undefined;
    if (o.isOid(pbe.oids.pbmac1)) {
        // RFC 9579: PBMAC1-params { keyDerivationFunc (PBKDF2), messageAuthScheme (HMAC) }.
        // The key comes from the UTF-8 password; MacData's salt and count are unused.
        const params = ar.expect(der.tag.sequence) catch return error.InvalidKey;
        var pr = params.reader();
        const kdf = pr.expect(der.tag.sequence) catch return error.InvalidKey;
        const scheme = pr.expect(der.tag.sequence) catch return error.InvalidKey;
        d = pbe.Digest.fromHmacOid((scheme.child(der.tag.oid) catch return error.InvalidKey).body) orelse return error.UnsupportedEncryption;
        const kp = try pbe.pbkdf2Params(kdf);
        key_len = kp.key_len orelse return error.InvalidKey;
        if (key_len == 0 or key_len > key.len) return error.InvalidKey;
        try pbe.pbkdf2(key[0..key_len], utf8, kp.salt, kp.iterations, kp.prf, budget);
    } else {
        d = pbe.Digest.fromOid(o.body) orelse return error.UnsupportedEncryption;
        key_len = d.len();
        try pbe.pkcs12Kdf(a, key[0..key_len], d, 3, bmp, salt, iterations, budget);
    }
    if (expected.len != d.len()) return false;
    d.mac(&mac, auth, key[0..key_len]);
    var diff: u8 = 0;
    for (expected, mac[0..expected.len]) |x, y| diff |= x ^ y;
    return diff == 0;
}

fn readAuthSafe(a: Allocator, auth: []const u8, pw: pbe.Password, budget: *pbe.Budget, out: *Out) Error!void {
    const seq = der.parse(auth) catch return error.InvalidKey;
    if (seq.tag != der.tag.sequence) return error.InvalidKey;
    var r = seq.reader();
    while (!r.atEnd()) {
        const ci = r.expect(der.tag.sequence) catch return error.InvalidKey;
        var cr = ci.reader();
        const ct = cr.expect(der.tag.oid) catch return error.InvalidKey;
        if (ct.isOid(oids.data)) {
            try readSafeContents(a, try dataContent(a, ci), pw, budget, out, false, 0);
        } else if (ct.isOid(oids.encrypted_data)) {
            const wrapped = cr.expect(der.tag.context(0, true)) catch return error.InvalidKey;
            // EncryptedData { version, EncryptedContentInfo { type, algorithm, [0] IMPLICIT content } }
            var er = (wrapped.child(der.tag.sequence) catch return error.InvalidKey).reader();
            _ = er.expect(der.tag.integer) catch return error.InvalidKey;
            var eci = (er.expect(der.tag.sequence) catch return error.InvalidKey).reader();
            _ = eci.expect(der.tag.oid) catch return error.InvalidKey;
            const alg = eci.expect(der.tag.sequence) catch return error.InvalidKey;
            var content = eci.next() catch return error.InvalidKey;
            if (content.tag == der.tag.context(0, false)) {
                content.tag = der.tag.octet_string;
            } else if (content.tag == der.tag.context(0, true)) {
                content.tag = der.tag.octet_string | 0x20;
            } else return error.InvalidKey;
            const ciphertext = content.octets(a) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidKey,
            };
            const plain = try pbe.decrypt(a, alg, ciphertext, pw, budget);
            out.decrypted = true;
            try readSafeContents(a, plain, pw, budget, out, true, 0);
        } else {
            // envelopedData: public-key privacy mode.
            return error.UnsupportedEncryption;
        }
    }
}

fn readSafeContents(a: Allocator, bytes: []const u8, pw: pbe.Password, budget: *pbe.Budget, out: *Out, encrypted: bool, depth: usize) Error!void {
    // A wrong password that happens to leave valid padding gives garbage.
    const garbage: Error = if (encrypted) error.WrongPassword else error.InvalidKey;
    const seq = der.parse(bytes) catch return garbage;
    if (seq.tag != der.tag.sequence) return garbage;
    var r = seq.reader();
    while (!r.atEnd()) {
        out.bags += 1;
        if (out.bags > max_bags) return error.InvalidKey;
        const bag = r.expect(der.tag.sequence) catch return error.InvalidKey;
        var br = bag.reader();
        const id = br.expect(der.tag.oid) catch return error.InvalidKey;
        const wrapped = br.expect(der.tag.context(0, true)) catch return error.InvalidKey;
        const value = inner(wrapped) orelse return error.InvalidKey;
        if (id.isOid(oids.key_bag)) {
            try out.keys.append(a, value.raw);
        } else if (id.isOid(oids.shrouded_key_bag)) {
            // EncryptedPrivateKeyInfo { algorithm, encryptedData OCTET STRING }
            var kr = value.reader();
            const alg = kr.expect(der.tag.sequence) catch return error.InvalidKey;
            const enc = kr.expect(der.tag.octet_string) catch return error.InvalidKey;
            const plain = try pbe.decrypt(a, alg, enc.body, pw, budget);
            out.decrypted = true;
            const pki = der.parse(plain) catch return error.WrongPassword;
            if (pki.tag != der.tag.sequence) return error.WrongPassword;
            try out.keys.append(a, pki.raw);
        } else if (id.isOid(oids.cert_bag)) {
            var cr = value.reader();
            const ct = cr.expect(der.tag.oid) catch return error.InvalidKey;
            if (!ct.isOid(oids.x509_certificate)) continue;
            const cv = cr.expect(der.tag.context(0, true)) catch return error.InvalidKey;
            const os = inner(cv) orelse return error.InvalidKey;
            const cert = os.octets(a) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidKey,
            };
            try out.certs.append(a, cert);
        } else if (id.isOid(oids.safe_contents_bag)) {
            if (depth >= 4) return error.InvalidKey;
            try readSafeContents(a, value.raw, pw, budget, out, encrypted, depth + 1);
        }
        // CRL, secret and unknown bags are skipped.
    }
}
