//! Password-based decryption of private keys and PKCS #12 contents:
//! PBES2 (PBKDF2 with HMAC-SHA-1/-224/-256/-384/-512, and AES-128/256-CBC,
//! DES-EDE3-CBC, DES-CBC or RC2-CBC), PBES1 (MD5 or SHA-1 with DES or RC2),
//! the PKCS #12 algorithms and key derivation (RFC 7292 appendix B: SHA-1
//! with triple DES, RC2 or RC4) and the encryption of traditional OpenSSL
//! PEM keys (DEK-Info, EVP_BytesToKey with MD5).
//!
//! Every key derivation draws from a `Budget`, so a file cannot ask for
//! unbounded work, and derived keys are cleared after use. Callers clear
//! the plaintext (the server allocates it from a zeroing allocator).

const std = @import("std");
const Allocator = std.mem.Allocator;
const der = @import("der.zig");
const Des = @import("des.zig").Des;
const TripleDes = @import("des.zig").TripleDes;
const Rc2 = @import("rc2.zig").Rc2;
const Rc4 = @import("crypt.zig").Rc4;
const hmac = std.crypto.auth.hmac;
const sha2 = std.crypto.hash.sha2;

pub const Error = error{
    /// Malformed algorithm parameters or ciphertext.
    InvalidKey,
    /// The plaintext's padding is wrong: almost surely the wrong password.
    WrongPassword,
    UnsupportedEncryption,
    /// The file asks for more key-derivation work than `Budget` allows.
    TooManyIterations,
} || Allocator.Error;

/// The most iterations one key derivation may use, and the most all the
/// derivations for one file may use together (counted per derived hash
/// block). Real files use 2,048 (OpenSSL) to 600,000.
pub const max_iterations = 4_000_000;
pub const max_total_iterations = 16_000_000;
/// Longer salts are not seen in practice and only cost hashing.
const max_salt = 1024;

pub const Budget = struct {
    left: u64 = max_total_iterations,

    pub fn take(b: *Budget, iterations: u64, blocks: usize) error{TooManyIterations}!void {
        if (iterations > max_iterations) return error.TooManyIterations;
        const cost = iterations * blocks;
        if (cost > b.left) return error.TooManyIterations;
        b.left -= cost;
    }
};

/// A password in the two forms the algorithms take: its UTF-8 bytes
/// (PBES1, PBES2, PEM) and a BMPString with a 2-byte terminator (the
/// PKCS #12 key derivation; empty for "no password").
pub const Password = struct {
    utf8: []const u8,
    bmp: []const u8,
};

/// `pw` as a big-endian UTF-16 BMPString with its terminator, as RFC 7292
/// B.1 asks. Bytes that are not UTF-8 count as Latin-1; `bytewise` maps
/// every byte to one character, as OpenSSL did before 1.1.0.
pub fn bmpString(a: Allocator, pw: []const u8, bytewise: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer secureFree(a, out.items);
    try out.ensureTotalCapacity(a, pw.len * 4 + 2);
    const utf8 = !bytewise and std.unicode.utf8ValidateSlice(pw);
    if (utf8) {
        var it = std.unicode.Utf8View.initUnchecked(pw).iterator();
        while (it.nextCodepoint()) |cp| {
            var units: [2]u16 = undefined;
            const n: usize = if (cp < 0x10000) blk: {
                units[0] = @intCast(cp);
                break :blk 1;
            } else blk: {
                const v = cp - 0x10000;
                units[0] = @intCast(0xD800 + (v >> 10));
                units[1] = @intCast(0xDC00 + (v & 0x3FF));
                break :blk 2;
            };
            for (units[0..n]) |u| out.appendSliceAssumeCapacity(&.{ @intCast(u >> 8), @truncate(u) });
        }
    } else {
        for (pw) |b| out.appendSliceAssumeCapacity(&.{ 0, b });
    }
    out.appendSliceAssumeCapacity(&.{ 0, 0 });
    return out.toOwnedSlice(a);
}

pub fn secureFree(a: Allocator, buf: []u8) void {
    std.crypto.secureZero(u8, buf);
    a.free(buf);
}

pub const oids = struct {
    pub const pbes2 = der.oid("1.2.840.113549.1.5.13");
    pub const pbkdf2 = der.oid("1.2.840.113549.1.5.12");
    pub const pbmac1 = der.oid("1.2.840.113549.1.5.14");
    const pbe_md5_des = der.oid("1.2.840.113549.1.5.3");
    const pbe_md5_rc2 = der.oid("1.2.840.113549.1.5.6");
    const pbe_sha1_des = der.oid("1.2.840.113549.1.5.10");
    const pbe_sha1_rc2 = der.oid("1.2.840.113549.1.5.11");
    const p12_rc4_128 = der.oid("1.2.840.113549.1.12.1.1");
    const p12_rc4_40 = der.oid("1.2.840.113549.1.12.1.2");
    const p12_3des = der.oid("1.2.840.113549.1.12.1.3");
    const p12_2des = der.oid("1.2.840.113549.1.12.1.4");
    const p12_rc2_128 = der.oid("1.2.840.113549.1.12.1.5");
    const p12_rc2_40 = der.oid("1.2.840.113549.1.12.1.6");
    const aes128_cbc = der.oid("2.16.840.1.101.3.4.1.2");
    const aes256_cbc = der.oid("2.16.840.1.101.3.4.1.42");
    const des_ede3_cbc = der.oid("1.2.840.113549.3.7");
    const des_cbc = der.oid("1.3.14.3.2.7");
    const rc2_cbc = der.oid("1.2.840.113549.3.2");
};

/// Hash functions of the PKCS #12 key derivation and MAC and of the
/// PBKDF2 PRFs.
pub const Digest = enum {
    sha1,
    sha224,
    sha256,
    sha384,
    sha512,

    /// A digest algorithm OID (PKCS #12 MacData).
    pub fn fromOid(body: []const u8) ?Digest {
        const table = .{
            .{ der.oid("1.3.14.3.2.26"), Digest.sha1 },
            .{ der.oid("2.16.840.1.101.3.4.2.4"), Digest.sha224 },
            .{ der.oid("2.16.840.1.101.3.4.2.1"), Digest.sha256 },
            .{ der.oid("2.16.840.1.101.3.4.2.2"), Digest.sha384 },
            .{ der.oid("2.16.840.1.101.3.4.2.3"), Digest.sha512 },
        };
        inline for (table) |e| if (std.mem.eql(u8, body, e[0])) return e[1];
        return null;
    }

    /// An HMAC algorithm OID (PBKDF2 PRF, PBMAC1).
    pub fn fromHmacOid(body: []const u8) ?Digest {
        const table = .{
            .{ der.oid("1.2.840.113549.2.7"), Digest.sha1 },
            .{ der.oid("1.2.840.113549.2.8"), Digest.sha224 },
            .{ der.oid("1.2.840.113549.2.9"), Digest.sha256 },
            .{ der.oid("1.2.840.113549.2.10"), Digest.sha384 },
            .{ der.oid("1.2.840.113549.2.11"), Digest.sha512 },
        };
        inline for (table) |e| if (std.mem.eql(u8, body, e[0])) return e[1];
        return null;
    }

    pub fn Hash(comptime d: Digest) type {
        return switch (d) {
            .sha1 => std.crypto.hash.Sha1,
            .sha224 => sha2.Sha224,
            .sha256 => sha2.Sha256,
            .sha384 => sha2.Sha384,
            .sha512 => sha2.Sha512,
        };
    }

    pub fn len(d: Digest) usize {
        return switch (d) {
            inline else => |c| c.Hash().digest_length,
        };
    }

    /// HMAC of `msg` under `key` into `out` (at least `len()` bytes).
    pub fn mac(d: Digest, out: []u8, msg: []const u8, key: []const u8) void {
        switch (d) {
            inline else => |c| {
                const H = hmac.Hmac(c.Hash());
                H.create(out[0..H.mac_length], msg, key);
            },
        }
    }
};

/// PBKDF2 (RFC 8018 5.2) into `out`.
pub fn pbkdf2(out: []u8, pw: []const u8, salt: []const u8, iterations: u64, prf: Digest, budget: *Budget) Error!void {
    if (iterations == 0 or salt.len > max_salt) return error.InvalidKey;
    try budget.take(iterations, std.math.divCeil(usize, out.len, prf.len()) catch unreachable);
    switch (prf) {
        inline else => |c| std.crypto.pwhash.pbkdf2(out, pw, salt, @intCast(iterations), hmac.Hmac(c.Hash())) catch return error.InvalidKey,
    }
}

/// The PKCS #12 key derivation (RFC 7292 B.2) into `out`: `id` 1 for a
/// key, 2 for an IV, 3 for a MAC key. `pw` is a BMPString.
pub fn pkcs12Kdf(a: Allocator, out: []u8, d: Digest, id: u8, pw: []const u8, salt: []const u8, iterations: u64, budget: *Budget) Error!void {
    if (iterations == 0 or salt.len > max_salt) return error.InvalidKey;
    switch (d) {
        inline else => |c| try pkcs12KdfWith(c.Hash(), a, out, id, pw, salt, iterations, budget),
    }
}

fn pkcs12KdfWith(comptime H: type, a: Allocator, out: []u8, id: u8, pw: []const u8, salt: []const u8, iterations: u64, budget: *Budget) Error!void {
    const u = H.digest_length;
    const v = H.block_length;
    try budget.take(iterations, std.math.divCeil(usize, out.len, u) catch unreachable);
    const s_len = v * (std.math.divCeil(usize, salt.len, v) catch unreachable);
    const p_len = v * (std.math.divCeil(usize, pw.len, v) catch unreachable);
    const i_buf = try a.alloc(u8, s_len + p_len);
    defer secureFree(a, i_buf);
    for (i_buf[0..s_len], 0..) |*b, k| b.* = salt[k % salt.len];
    for (i_buf[s_len..], 0..) |*b, k| b.* = pw[k % pw.len];
    const d_buf: [v]u8 = @splat(id);
    var block: [u]u8 = undefined;
    defer std.crypto.secureZero(u8, &block);
    var off: usize = 0;
    while (true) {
        var h = H.init(.{});
        h.update(&d_buf);
        h.update(i_buf);
        h.final(&block);
        var r: u64 = 1;
        while (r < iterations) : (r += 1) {
            const prev = block;
            H.hash(&prev, &block, .{});
        }
        const n = @min(u, out.len - off);
        @memcpy(out[off..][0..n], block[0..n]);
        off += n;
        if (off >= out.len) return;
        // I_j = (I_j + B + 1) mod 2^(8v), where B repeats the block.
        var j: usize = 0;
        while (j < i_buf.len) : (j += v) {
            var carry: u16 = 1;
            var k: usize = v;
            while (k > 0) {
                k -= 1;
                const sum = @as(u16, i_buf[j + k]) + block[k % u] + carry;
                i_buf[j + k] = @truncate(sum);
                carry = sum >> 8;
            }
        }
    }
}

const Cipher = enum { aes128, aes256, des, des_ede, des_ede3, rc2, rc4 };

fn keyLen(c: Cipher) usize {
    return switch (c) {
        .aes128 => 16,
        .aes256 => 32,
        .des => 8,
        .des_ede => 16,
        .des_ede3 => 24,
        .rc2, .rc4 => 16,
    };
}

fn blockLen(c: Cipher) usize {
    return switch (c) {
        .aes128, .aes256 => 16,
        .rc4 => 0,
        else => 8,
    };
}

/// Decrypt `data` in place with CBC (or RC4) and return the plaintext
/// without its padding.
fn decryptWith(c: Cipher, key: []const u8, iv: []const u8, rc2_bits: u11, data: []u8) Error![]u8 {
    if (c == .rc4) {
        Rc4.init(key).process(data, data);
        return data;
    }
    const n = blockLen(c);
    if (iv.len != n) return error.InvalidKey;
    if (data.len == 0 or data.len % n != 0) return error.InvalidKey;
    switch (c) {
        .aes128 => {
            const ctx = std.crypto.core.aes.Aes128.initDec(key[0..16].*);
            cbc(16, AesBlock(@TypeOf(ctx)){ .ctx = ctx }, iv, data);
        },
        .aes256 => {
            const ctx = std.crypto.core.aes.Aes256.initDec(key[0..32].*);
            cbc(16, AesBlock(@TypeOf(ctx)){ .ctx = ctx }, iv, data);
        },
        .des => {
            var k = Des.init(key[0..8].*);
            defer k.deinit();
            cbc(8, k, iv, data);
        },
        .des_ede, .des_ede3 => {
            var k = TripleDes.init(key);
            defer k.deinit();
            cbc(8, k, iv, data);
        },
        .rc2 => {
            var k = Rc2.init(key, rc2_bits);
            defer k.deinit();
            cbc(8, k, iv, data);
        },
        .rc4 => unreachable,
    }
    const pad = data[data.len - 1];
    if (pad == 0 or pad > n) return error.WrongPassword;
    for (data[data.len - pad ..]) |b| if (b != pad) return error.WrongPassword;
    return data[0 .. data.len - pad];
}

fn AesBlock(comptime Ctx: type) type {
    return struct {
        ctx: Ctx,
        fn decryptBlock(s: @This(), b: *[16]u8) void {
            const in = b.*;
            s.ctx.decrypt(b, &in);
        }
    };
}

fn cbc(comptime n: usize, cipher: anytype, iv: []const u8, data: []u8) void {
    var prev: [n]u8 = iv[0..n].*;
    var i: usize = 0;
    while (i < data.len) : (i += n) {
        const blk = data[i..][0..n];
        const ct = blk.*;
        cipher.decryptBlock(blk);
        for (blk, prev) |*b, p| b.* ^= p;
        prev = ct;
    }
}

/// Decrypt `data` (copied into `a` memory) encrypted with the algorithm
/// identified by `alg` (an AlgorithmIdentifier) under `pw`.
pub fn decrypt(a: Allocator, alg: der.Element, data: []const u8, pw: Password, budget: *Budget) Error![]u8 {
    var r = alg.reader();
    const o = r.expect(der.tag.oid) catch return error.InvalidKey;
    const params = r.next() catch return error.InvalidKey;
    const buf = try a.dupe(u8, data);
    errdefer secureFree(a, buf);
    var key_buf: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &key_buf);
    var iv_buf: [16]u8 = undefined;
    defer std.crypto.secureZero(u8, &iv_buf);

    if (o.isOid(oids.pbes2)) {
        var pr = params.reader();
        const kdf = pr.expect(der.tag.sequence) catch return error.InvalidKey;
        const enc = pr.expect(der.tag.sequence) catch return error.InvalidKey;
        var er = enc.reader();
        const eo = er.expect(der.tag.oid) catch return error.InvalidKey;
        const ep = er.next() catch return error.InvalidKey;
        var rc2_bits: u11 = 0;
        var iv: []const u8 = undefined;
        const c: Cipher = if (eo.isOid(oids.aes128_cbc)) .aes128 else if (eo.isOid(oids.aes256_cbc)) .aes256 else if (eo.isOid(oids.des_ede3_cbc)) .des_ede3 else if (eo.isOid(oids.des_cbc)) .des else if (eo.isOid(oids.rc2_cbc)) .rc2 else return error.UnsupportedEncryption;
        if (c == .rc2) {
            // RC2-CBCParameter ::= SEQUENCE { rc2ParameterVersion INTEGER OPTIONAL, iv OCTET STRING }
            if (ep.tag != der.tag.sequence) return error.InvalidKey;
            var rr = ep.reader();
            rc2_bits = 32;
            if (rr.optional(der.tag.integer) catch return error.InvalidKey) |ver| {
                const v = ver.smallInt() catch return error.InvalidKey;
                rc2_bits = switch (v) {
                    160 => 40,
                    120 => 64,
                    58 => 128,
                    256...1024 => @intCast(v),
                    else => return error.UnsupportedEncryption,
                };
            }
            iv = (rr.expect(der.tag.octet_string) catch return error.InvalidKey).body;
        } else {
            if (ep.tag != der.tag.octet_string) return error.InvalidKey;
            iv = ep.body;
        }
        const kp = try pbkdf2Params(kdf);
        const klen = kp.key_len orelse keyLen(c);
        if (klen != keyLen(c) and c != .rc2) return error.InvalidKey;
        if (klen == 0 or klen > key_buf.len) return error.InvalidKey;
        try pbkdf2(key_buf[0..klen], pw.utf8, kp.salt, kp.iterations, kp.prf, budget);
        return decryptWith(c, key_buf[0..klen], iv, rc2_bits, buf);
    }

    // PKCS #12 PBE: SEQUENCE { salt OCTET STRING, iterations INTEGER }
    const p12: ?struct { Cipher, usize, u11 } =
        if (o.isOid(oids.p12_3des)) .{ .des_ede3, 24, 0 } else if (o.isOid(oids.p12_2des)) .{ .des_ede, 16, 0 } else if (o.isOid(oids.p12_rc2_40)) .{ .rc2, 5, 40 } else if (o.isOid(oids.p12_rc2_128)) .{ .rc2, 16, 128 } else if (o.isOid(oids.p12_rc4_40)) .{ .rc4, 5, 0 } else if (o.isOid(oids.p12_rc4_128)) .{ .rc4, 16, 0 } else null;
    const md5 = o.isOid(oids.pbe_md5_des) or o.isOid(oids.pbe_md5_rc2);
    const pbes1: ?Cipher = if (o.isOid(oids.pbe_md5_des) or o.isOid(oids.pbe_sha1_des)) .des else if (o.isOid(oids.pbe_md5_rc2) or o.isOid(oids.pbe_sha1_rc2)) .rc2 else null;
    if (p12 == null and pbes1 == null) return error.UnsupportedEncryption;
    if (params.tag != der.tag.sequence) return error.InvalidKey;
    var pr = params.reader();
    const salt = (pr.expect(der.tag.octet_string) catch return error.InvalidKey).body;
    const iterations = try count(pr.expect(der.tag.integer) catch return error.InvalidKey);
    if (p12) |p| {
        const c, const klen, const bits = p;
        try pkcs12Kdf(a, key_buf[0..klen], .sha1, 1, pw.bmp, salt, iterations, budget);
        const ivlen = blockLen(c);
        if (ivlen > 0) try pkcs12Kdf(a, iv_buf[0..ivlen], .sha1, 2, pw.bmp, salt, iterations, budget);
        return decryptWith(c, key_buf[0..klen], iv_buf[0..ivlen], bits, buf);
    }
    // PBES1 (RFC 8018 6.1): PBKDF1 gives the DES or RC2 key and the IV.
    const c = pbes1.?;
    if (salt.len != 8) return error.InvalidKey;
    try budget.take(iterations, 1);
    var t: [20]u8 = undefined;
    defer std.crypto.secureZero(u8, &t);
    var round: u64 = 1;
    if (md5) {
        var h = std.crypto.hash.Md5.init(.{});
        h.update(pw.utf8);
        h.update(salt);
        h.final(t[0..16]);
        while (round < iterations) : (round += 1) {
            const prev = t[0..16].*;
            std.crypto.hash.Md5.hash(&prev, t[0..16], .{});
        }
    } else {
        var h = std.crypto.hash.Sha1.init(.{});
        h.update(pw.utf8);
        h.update(salt);
        h.final(&t);
        while (round < iterations) : (round += 1) {
            const prev = t;
            std.crypto.hash.Sha1.hash(&prev, &t, .{});
        }
    }
    return decryptWith(c, t[0..8], t[8..16], 64, buf);
}

const Pbkdf2Params = struct {
    salt: []const u8,
    iterations: u64,
    key_len: ?usize,
    prf: Digest,
};

/// The parameters of a PBKDF2 AlgorithmIdentifier (RFC 8018 A.2).
pub fn pbkdf2Params(kdf: der.Element) Error!Pbkdf2Params {
    var kr = kdf.reader();
    const ko = kr.expect(der.tag.oid) catch return error.InvalidKey;
    if (!ko.isOid(oids.pbkdf2)) return error.UnsupportedEncryption;
    const kps = kr.expect(der.tag.sequence) catch return error.InvalidKey;
    var r = kps.reader();
    const salt = r.expect(der.tag.octet_string) catch return error.UnsupportedEncryption;
    const iterations = try count(r.expect(der.tag.integer) catch return error.InvalidKey);
    var key_len: ?usize = null;
    if (r.optional(der.tag.integer) catch return error.InvalidKey) |kl| {
        key_len = @intCast(try count(kl));
    }
    var prf: Digest = .sha1;
    if (r.optional(der.tag.sequence) catch return error.InvalidKey) |p| {
        const po = p.child(der.tag.oid) catch return error.InvalidKey;
        prf = Digest.fromHmacOid(po.body) orelse return error.UnsupportedEncryption;
    }
    return .{ .salt = salt.body, .iterations = iterations, .key_len = key_len, .prf = prf };
}

/// A positive INTEGER that fits a u32.
pub fn count(e: der.Element) Error!u64 {
    const v = e.smallInt() catch return error.InvalidKey;
    if (v <= 0 or v > std.math.maxInt(u32)) return error.InvalidKey;
    return @intCast(v);
}

/// Decrypt the body of a traditional OpenSSL PEM key whose headers carry
/// "Proc-Type: 4,ENCRYPTED" and "DEK-Info: CIPHER,IV" (in place).
pub fn decryptPem(headers: []const u8, data: []u8, pw: []const u8, budget: *Budget) Error![]u8 {
    const info_at = std.mem.indexOf(u8, headers, "DEK-Info:") orelse return error.InvalidKey;
    var line = headers[info_at + "DEK-Info:".len ..];
    if (std.mem.indexOfAny(u8, line, "\r\n")) |e| line = line[0..e];
    const comma = std.mem.indexOfScalar(u8, line, ',') orelse return error.InvalidKey;
    const name = std.mem.trim(u8, line[0..comma], " \t");
    const iv_hex = std.mem.trim(u8, line[comma + 1 ..], " \t");
    const table = .{
        .{ "AES-128-CBC", Cipher.aes128 },
        .{ "AES-256-CBC", Cipher.aes256 },
        .{ "DES-EDE3-CBC", Cipher.des_ede3 },
        .{ "DES-EDE-CBC", Cipher.des_ede },
        .{ "DES-CBC", Cipher.des },
    };
    const c: Cipher = inline for (table) |e| {
        if (std.ascii.eqlIgnoreCase(name, e[0])) break e[1];
    } else return error.UnsupportedEncryption;
    var iv: [16]u8 = undefined;
    const n = blockLen(c);
    if (iv_hex.len != 2 * n) return error.InvalidKey;
    _ = std.fmt.hexToBytes(iv[0..n], iv_hex) catch return error.InvalidKey;
    try budget.take(1, 2);
    // EVP_BytesToKey(MD5, salt = the IV's first 8 bytes, count 1).
    var key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &key);
    var d: [16]u8 = undefined;
    defer std.crypto.secureZero(u8, &d);
    var off: usize = 0;
    const klen = keyLen(c);
    while (off < klen) {
        var h = std.crypto.hash.Md5.init(.{});
        if (off > 0) h.update(&d);
        h.update(pw);
        h.update(iv[0..8]);
        h.final(&d);
        const take = @min(16, klen - off);
        @memcpy(key[off..][0..take], d[0..take]);
        off += take;
    }
    return decryptWith(c, key[0..klen], iv[0..n], 0, data);
}

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

test "PKCS #12 key derivation" {
    const t = std.testing;
    const a = t.allocator;
    // The vectors of Go's golang.org/x/crypto/pkcs12 tests.
    const pw = try bmpString(a, "sesame", false);
    defer a.free(pw);
    var budget: Budget = .{};
    var key: [24]u8 = undefined;
    try pkcs12Kdf(a, &key, .sha1, 1, pw, &hex("ffffffffffffffff"), 2048, &budget);
    try t.expectEqualSlices(u8, &hex("7cd9fd3e2b3be7691a44e3bef0f9ea0fb9b897d4e325d9d1"), &key);
    // An I_j block that gets a leading zero byte.
    try pkcs12Kdf(a, &key, .sha1, 1, &.{ 0, 0 }, &hex("f37e05b518324b4b"), 2048, &budget);
    try t.expectEqualSlices(u8, &hex("00f759ff47d14dd03665d5943cb3c4a39a2555c02aed66e1"), &key);
    // More work than the budget allows is refused before it is done.
    var small: Budget = .{ .left = 10 };
    try t.expectError(error.TooManyIterations, pkcs12Kdf(a, &key, .sha1, 1, pw, "salt", 11, &small));
    try t.expectError(error.TooManyIterations, pkcs12Kdf(a, &key, .sha1, 1, pw, "salt", max_iterations + 1, &budget));
}

test "BMPString passwords" {
    const t = std.testing;
    const a = t.allocator;
    const s = try bmpString(a, "é𝄞", false);
    defer a.free(s);
    try t.expectEqualSlices(u8, &.{ 0x00, 0xE9, 0xD8, 0x34, 0xDD, 0x1E, 0, 0 }, s);
    const b = try bmpString(a, "é", true);
    defer a.free(b);
    try t.expectEqualSlices(u8, &.{ 0x00, 0xC3, 0x00, 0xA9, 0, 0 }, b);
    const e = try bmpString(a, "", false);
    defer a.free(e);
    try t.expectEqualSlices(u8, &.{ 0, 0 }, e);
}
