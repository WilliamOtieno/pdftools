//! X.509 certificates for signature verification: a parser that is safe on
//! untrusted input (std.crypto.Certificate.parse trusts its lengths), RSA
//! (PKCS #1 v1.5 and PSS) and ECDSA (P-256, P-384) signature checks on
//! precomputed digests, distinguished names as text, and chain building
//! up to a set of trusted roots.

const std = @import("std");
const Allocator = std.mem.Allocator;
const der = @import("der.zig");
const Element = der.Element;
const Bundle = std.crypto.Certificate.Bundle;

pub const Error = der.Error;

pub const oids = struct {
    pub const sha1 = der.oid("1.3.14.3.2.26");
    pub const sha224 = der.oid("2.16.840.1.101.3.4.2.4");
    pub const sha256 = der.oid("2.16.840.1.101.3.4.2.1");
    pub const sha384 = der.oid("2.16.840.1.101.3.4.2.2");
    pub const sha512 = der.oid("2.16.840.1.101.3.4.2.3");
    pub const rsa_encryption = der.oid("1.2.840.113549.1.1.1");
    pub const sha1_with_rsa = der.oid("1.2.840.113549.1.1.5");
    pub const sha224_with_rsa = der.oid("1.2.840.113549.1.1.14");
    pub const sha256_with_rsa = der.oid("1.2.840.113549.1.1.11");
    pub const sha384_with_rsa = der.oid("1.2.840.113549.1.1.12");
    pub const sha512_with_rsa = der.oid("1.2.840.113549.1.1.13");
    pub const rsassa_pss = der.oid("1.2.840.113549.1.1.10");
    pub const mgf1 = der.oid("1.2.840.113549.1.1.8");
    pub const ec_public_key = der.oid("1.2.840.10045.2.1");
    pub const ecdsa_with_sha1 = der.oid("1.2.840.10045.4.1");
    pub const ecdsa_with_sha224 = der.oid("1.2.840.10045.4.3.1");
    pub const ecdsa_with_sha256 = der.oid("1.2.840.10045.4.3.2");
    pub const ecdsa_with_sha384 = der.oid("1.2.840.10045.4.3.3");
    pub const ecdsa_with_sha512 = der.oid("1.2.840.10045.4.3.4");
    pub const p256 = der.oid("1.2.840.10045.3.1.7");
    pub const p384 = der.oid("1.3.132.0.34");
    pub const p521 = der.oid("1.3.132.0.35");
    pub const ed25519 = der.oid("1.3.101.112");
    pub const common_name = der.oid("2.5.4.3");
    pub const organization = der.oid("2.5.4.10");
    pub const basic_constraints = der.oid("2.5.29.19");
    pub const key_usage = der.oid("2.5.29.15");
    pub const subject_key_id = der.oid("2.5.29.14");
    pub const authority_key_id = der.oid("2.5.29.35");
    pub const ext_key_usage = der.oid("2.5.29.37");
    pub const crl_distribution_points = der.oid("2.5.29.31");
    pub const authority_info_access = der.oid("1.3.6.1.5.5.7.1.1");
    pub const ad_ocsp = der.oid("1.3.6.1.5.5.7.48.1");
    pub const ad_ca_issuers = der.oid("1.3.6.1.5.5.7.48.2");
    pub const kp_server_auth = der.oid("1.3.6.1.5.5.7.3.1");
    pub const kp_client_auth = der.oid("1.3.6.1.5.5.7.3.2");
    pub const kp_code_signing = der.oid("1.3.6.1.5.5.7.3.3");
    pub const kp_email_protection = der.oid("1.3.6.1.5.5.7.3.4");
    pub const kp_time_stamping = der.oid("1.3.6.1.5.5.7.3.8");
    pub const kp_ocsp_signing = der.oid("1.3.6.1.5.5.7.3.9");
    /// id-kp-documentSigning (RFC 9336).
    pub const kp_document_signing = der.oid("1.3.6.1.5.5.7.3.36");
    /// Microsoft's Document Signing purpose.
    pub const ms_document_signing = der.oid("1.3.6.1.4.1.311.10.3.12");
    /// Adobe Authentic Documents Trust.
    pub const adobe_authentic_documents = der.oid("1.2.840.113583.1.1.5");
    pub const any_ext_key_usage = der.oid("2.5.29.37.0");
    pub const ocsp_nocheck = der.oid("1.3.6.1.5.5.7.48.1.5");
    pub const subject_alt_name = der.oid("2.5.29.17");
    pub const issuer_alt_name = der.oid("2.5.29.18");
    pub const name_constraints = der.oid("2.5.29.30");
    pub const certificate_policies = der.oid("2.5.29.32");
    pub const any_policy = der.oid("2.5.29.32.0");
    pub const policy_mappings = der.oid("2.5.29.33");
    pub const policy_constraints = der.oid("2.5.29.36");
    pub const freshest_crl = der.oid("2.5.29.46");
    pub const inhibit_any_policy = der.oid("2.5.29.54");
    pub const subject_info_access = der.oid("1.3.6.1.5.5.7.1.11");
    pub const qc_statements = der.oid("1.3.6.1.5.5.7.1.3");
    pub const email_address = der.oid("1.2.840.113549.1.9.1");
};

/// Extensions this module reads, or knows to leave alone: a certificate
/// with any other extension marked critical is not used (RFC 5280
/// 4.2). The policy extensions are processed by `policyViolation`.
const known_extensions = [_][]const u8{
    oids.basic_constraints,       oids.key_usage,        oids.ext_key_usage,         oids.subject_key_id,
    oids.authority_key_id,        oids.subject_alt_name, oids.issuer_alt_name,       oids.name_constraints,
    oids.certificate_policies,    oids.policy_mappings,  oids.policy_constraints,    oids.inhibit_any_policy,
    oids.crl_distribution_points, oids.freshest_crl,     oids.authority_info_access, oids.subject_info_access,
    oids.ocsp_nocheck,            oids.qc_statements,
};

// Digests

pub const HashAlg = enum {
    sha1,
    sha224,
    sha256,
    sha384,
    sha512,

    pub const max_len = 64;

    pub fn fromOid(body: []const u8) ?HashAlg {
        inline for (@typeInfo(HashAlg).@"enum".field_names) |f| {
            if (std.mem.eql(u8, body, @field(oids, f))) return @field(HashAlg, f);
        }
        return null;
    }

    pub fn oid(h: HashAlg) []const u8 {
        return switch (h) {
            inline else => |t| @field(oids, @tagName(t)),
        };
    }

    pub fn len(h: HashAlg) usize {
        return switch (h) {
            .sha1 => 20,
            .sha224 => 28,
            .sha256 => 32,
            .sha384 => 48,
            .sha512 => 64,
        };
    }

    pub fn name(h: HashAlg) []const u8 {
        return switch (h) {
            .sha1 => "SHA-1",
            .sha224 => "SHA-224",
            .sha256 => "SHA-256",
            .sha384 => "SHA-384",
            .sha512 => "SHA-512",
        };
    }

    fn Impl(comptime h: HashAlg) type {
        return switch (h) {
            .sha1 => std.crypto.hash.Sha1,
            .sha224 => std.crypto.hash.sha2.Sha224,
            .sha256 => std.crypto.hash.sha2.Sha256,
            .sha384 => std.crypto.hash.sha2.Sha384,
            .sha512 => std.crypto.hash.sha2.Sha512,
        };
    }

    /// Digest of the concatenation of `parts`, in `out`.
    pub fn digest(h: HashAlg, parts: []const []const u8, out: *[max_len]u8) []u8 {
        switch (h) {
            inline else => |t| {
                const H = Impl(t);
                var st = H.init(.{});
                for (parts) |p| st.update(p);
                st.final(out[0..H.digest_length]);
                return out[0..H.digest_length];
            },
        }
    }
};

// Keys and signature schemes

pub const Curve = enum {
    p256,
    p384,

    pub fn name(c: Curve) []const u8 {
        return switch (c) {
            .p256 => "P-256",
            .p384 => "P-384",
        };
    }
    pub fn oid(c: Curve) []const u8 {
        return switch (c) {
            .p256 => oids.p256,
            .p384 => oids.p384,
        };
    }
    pub fn fromOid(body: []const u8) ?Curve {
        if (std.mem.eql(u8, body, oids.p256)) return .p256;
        if (std.mem.eql(u8, body, oids.p384)) return .p384;
        return null;
    }
    pub fn scalarLen(c: Curve) usize {
        return switch (c) {
            .p256 => 32,
            .p384 => 48,
        };
    }
};

pub const PublicKey = union(enum) {
    rsa: struct { n: []const u8, e: []const u8 },
    ec: struct { curve: Curve, point: []const u8 },
    /// Algorithm OID (and curve OID for EC keys on other curves).
    unsupported: []const u8,

    /// "RSA 2048-bit", "ECDSA P-256".
    pub fn describe(k: PublicKey, a: Allocator) Allocator.Error![]const u8 {
        return switch (k) {
            .rsa => |r| std.fmt.allocPrint(a, "RSA {d}-bit", .{bitLen(r.n)}),
            .ec => |e| std.fmt.allocPrint(a, "ECDSA {s}", .{e.curve.name()}),
            .unsupported => |o| std.fmt.allocPrint(a, "unsupported key type {s}", .{try der.formatOid(a, o)}),
        };
    }

    pub fn eql(x: PublicKey, y: PublicKey) bool {
        return switch (x) {
            .rsa => |r| y == .rsa and std.mem.eql(u8, r.n, y.rsa.n) and std.mem.eql(u8, r.e, y.rsa.e),
            .ec => |e| y == .ec and e.curve == y.ec.curve and std.mem.eql(u8, e.point, y.ec.point),
            .unsupported => false,
        };
    }
};

/// How much a signature made with a key and hash can be relied on.
pub const Strength = struct {
    level: Level = .ok,
    /// What makes it weak or broken, e.g. "SHA-1" or "an RSA key of 1024
    /// bits".
    reason: []const u8 = "",

    pub const Level = enum { ok, weak, broken };
};

/// RSA keys under 1024 bits can be factored: their signatures are
/// forgeable. Keys under 2048 bits and SHA-1 (collisions) are weak.
pub fn strength(a: Allocator, key: PublicKey, hash: ?HashAlg) Allocator.Error!Strength {
    if (key == .rsa) {
        const bits = bitLen(key.rsa.n);
        if (bits < 1024) return .{ .level = .broken, .reason = try std.fmt.allocPrint(a, "an RSA key of {d} bits", .{bits}) };
        if (bits < 2048) return .{ .level = .weak, .reason = try std.fmt.allocPrint(a, "an RSA key of {d} bits", .{bits}) };
    }
    if (hash == .sha1) return .{ .level = .weak, .reason = "SHA-1" };
    return .{};
}

/// The weaker of two assessments.
pub fn weaker(x: Strength, y: Strength) Strength {
    return if (@backingInt(y.level) > @backingInt(x.level)) y else x;
}

/// Bits of an RSA modulus, 0 for other keys.
pub fn rsaBits(key: PublicKey) usize {
    return if (key == .rsa) bitLen(key.rsa.n) else 0;
}

fn bitLen(magnitude: []const u8) usize {
    var m = magnitude;
    while (m.len > 0 and m[0] == 0) m = m[1..];
    if (m.len == 0) return 0;
    return (m.len - 1) * 8 + (8 - @clz(m[0]));
}

/// Parse a SubjectPublicKeyInfo.
pub fn parsePublicKey(spki: Element) Error!PublicKey {
    if (spki.tag != der.tag.sequence) return error.InvalidDer;
    var r = spki.reader();
    const alg = try r.expect(der.tag.sequence);
    const key = try (try r.expect(der.tag.bit_string)).bitString();
    var ar = alg.reader();
    const alg_oid = try ar.expect(der.tag.oid);
    if (alg_oid.isOid(oids.rsa_encryption)) {
        var kr = (try der.parse(key)).reader();
        const n = try (try kr.expect(der.tag.integer)).unsignedInt();
        const e = try (try kr.expect(der.tag.integer)).unsignedInt();
        return .{ .rsa = .{ .n = n, .e = e } };
    }
    if (alg_oid.isOid(oids.ec_public_key)) {
        const params = try ar.next();
        if (params.tag == der.tag.oid) {
            if (Curve.fromOid(params.body)) |c| return .{ .ec = .{ .curve = c, .point = key } };
            return .{ .unsupported = params.body };
        }
        return .{ .unsupported = alg_oid.body };
    }
    return .{ .unsupported = alg_oid.body };
}

pub const Pss = struct { hash: HashAlg, mgf_hash: HashAlg, salt_len: usize };

/// A signature algorithm. The hash is null when the algorithm identifier
/// names only the key type (rsaEncryption, id-ecPublicKey), as CMS allows:
/// the digest algorithm then applies.
pub const Scheme = union(enum) {
    rsa_pkcs1: ?HashAlg,
    rsa_pss: Pss,
    ecdsa: ?HashAlg,

    pub fn hash(s: Scheme) ?HashAlg {
        return switch (s) {
            .rsa_pkcs1, .ecdsa => |h| h,
            .rsa_pss => |p| p.hash,
        };
    }

    pub fn describe(s: Scheme) []const u8 {
        return switch (s) {
            .rsa_pkcs1 => "PKCS#1 v1.5",
            .rsa_pss => "PSS",
            .ecdsa => "ECDSA",
        };
    }
};

/// The signature scheme of an AlgorithmIdentifier; null when unsupported.
pub fn schemeFromAlgId(alg: Element) Error!?Scheme {
    if (alg.tag != der.tag.sequence) return error.InvalidDer;
    var r = alg.reader();
    const o = try r.expect(der.tag.oid);
    const table = [_]struct { []const u8, Scheme }{
        .{ oids.rsa_encryption, .{ .rsa_pkcs1 = null } },
        .{ oids.sha1_with_rsa, .{ .rsa_pkcs1 = .sha1 } },
        .{ oids.sha224_with_rsa, .{ .rsa_pkcs1 = .sha224 } },
        .{ oids.sha256_with_rsa, .{ .rsa_pkcs1 = .sha256 } },
        .{ oids.sha384_with_rsa, .{ .rsa_pkcs1 = .sha384 } },
        .{ oids.sha512_with_rsa, .{ .rsa_pkcs1 = .sha512 } },
        .{ oids.ec_public_key, .{ .ecdsa = null } },
        .{ oids.ecdsa_with_sha1, .{ .ecdsa = .sha1 } },
        .{ oids.ecdsa_with_sha224, .{ .ecdsa = .sha224 } },
        .{ oids.ecdsa_with_sha256, .{ .ecdsa = .sha256 } },
        .{ oids.ecdsa_with_sha384, .{ .ecdsa = .sha384 } },
        .{ oids.ecdsa_with_sha512, .{ .ecdsa = .sha512 } },
    };
    for (table) |t| if (std.mem.eql(u8, o.body, t[0])) return t[1];
    if (!o.isOid(oids.rsassa_pss)) return null;

    // RSASSA-PSS-params (RFC 4055): defaults SHA-1, MGF1-SHA-1, salt 20.
    var pss: Pss = .{ .hash = .sha1, .mgf_hash = .sha1, .salt_len = 20 };
    const params = (try r.optional(der.tag.sequence)) orelse return .{ .rsa_pss = pss };
    var pr = params.reader();
    if (try pr.optional(der.tag.context(0, true))) |h| {
        var hr = (try h.child(der.tag.sequence)).reader();
        pss.hash = HashAlg.fromOid((try hr.expect(der.tag.oid)).body) orelse return null;
    }
    if (try pr.optional(der.tag.context(1, true))) |m| {
        var mr = (try m.child(der.tag.sequence)).reader();
        if (!(try mr.expect(der.tag.oid)).isOid(oids.mgf1)) return null;
        var hr = (try mr.expect(der.tag.sequence)).reader();
        pss.mgf_hash = HashAlg.fromOid((try hr.expect(der.tag.oid)).body) orelse return null;
    }
    if (try pr.optional(der.tag.context(2, true))) |s| {
        var sr = s.reader();
        const n = try (try sr.expect(der.tag.integer)).smallInt();
        if (n < 0 or n > 512) return error.InvalidDer;
        pss.salt_len = @intCast(n);
    }
    return .{ .rsa_pss = pss };
}

pub const VerifyError = error{ BadSignature, UnsupportedAlgorithm, InvalidKey };

/// Check `sig` over a message whose `hash` digest is `digest`.
pub fn verifyDigest(key: PublicKey, scheme: Scheme, hash: HashAlg, digest: []const u8, sig: []const u8) VerifyError!void {
    switch (scheme) {
        .rsa_pkcs1, .rsa_pss => {
            const rsa = switch (key) {
                .rsa => |r| r,
                else => return error.InvalidKey,
            };
            var em_buf: [512]u8 = undefined;
            const em = try rsaPublic(rsa.n, rsa.e, sig, &em_buf);
            if (scheme == .rsa_pkcs1) return pkcs1Check(em, hash, digest);
            const p = scheme.rsa_pss;
            if (p.hash != hash) return error.UnsupportedAlgorithm;
            return pssCheck(em, bitLen(rsa.n) - 1, p, digest);
        },
        .ecdsa => {
            const ec = switch (key) {
                .ec => |e| e,
                else => return error.InvalidKey,
            };
            return switch (ec.curve) {
                .p256 => ecdsaVerify(EcdsaP256, ec.point, digest, sig),
                .p384 => ecdsaVerify(EcdsaP384, ec.point, digest, sig),
            };
        },
    }
}

pub const EcdsaP256 = std.crypto.sign.ecdsa.Ecdsa(std.crypto.ecc.P256, std.crypto.hash.sha2.Sha256);
pub const EcdsaP384 = std.crypto.sign.ecdsa.Ecdsa(std.crypto.ecc.P384, std.crypto.hash.sha2.Sha384);

/// A digest as the `E.Hash`-sized input ECDSA expects: truncated to the
/// order's length, or left-padded (FIPS 186-4 6.4), so any hash works with
/// one instantiation per curve.
pub fn ecdsaInput(comptime E: type, digest: []const u8) [E.Hash.digest_length]u8 {
    var out: [E.Hash.digest_length]u8 = @splat(0);
    if (digest.len >= out.len) {
        @memcpy(&out, digest[0..out.len]);
    } else {
        @memcpy(out[out.len - digest.len ..], digest);
    }
    return out;
}

fn ecdsaVerify(comptime E: type, point: []const u8, digest: []const u8, sig_der: []const u8) VerifyError!void {
    const pk = E.PublicKey.fromSec1(point) catch return error.InvalidKey;
    const sig = E.Signature.fromDer(sig_der) catch return error.BadSignature;
    sig.verifyPrehashed(ecdsaInput(E, digest), pk) catch return error.BadSignature;
}

const RsaModulus = std.crypto.ff.Modulus(4096);

/// sig^e mod n as a big-endian string of the modulus length.
fn rsaPublic(n_bytes: []const u8, e_bytes: []const u8, sig_in: []const u8, buf: *[512]u8) VerifyError![]const u8 {
    if (n_bytes.len > 512) return error.UnsupportedAlgorithm;
    // Keys under 1024 bits can be factored; the public exponent must be
    // odd and at least 3 (RFC 8017 3.1).
    if (bitLen(n_bytes) < 1024 or e_bytes.len == 0 or e_bytes.len > 8) return error.InvalidKey;
    var e: u64 = 0;
    for (e_bytes) |b| e = (e << 8) | b;
    if (e < 3 or e % 2 == 0) return error.InvalidKey;
    const n = RsaModulus.fromBytes(n_bytes, .big) catch return error.InvalidKey;
    const k = n_bytes.len;
    // Some signers drop leading zero octets of the signature.
    if (sig_in.len > k) return error.BadSignature;
    var sig_buf: [512]u8 = @splat(0);
    @memcpy(sig_buf[k - sig_in.len .. k], sig_in);
    const s = RsaModulus.Fe.fromBytes(n, sig_buf[0..k], .big) catch return error.BadSignature;
    const m = n.powWithEncodedPublicExponent(s, e_bytes, .big) catch return error.InvalidKey;
    m.toBytes(buf[0..k], .big) catch return error.BadSignature;
    return buf[0..k];
}

/// DER DigestInfo for PKCS #1 v1.5, with or without the NULL parameters.
fn digestInfo(buf: []u8, hash: HashAlg, digest: []const u8, with_null: bool) []const u8 {
    var fba = std.heap.FixedBufferAllocator.init(buf);
    const a = fba.allocator();
    const alg = der.encode(a, der.tag.sequence, &.{
        der.encodeOid(a, hash.oid()) catch unreachable,
        if (with_null) "\x05\x00" else "",
    }) catch unreachable;
    const os = der.encode(a, der.tag.octet_string, &.{digest}) catch unreachable;
    return der.encode(a, der.tag.sequence, &.{ alg, os }) catch unreachable;
}

/// EMSA-PKCS1-v1_5 encoding of a digest into `em` (its whole length).
pub fn pkcs1Encode(em: []u8, hash: HashAlg, digest: []const u8) error{MessageTooLong}!void {
    var buf: [512]u8 = undefined;
    const t = digestInfo(&buf, hash, digest, true);
    if (em.len < t.len + 11) return error.MessageTooLong;
    em[0] = 0;
    em[1] = 1;
    @memset(em[2 .. em.len - t.len - 1], 0xFF);
    em[em.len - t.len - 1] = 0;
    @memcpy(em[em.len - t.len ..], t);
}

fn pkcs1Check(em: []const u8, hash: HashAlg, digest: []const u8) VerifyError!void {
    if (digest.len != hash.len()) return error.BadSignature;
    var buf: [512]u8 = undefined;
    var info_buf: [512]u8 = undefined;
    for ([_]bool{ true, false }) |with_null| {
        const t = digestInfo(&info_buf, hash, digest, with_null);
        if (em.len < t.len + 11) return error.BadSignature;
        const want = buf[0..em.len];
        want[0] = 0;
        want[1] = 1;
        @memset(want[2 .. want.len - t.len - 1], 0xFF);
        want[want.len - t.len - 1] = 0;
        @memcpy(want[want.len - t.len ..], t);
        if (std.mem.eql(u8, want, em)) return;
    }
    return error.BadSignature;
}

/// EMSA-PSS-VERIFY (RFC 8017 9.1.2).
fn pssCheck(em_full: []const u8, em_bits: usize, p: Pss, m_hash: []const u8) VerifyError!void {
    const h_len = p.hash.len();
    if (m_hash.len != h_len) return error.BadSignature;
    const em_len = (em_bits + 7) / 8;
    if (em_full.len < em_len) return error.BadSignature;
    for (em_full[0 .. em_full.len - em_len]) |b| if (b != 0) return error.BadSignature;
    const em = em_full[em_full.len - em_len ..];
    if (em_len < h_len + p.salt_len + 2 or em[em_len - 1] != 0xBC) return error.BadSignature;
    const db_len = em_len - h_len - 1;
    const masked = em[0..db_len];
    const h = em[db_len .. db_len + h_len];
    const zero_bits: u3 = @intCast(8 * em_len - em_bits);
    const top_mask: u8 = @as(u8, 0xFF) >> zero_bits;
    if (masked[0] & ~top_mask != 0) return error.BadSignature;

    var db: [512]u8 = undefined;
    var counter: u32 = 0;
    var off: usize = 0;
    while (off < db_len) : (counter += 1) {
        var c: [4]u8 = undefined;
        std.mem.writeInt(u32, &c, counter, .big);
        var out: [HashAlg.max_len]u8 = undefined;
        const blk = p.mgf_hash.digest(&.{ h, &c }, &out);
        const n = @min(blk.len, db_len - off);
        for (0..n) |i| db[off + i] = masked[off + i] ^ blk[i];
        off += n;
    }
    db[0] &= top_mask;
    const ps_len = db_len - p.salt_len - 1;
    for (db[0..ps_len]) |b| if (b != 0) return error.BadSignature;
    if (db[ps_len] != 1) return error.BadSignature;
    const salt = db[db_len - p.salt_len .. db_len];
    var out: [HashAlg.max_len]u8 = undefined;
    const zeros: [8]u8 = @splat(0);
    const h2 = p.hash.digest(&.{ &zeros, m_hash, salt }, &out);
    if (!std.mem.eql(u8, h, h2)) return error.BadSignature;
}

// Certificates

pub const Certificate = struct {
    /// The whole certificate.
    der: []const u8,
    /// TBSCertificate, the signed part.
    tbs: []const u8,
    version: i64,
    /// Serial number INTEGER contents.
    serial: []const u8,
    /// Names: the complete Name elements (tag and length included).
    issuer: []const u8,
    subject: []const u8,
    not_before: i64,
    not_after: i64,
    /// SubjectPublicKeyInfo element.
    spki: []const u8,
    public_key: PublicKey,
    sig_alg: Element,
    signature: []const u8,
    /// basicConstraints cA (null without the extension).
    is_ca: ?bool = null,
    /// basicConstraints pathLenConstraint: how many intermediates may follow.
    path_len: ?u64 = null,
    /// keyUsage bits as in the BIT STRING, first octet in the high byte.
    key_usage: ?u16 = null,
    subject_key_id: ?[]const u8 = null,
    /// Values (DER) of the authorityInfoAccess, cRLDistributionPoints and
    /// extKeyUsage extensions, read on demand (see `urls`, `hasKeyPurpose`).
    authority_info_access: ?[]const u8 = null,
    crl_distribution_points: ?[]const u8 = null,
    ext_key_usage: ?[]const u8 = null,
    ext_key_usage_critical: bool = false,
    /// id-pkix-ocsp-nocheck: a delegated OCSP responder whose own
    /// revocation is not to be checked.
    ocsp_nocheck: bool = false,
    /// Values (DER) of subjectAltName and nameConstraints.
    subject_alt_name: ?[]const u8 = null,
    name_constraints: ?[]const u8 = null,
    /// Values (DER) of certificatePolicies, policyMappings,
    /// policyConstraints and inhibitAnyPolicy, read by `policyViolation`.
    certificate_policies: ?[]const u8 = null,
    policy_mappings: ?[]const u8 = null,
    policy_constraints: ?[]const u8 = null,
    inhibit_any_policy: ?[]const u8 = null,
    /// The OID of a critical extension this module does not know: the
    /// certificate must not be used (RFC 5280 4.2).
    unknown_critical: ?[]const u8 = null,

    pub const key_usage_digital_signature: u16 = 0x8000;
    pub const key_usage_non_repudiation: u16 = 0x4000;
    pub const key_usage_cert_sign: u16 = 0x0400;
    pub const key_usage_crl_sign: u16 = 0x0200;

    pub fn parse(bytes: []const u8) Error!Certificate {
        const cert = try der.parse(bytes);
        if (cert.tag != der.tag.sequence) return error.InvalidDer;
        var r = cert.reader();
        const tbs = try r.expect(der.tag.sequence);
        const sig_alg = try r.expect(der.tag.sequence);
        const sig = try (try r.expect(der.tag.bit_string)).bitString();

        var t = tbs.reader();
        var version: i64 = 1;
        if (try t.optional(der.tag.context(0, true))) |v| {
            var vr = v.reader();
            const v0 = try (try vr.expect(der.tag.integer)).smallInt();
            if (v0 < 0 or v0 > 2) return error.InvalidDer; // v1, v2 or v3
            version = v0 + 1;
        }
        const serial = try t.expect(der.tag.integer);
        // The signature algorithm, repeated inside the signed part: it
        // must be the same (RFC 5280 4.1.1.2), or the algorithm the
        // issuer signed is not the one checked.
        const inner_alg = try t.expect(der.tag.sequence);
        if (!std.mem.eql(u8, inner_alg.raw, sig_alg.raw)) return error.InvalidDer;
        const issuer = try t.expect(der.tag.sequence);
        const validity = try t.expect(der.tag.sequence);
        var vr = validity.reader();
        const not_before = try der.parseTime(try vr.next());
        const not_after = try der.parseTime(try vr.next());
        const subject = try t.expect(der.tag.sequence);
        const spki = try t.expect(der.tag.sequence);
        var c: Certificate = .{
            .der = cert.raw,
            .tbs = tbs.raw,
            .version = version,
            .serial = serial.body,
            .issuer = issuer.raw,
            .subject = subject.raw,
            .not_before = not_before,
            .not_after = not_after,
            .spki = spki.raw,
            .public_key = try parsePublicKey(spki),
            .sig_alg = sig_alg,
            .signature = sig,
        };
        _ = try t.optional(der.tag.context(1, false));
        _ = try t.optional(der.tag.context(2, false));
        if (try t.optional(der.tag.context(3, true))) |wrapper| {
            var er = (try wrapper.child(der.tag.sequence)).reader();
            while (!er.atEnd()) try c.extension(try er.expect(der.tag.sequence));
        }
        return c;
    }

    fn extension(c: *Certificate, ext: Element) Error!void {
        var r = ext.reader();
        const id = try r.expect(der.tag.oid);
        const critical = if (try r.optional(der.tag.boolean)) |b| b.body.len == 1 and b.body[0] != 0 else false;
        const value = (try r.expect(der.tag.octet_string)).body;
        if (critical and c.unknown_critical == null) {
            const known = for (known_extensions) |k| {
                if (std.mem.eql(u8, id.body, k)) break true;
            } else false;
            if (!known) c.unknown_critical = id.body;
        }
        if (id.isOid(oids.basic_constraints)) {
            var br = (try der.parse(value)).reader();
            c.is_ca = if (try br.optional(der.tag.boolean)) |b| (b.body.len == 1 and b.body[0] != 0) else false;
            if (try br.optional(der.tag.integer)) |n| c.path_len = std.math.cast(u64, try n.smallInt()) orelse return error.InvalidDer;
        } else if (id.isOid(oids.key_usage)) {
            const bs = try der.parse(value);
            if (bs.tag != der.tag.bit_string or bs.body.len < 2) return error.InvalidDer;
            var ku: u16 = @as(u16, bs.body[1]) << 8;
            if (bs.body.len > 2) ku |= bs.body[2];
            c.key_usage = ku;
        } else if (id.isOid(oids.subject_key_id)) {
            const os = try der.parse(value);
            if (os.tag != der.tag.octet_string) return error.InvalidDer;
            c.subject_key_id = os.body;
        } else if (id.isOid(oids.authority_info_access)) {
            c.authority_info_access = value;
        } else if (id.isOid(oids.crl_distribution_points)) {
            c.crl_distribution_points = value;
        } else if (id.isOid(oids.ext_key_usage)) {
            c.ext_key_usage = value;
            c.ext_key_usage_critical = critical;
        } else if (id.isOid(oids.ocsp_nocheck)) {
            c.ocsp_nocheck = true;
        } else if (id.isOid(oids.subject_alt_name)) {
            c.subject_alt_name = value;
        } else if (id.isOid(oids.name_constraints)) {
            c.name_constraints = value;
        } else if (id.isOid(oids.certificate_policies)) {
            c.certificate_policies = value;
        } else if (id.isOid(oids.policy_mappings)) {
            c.policy_mappings = value;
        } else if (id.isOid(oids.policy_constraints)) {
            c.policy_constraints = value;
        } else if (id.isOid(oids.inhibit_any_policy)) {
            c.inhibit_any_policy = value;
        }
    }

    /// Whether the certificate may be used for `purpose` as far as its
    /// extended key usage tells: a CA's limits what it may issue for.
    /// Without the extension, any purpose.
    pub fn allows(c: *const Certificate, purpose: Purpose) bool {
        if (c.ext_key_usage == null) return true;
        if (c.hasKeyPurpose(oids.any_ext_key_usage)) return true;
        return switch (purpose) {
            .documents => c.hasKeyPurpose(oids.kp_email_protection) or c.hasKeyPurpose(oids.kp_document_signing) or
                c.hasKeyPurpose(oids.ms_document_signing) or c.hasKeyPurpose(oids.adobe_authentic_documents),
            .time_stamping => c.hasKeyPurpose(oids.kp_time_stamping),
            .any => true,
        };
    }

    /// The purposes extKeyUsage lists, as text ("TLS server
    /// authentication, ...").
    pub fn purposes(c: *const Certificate, a: Allocator) (Error || Allocator.Error)![]const u8 {
        const v = c.ext_key_usage orelse return "";
        var r = (try der.parse(v)).reader();
        var parts: std.ArrayList([]const u8) = .empty;
        const names = [_]struct { []const u8, []const u8 }{
            .{ oids.kp_server_auth, "TLS server authentication" },
            .{ oids.kp_client_auth, "TLS client authentication" },
            .{ oids.kp_code_signing, "code signing" },
            .{ oids.kp_email_protection, "e-mail protection" },
            .{ oids.kp_time_stamping, "time stamping" },
            .{ oids.kp_ocsp_signing, "OCSP signing" },
        };
        while (!r.atEnd()) {
            const o = try r.expect(der.tag.oid);
            const text = for (names) |n| {
                if (std.mem.eql(u8, n[0], o.body)) break n[1];
            } else try der.formatOid(a, o.body);
            try parts.append(a, text);
        }
        return std.mem.join(a, ", ", parts.items);
    }

    /// Whether extKeyUsage lists `purpose` (an id-kp OID). A malformed
    /// extension lists nothing.
    pub fn hasKeyPurpose(c: *const Certificate, purpose: []const u8) bool {
        const v = c.ext_key_usage orelse return false;
        const seq = der.parse(v) catch return false;
        if (seq.tag != der.tag.sequence) return false;
        var r = seq.reader();
        while (!r.atEnd()) {
            const o = r.expect(der.tag.oid) catch return false;
            if (std.mem.eql(u8, o.body, purpose)) return true;
        }
        return false;
    }

    pub const UrlKind = enum {
        /// authorityInfoAccess id-ad-ocsp
        ocsp,
        /// authorityInfoAccess id-ad-caIssuers
        ca_issuers,
        /// cRLDistributionPoints full names
        crl,
    };

    /// The URIs of one kind the certificate names (any scheme; callers
    /// pick the ones they can use). Malformed extensions yield none.
    pub fn urls(c: *const Certificate, a: Allocator, kind: UrlKind) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        switch (kind) {
            .ocsp, .ca_issuers => {
                const v = c.authority_info_access orelse return out.items;
                const method = if (kind == .ocsp) oids.ad_ocsp else oids.ad_ca_issuers;
                var r = (der.parse(v) catch return out.items).reader();
                while (!r.atEnd()) {
                    var ad = (r.expect(der.tag.sequence) catch break).reader();
                    const m = ad.expect(der.tag.oid) catch break;
                    const loc = ad.next() catch break;
                    if (std.mem.eql(u8, m.body, method) and loc.tag == der.tag.context(6, false)) try out.append(a, loc.body);
                }
            },
            .crl => {
                const v = c.crl_distribution_points orelse return out.items;
                var r = (der.parse(v) catch return out.items).reader();
                while (!r.atEnd()) {
                    var dp = (r.expect(der.tag.sequence) catch break).reader();
                    // distributionPoint [0] { fullName [0] GeneralNames }
                    const name = (dp.optional(der.tag.context(0, true)) catch break) orelse continue;
                    const full = name.child(der.tag.context(0, true)) catch continue;
                    var gr = full.reader();
                    while (!gr.atEnd()) {
                        const g = gr.next() catch break;
                        if (g.tag == der.tag.context(6, false)) try out.append(a, g.body);
                    }
                }
            },
        }
        return out.items;
    }

    /// The subjectPublicKey BIT STRING's value, which OCSP identifies
    /// keys by.
    pub fn publicKeyBits(c: *const Certificate) Error![]const u8 {
        var r = (try der.parse(c.spki)).reader();
        _ = try r.expect(der.tag.sequence);
        const bits = try r.expect(der.tag.bit_string);
        if (bits.body.len == 0) return error.InvalidDer;
        return bits.body[1..];
    }

    pub fn selfIssued(c: *const Certificate) bool {
        return std.mem.eql(u8, c.issuer, c.subject);
    }

    pub fn validAt(c: *const Certificate, t: i64) bool {
        return t >= c.not_before and t <= c.not_after;
    }

    /// Whether `issuer`'s key signed this certificate.
    pub fn signedBy(c: *const Certificate, issuer: *const Certificate) bool {
        if (!std.mem.eql(u8, c.issuer, issuer.subject)) return false;
        return verifySigned(c.tbs, c.sig_alg, c.signature, issuer.public_key);
    }
};

/// Verify a signature whose algorithm identifier names the hash.
pub fn verifySigned(message: []const u8, alg: Element, sig: []const u8, key: PublicKey) bool {
    const scheme = (schemeFromAlgId(alg) catch return false) orelse return false;
    const hash = scheme.hash() orelse return false;
    var out: [HashAlg.max_len]u8 = undefined;
    const d = hash.digest(&.{message}, &out);
    verifyDigest(key, scheme, hash, d, sig) catch return false;
    return true;
}

/// The value of the first attribute `attr_oid` in a Name, as UTF-8.
pub fn nameAttribute(a: Allocator, name: []const u8, attr_oid: []const u8) (Error || Allocator.Error)!?[]const u8 {
    var r = (try der.parse(name)).reader();
    while (!r.atEnd()) {
        var rdn = (try r.expect(der.tag.set)).reader();
        while (!rdn.atEnd()) {
            var atv = (try rdn.expect(der.tag.sequence)).reader();
            const t = try atv.expect(der.tag.oid);
            const v = try atv.next();
            if (std.mem.eql(u8, t.body, attr_oid)) return try stringValue(a, v);
        }
    }
    return null;
}

const attribute_names = [_]struct { []const u8, []const u8 }{
    .{ "CN", oids.common_name },
    .{ "O", oids.organization },
    .{ "OU", der.oid("2.5.4.11") },
    .{ "C", der.oid("2.5.4.6") },
    .{ "ST", der.oid("2.5.4.8") },
    .{ "L", der.oid("2.5.4.7") },
    .{ "serialNumber", der.oid("2.5.4.5") },
    .{ "emailAddress", der.oid("1.2.840.113549.1.9.1") },
    .{ "DC", der.oid("0.9.2342.19200300.100.1.25") },
    .{ "GN", der.oid("2.5.4.42") },
    .{ "SN", der.oid("2.5.4.4") },
    .{ "title", der.oid("2.5.4.12") },
    .{ "organizationIdentifier", der.oid("2.5.4.97") },
};

/// A Name as text, most significant RDN last ("CN=..., O=..., C=...").
pub fn formatName(a: Allocator, name: []const u8) (Error || Allocator.Error)![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var r = (try der.parse(name)).reader();
    while (!r.atEnd()) {
        var rdn = (try r.expect(der.tag.set)).reader();
        while (!rdn.atEnd()) {
            var atv = (try rdn.expect(der.tag.sequence)).reader();
            const t = try atv.expect(der.tag.oid);
            const v = try atv.next();
            var key: []const u8 = try der.formatOid(a, t.body);
            for (attribute_names) |an| if (std.mem.eql(u8, an[1], t.body)) {
                key = an[0];
            };
            try parts.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ key, try stringValue(a, v) }));
        }
    }
    std.mem.reverse([]const u8, parts.items);
    return std.mem.join(a, ", ", parts.items);
}

/// A directory string as UTF-8. T61String is read as Latin-1.
fn stringValue(a: Allocator, v: Element) Allocator.Error![]const u8 {
    switch (v.tag) {
        der.tag.utf8_string, der.tag.printable_string, der.tag.ia5_string => {
            return if (std.unicode.utf8ValidateSlice(v.body)) v.body else latin1(a, v.body);
        },
        der.tag.bmp_string => {
            var out: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (i + 1 < v.body.len) : (i += 2) {
                const cu = std.mem.readInt(u16, v.body[i..][0..2], .big);
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(if (std.unicode.isSurrogateCodepoint(cu)) 0xFFFD else cu, &buf) catch continue;
                try out.appendSlice(a, buf[0..n]);
            }
            return out.items;
        },
        der.tag.universal_string => {
            var out: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (i + 3 < v.body.len) : (i += 4) {
                const cp = std.mem.readInt(u32, v.body[i..][0..4], .big);
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(std.math.cast(u21, cp) orelse 0xFFFD, &buf) catch continue;
                try out.appendSlice(a, buf[0..n]);
            }
            return out.items;
        },
        else => return latin1(a, v.body),
    }
}

fn latin1(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (bytes) |b| {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(if (b < 0x20) '?' else b, &buf) catch unreachable;
        try out.appendSlice(a, buf[0..n]);
    }
    return out.items;
}

/// Common name, else organization, else the whole name.
pub fn displayName(a: Allocator, name: []const u8) (Error || Allocator.Error)![]const u8 {
    if (try nameAttribute(a, name, oids.common_name)) |cn| return cn;
    if (try nameAttribute(a, name, oids.organization)) |o| return o;
    return formatName(a, name);
}

/// The contents of a Name element (the key std's Bundle indexes roots by).
fn nameBody(name: []const u8) []const u8 {
    const e = der.parse(name) catch return name;
    return e.body;
}

// Trust

/// What a certificate chain is checked for.
pub const Purpose = enum {
    /// Signing documents: an extended key usage, in the signer's
    /// certificate or a CA's, must include e-mail protection, document
    /// signing (RFC 9336 or Microsoft's), Adobe Authentic Documents or any
    /// purpose. Certificates for web servers are not for signing.
    documents,
    /// RFC 3161 time stamps: the authority's certificate has the critical
    /// extended key usage id-kp-timeStamping.
    time_stamping,
    /// Not checked here (OCSP responders are checked where used).
    any,

    fn text(p: Purpose) []const u8 {
        return switch (p) {
            .documents => "signing documents",
            .time_stamping => "time stamping",
            .any => "this purpose",
        };
    }
};

pub const Trust = struct {
    trusted: bool,
    /// Why the chain is (not) trusted.
    message: []const u8,
    /// Subjects from the signer up, as far as the chain could be built.
    chain: []const []const u8,
    /// Trusted, but through a weak signature in the chain (SHA-1, an RSA
    /// key under 2048 bits): what.
    weak: ?[]const u8 = null,
    /// The trusted root the chain ends at.
    root: ?Certificate = null,
};

/// Build a chain from `leaf` through `pool` (certificates that came with
/// the signature) to a root in `roots`, checking every link's signature,
/// that every certificate is valid at `at` (Unix seconds), the CA
/// constraints (basicConstraints, keyUsage, path length, name
/// constraints), certificate policies (RFC 5280 6.1), unknown critical
/// extensions, weak algorithms, and that the chain may be used for
/// `purpose`. The root's own path length and name constraints apply too;
/// its policy extensions do not, as policy processing starts below the
/// trust anchor.
pub fn evaluateTrust(a: Allocator, leaf: *const Certificate, pool: []const Certificate, roots: *const Bundle, at: i64, purpose: Purpose) (Error || Allocator.Error)!Trust {
    var chain: std.ArrayList([]const u8) = .empty;
    // The certificates from the leaf up, the root last once found.
    var certs: std.ArrayList(Certificate) = .empty;
    var cur = leaf;
    var depth: usize = 0;
    // Non-self-issued intermediates between the leaf and `cur`.
    var intermediates: u64 = 0;
    const max_issuer_checks = 16;
    var issuer_checks: usize = 0;
    switch (purpose) {
        .documents => if (!leaf.allows(.documents))
            return untrusted(a, &.{try formatName(a, leaf.subject)}, "the certificate is not for signing documents: its extended key usage allows {s}", .{try leaf.purposes(a)}),
        .time_stamping => if (!leaf.hasKeyPurpose(oids.kp_time_stamping) or !leaf.ext_key_usage_critical)
            return untrusted(a, &.{try formatName(a, leaf.subject)}, "the certificate is not a time-stamping authority's: it lacks the critical extended key usage id-kp-timeStamping (RFC 3161)", .{}),
        .any => {},
    }
    while (depth < 12) : (depth += 1) {
        try chain.append(a, try formatName(a, cur.subject));
        try certs.append(a, cur.*);
        if (cur.unknown_critical) |o| return untrusted(a, chain.items, "certificate '{s}' has a critical extension pdftools does not process ({s})", .{ try displayName(a, cur.subject), try der.formatOid(a, o) });
        if (depth > 0) {
            if (!cur.validAt(at)) return untrusted(a, chain.items, "issuer certificate '{s}' was not valid at the signing time", .{try displayName(a, cur.subject)});
            // RFC 5280 6.1.4 (k), (n): an intermediate must be a v3 CA
            // certificate (v1 and v2 have no basicConstraints) allowed to
            // sign certificates.
            if (!(cur.is_ca orelse false)) return untrusted(a, chain.items, "issuer certificate '{s}' is not a CA certificate", .{try displayName(a, cur.subject)});
            if (cur.key_usage) |ku| if (ku & Certificate.key_usage_cert_sign == 0)
                return untrusted(a, chain.items, "issuer certificate '{s}' may not sign certificates", .{try displayName(a, cur.subject)});
            if (cur.path_len) |n| if (intermediates > n)
                return untrusted(a, chain.items, "issuer certificate '{s}' allows {d} intermediate certificate(s) below it", .{ try displayName(a, cur.subject), n });
            if (!cur.allows(purpose))
                return untrusted(a, chain.items, "issuer certificate '{s}' may not issue certificates for {s}: its extended key usage allows {s}", .{ try displayName(a, cur.subject), purpose.text(), try cur.purposes(a) });
            if (!cur.selfIssued()) intermediates += 1;
        }
        // The certificate itself is a trusted root (same name and key).
        if (rootFor(roots, nameBody(cur.subject))) |root| {
            if (std.mem.eql(u8, root.spki, cur.spki)) return finish(a, &chain, certs.items, root, "trusted root '{s}'");
        }
        // Issued by a trusted root.
        if (rootFor(roots, nameBody(cur.issuer))) |root| {
            if (try brokenIssuer(a, chain.items, cur, &root)) |t| return t;
            if (cur.signedBy(&root)) {
                if (!root.validAt(at)) return untrusted(a, chain.items, "root certificate '{s}' was not valid at the signing time", .{try displayName(a, root.subject)});
                // A pinned end-entity certificate is trusted itself (above),
                // not as an issuer of others.
                const ku_ok = if (root.key_usage) |ku| ku & Certificate.key_usage_cert_sign != 0 else true;
                if (!(root.is_ca orelse true) or !ku_ok) return untrusted(a, chain.items, "trusted certificate '{s}' is not a CA certificate", .{try displayName(a, root.subject)});
                // The root's own path length counts, as for a root that
                // came with the signature (above) and as OpenSSL does.
                if (root.path_len) |n| if (intermediates > n)
                    return untrusted(a, chain.items, "root certificate '{s}' allows {d} intermediate certificate(s) below it", .{ try displayName(a, root.subject), n });
                try chain.append(a, try formatName(a, root.subject));
                try certs.append(a, root);
                return finish(a, &chain, certs.items, root, "chain to trusted root '{s}'");
            }
        }
        if (cur.selfIssued()) {
            if (depth == 0) return untrusted(a, chain.items, "self-signed certificate, not a trusted root", .{});
            return untrusted(a, chain.items, "root '{s}' is not trusted", .{try displayName(a, cur.subject)});
        }
        const next = for (pool) |*c| {
            if (c == cur or std.mem.eql(u8, c.der, cur.der) or !std.mem.eql(u8, cur.issuer, c.subject)) continue;
            // Every candidate costs a public-key operation; a signature
            // carrying thousands of same-named decoys must not.
            if (issuer_checks == max_issuer_checks) return untrusted(a, chain.items, "too many candidate issuer certificates", .{});
            issuer_checks += 1;
            if (try brokenIssuer(a, chain.items, cur, c)) |t| return t;
            if (cur.signedBy(c)) break c;
        } else return untrusted(a, chain.items, "issuer '{s}' not found among the signature's certificates or the trusted roots", .{try displayName(a, cur.issuer)});
        cur = next;
    }
    return untrusted(a, chain.items, "certificate chain too long", .{});
}

/// A link that cannot be relied on whether or not it verifies: `cert`
/// signed with MD5, or by an RSA key under 1024 bits.
fn brokenIssuer(a: Allocator, chain: []const []const u8, cert: *const Certificate, issuer: *const Certificate) (Error || Allocator.Error)!?Trust {
    if (!std.mem.eql(u8, cert.issuer, issuer.subject)) return null;
    if (isMd5Alg(cert.sig_alg)) return try untrusted(a, chain, "certificate '{s}' is signed with MD5, which is broken", .{try displayName(a, cert.subject)});
    const st = try strength(a, issuer.public_key, null);
    if (st.level == .broken) return try untrusted(a, chain, "certificate '{s}' is signed with {s}, which can be broken", .{ try displayName(a, cert.subject), st.reason });
    return null;
}

fn isMd5Alg(alg: Element) bool {
    const o = alg.child(der.tag.oid) catch return false;
    return o.isOid(der.oid("1.2.840.113549.1.1.4")) or o.isOid(der.oid("1.2.840.113549.1.1.2"));
}

/// A chain that reached a trusted root: its name constraints and
/// certificate policies, then how strong its signatures are.
fn finish(a: Allocator, chain: *std.ArrayList([]const u8), certs: []const Certificate, root: Certificate, comptime fmt: []const u8) (Error || Allocator.Error)!Trust {
    if (try nameConstraintsViolation(a, certs)) |msg| return untrusted(a, chain.items, "{s}", .{msg});
    if (try policyViolation(a, certs)) |msg| return untrusted(a, chain.items, "{s}", .{msg});
    var worst: Strength = .{};
    var weak_cert: ?*const Certificate = null;
    if (certs.len >= 2) for (certs[0 .. certs.len - 1], certs[1..]) |*c, *issuer| {
        const scheme = (schemeFromAlgId(c.sig_alg) catch null) orelse continue;
        const st = try strength(a, issuer.public_key, scheme.hash());
        if (@backingInt(st.level) > @backingInt(worst.level)) {
            worst = st;
            weak_cert = c;
        }
    };
    return .{
        .trusted = true,
        .message = try std.fmt.allocPrint(a, fmt, .{try displayName(a, root.subject)}),
        .chain = chain.items,
        .root = root,
        .weak = if (weak_cert) |c| try std.fmt.allocPrint(a, "certificate '{s}' is signed with {s}, which is weak", .{ try displayName(a, c.subject), worst.reason }) else null,
    };
}

// Name constraints (RFC 5280 4.2.1.10): e-mail addresses, DNS names and
// directory names. Other name forms are not constrained.

const NameKind = enum { email, dns, directory };

/// The first name of `certs` (leaf first, root last) that a CA's name
/// constraints above it forbid, as a message.
fn nameConstraintsViolation(a: Allocator, certs: []const Certificate) (Error || Allocator.Error)!?[]const u8 {
    for (certs, 0..) |*ca, i| {
        const nc = ca.name_constraints orelse continue;
        var permitted: ?Element = null;
        var excluded: ?Element = null;
        var r = (try der.parse(nc)).reader();
        if (try r.optional(der.tag.context(0, true))) |p| permitted = p;
        if (try r.optional(der.tag.context(1, true))) |e| excluded = e;
        for (certs[0..i], 0..) |*c, j| {
            // Self-issued CA certificates are exempt, the leaf is not.
            if (j > 0 and c.selfIssued()) continue;
            var names: std.ArrayList(Name) = .empty;
            try subjectNames(a, c, &names);
            for (names.items) |n| {
                if (permitted) |p| if (!try permits(p, n)) return try std.fmt.allocPrint(a, "certificate '{s}' has a name ({s}) outside what '{s}' may certify", .{ try displayName(a, c.subject), try n.describe(a), try displayName(a, ca.subject) });
                if (excluded) |e| if (try matchesAny(e, n)) return try std.fmt.allocPrint(a, "certificate '{s}' has a name ({s}) that '{s}' may not certify", .{ try displayName(a, c.subject), try n.describe(a), try displayName(a, ca.subject) });
            }
        }
    }
    return null;
}

const Name = struct {
    kind: NameKind,
    /// The address or DNS name, or the Name element.
    value: []const u8,

    fn describe(n: Name, a: Allocator) (Error || Allocator.Error)![]const u8 {
        return switch (n.kind) {
            .email, .dns => n.value,
            .directory => formatName(a, n.value),
        };
    }
};

/// The subject name, e-mail addresses in it, and the subjectAltName's
/// e-mail addresses, DNS names and directory names.
fn subjectNames(a: Allocator, c: *const Certificate, out: *std.ArrayList(Name)) (Error || Allocator.Error)!void {
    const subj = try der.parse(c.subject);
    if (subj.body.len > 0) try out.append(a, .{ .kind = .directory, .value = c.subject });
    var rr = subj.reader();
    while (!rr.atEnd()) {
        var rdn = (try rr.expect(der.tag.set)).reader();
        while (!rdn.atEnd()) {
            var atv = (try rdn.expect(der.tag.sequence)).reader();
            const t = try atv.expect(der.tag.oid);
            const v = try atv.next();
            if (std.mem.eql(u8, t.body, oids.email_address)) try out.append(a, .{ .kind = .email, .value = v.body });
        }
    }
    const san = c.subject_alt_name orelse return;
    var r = (try der.parse(san)).reader();
    while (!r.atEnd()) {
        const g = try r.next();
        if (generalName(g)) |n| try out.append(a, n);
    }
}

fn generalName(g: Element) ?Name {
    if (g.tag == der.tag.context(1, false)) return .{ .kind = .email, .value = g.body };
    if (g.tag == der.tag.context(2, false)) return .{ .kind = .dns, .value = g.body };
    if (g.tag == der.tag.context(4, true)) {
        const n = g.child(der.tag.sequence) catch return null;
        return .{ .kind = .directory, .value = n.raw };
    }
    return null;
}

/// Whether permittedSubtrees allow `n`: true when they hold no subtree of
/// its kind.
fn permits(subtrees: Element, n: Name) Error!bool {
    var any_of_kind = false;
    var r = subtrees.reader();
    while (!r.atEnd()) {
        var st = (try r.expect(der.tag.sequence)).reader();
        const base = generalName(try st.next()) orelse continue;
        if (base.kind != n.kind) continue;
        any_of_kind = true;
        if (try nameMatches(base, n)) return true;
    }
    return !any_of_kind;
}

fn matchesAny(subtrees: Element, n: Name) Error!bool {
    var r = subtrees.reader();
    while (!r.atEnd()) {
        var st = (try r.expect(der.tag.sequence)).reader();
        const base = generalName(try st.next()) orelse continue;
        if (base.kind == n.kind and try nameMatches(base, n)) return true;
    }
    return false;
}

fn nameMatches(base: Name, n: Name) Error!bool {
    switch (n.kind) {
        .dns => {
            const b = std.mem.trimStart(u8, base.value, ".");
            if (b.len == 0) return true;
            if (std.ascii.eqlIgnoreCase(n.value, b)) return true;
            return n.value.len > b.len and n.value[n.value.len - b.len - 1] == '.' and std.ascii.endsWithIgnoreCase(n.value, b);
        },
        .email => {
            const at = std.mem.lastIndexOfScalar(u8, n.value, '@') orelse return false;
            const host = n.value[at + 1 ..];
            if (std.mem.indexOfScalar(u8, base.value, '@') != null) {
                // A mailbox: the local part exactly, the host in any case.
                const bat = std.mem.lastIndexOfScalar(u8, base.value, '@').?;
                return std.mem.eql(u8, base.value[0..bat], n.value[0..at]) and std.ascii.eqlIgnoreCase(base.value[bat + 1 ..], host);
            }
            if (base.value.len > 0 and base.value[0] == '.') {
                // Any host in the domain, not the domain itself.
                return host.len > base.value.len and std.ascii.endsWithIgnoreCase(host, base.value);
            }
            return std.ascii.eqlIgnoreCase(host, base.value);
        },
        .directory => {
            // The constraint's RDNs begin the name's.
            var br = (try der.parse(base.value)).reader();
            var nr = (try der.parse(n.value)).reader();
            while (!br.atEnd()) {
                if (nr.atEnd()) return false;
                const x = try br.next();
                const y = try nr.next();
                if (!std.mem.eql(u8, x.raw, y.raw)) return false;
            }
            return true;
        },
    }
}

// Certificate policies (RFC 5280 6.1), with the inputs of a document
// verifier: user-initial-policy-set {anyPolicy}, and neither explicit
// policy nor an inhibition to begin with. So a chain fails when a
// certificate in it requires an explicit policy (requireExplicitPolicy)
// and no policy is valid for the whole chain, or when its policy
// extensions are malformed.
// Policy mappings can make the valid_policy_tree grow exponentially with
// the length of the chain (OpenSSL's CVE-2023-0464), so the tree and the
// work are capped, and a chain over either is not trusted.

/// Nodes the valid_policy_tree may have (OpenSSL's limit too).
const max_policy_nodes = 1000;
/// Comparisons of policy identifiers and other steps, for a whole chain.
const max_policy_work = 1 << 20;

const PolicyNode = struct {
    /// valid_policy: the contents of an OID.
    policy: []const u8,
    /// The parent's index (the root's own).
    parent: u32,
    /// expected_policy_set once a policy mapping set it; until then
    /// {policy}.
    mapped: ?[]const []const u8 = null,
    /// Children not deleted.
    children: u32 = 0,
    deleted: bool = false,
};

/// valid_policy_tree: its nodes in order of depth, so a parent comes
/// before its children.
const PolicyTree = struct {
    a: Allocator,
    nodes: std.ArrayList(PolicyNode) = .empty,
    /// The tree is NULL: its root was deleted.
    empty: bool = false,
    work: usize = 0,

    const Fail = error{ PolicyTreeTooLarge, PolicyWorkExceeded } || Allocator.Error;

    fn charge(t: *PolicyTree, n: usize) Fail!void {
        t.work +|= n;
        if (t.work > max_policy_work) return error.PolicyWorkExceeded;
    }

    fn same(t: *PolicyTree, x: []const u8, y: []const u8) Fail!bool {
        try t.charge(1);
        return std.mem.eql(u8, x, y);
    }

    fn add(t: *PolicyTree, parent: usize, policy: []const u8, mapped: ?[]const []const u8) Fail!void {
        if (t.nodes.items.len >= max_policy_nodes) return error.PolicyTreeTooLarge;
        try t.charge(1);
        try t.nodes.append(t.a, .{ .policy = policy, .parent = @intCast(parent), .mapped = mapped });
        t.nodes.items[parent].children += 1;
    }

    /// Whether `p` is in the expected_policy_set of node `i`.
    fn expects(t: *PolicyTree, i: usize, p: []const u8) Fail!bool {
        const n = t.nodes.items[i];
        const set = n.mapped orelse return t.same(n.policy, p);
        for (set) |q| if (try t.same(q, p)) return true;
        return false;
    }

    /// The anyPolicy node among nodes[from..to] (a depth has one at most).
    fn anyPolicyNode(t: *PolicyTree, from: usize, to: usize) Fail!?usize {
        for (from..to) |i| {
            const n = t.nodes.items[i];
            if (!n.deleted and try t.same(n.policy, oids.any_policy)) return i;
        }
        return null;
    }

    /// Delete node `i`, which has no children.
    fn delete(t: *PolicyTree, i: usize) void {
        const n = &t.nodes.items[i];
        n.deleted = true;
        if (i == 0) t.empty = true else t.nodes.items[n.parent].children -= 1;
    }

    /// Delete the nodes before `end` (the depths above the one being
    /// built) that are left without children, from the bottom up.
    fn prune(t: *PolicyTree, end: usize) Fail!void {
        try t.charge(end);
        var i = end;
        while (i > 0) {
            i -= 1;
            const n = t.nodes.items[i];
            if (!n.deleted and n.children == 0) t.delete(i);
        }
    }
};

/// A certificate's policy extensions, read.
const PolicyInfo = struct {
    /// certificatePolicies: its policies other than anyPolicy; null
    /// without the extension.
    policies: ?[]const []const u8 = null,
    any_policy: bool = false,
    /// policyMappings: issuerDomainPolicy, subjectDomainPolicy.
    mappings: []const [2][]const u8 = &.{},
    require_explicit_policy: ?u64 = null,
    inhibit_policy_mapping: ?u64 = null,
    inhibit_any_policy: ?u64 = null,
};

/// Read the policy extensions of `c` into `info`. What makes them
/// unusable, if anything, to follow "certificate '...' ".
fn readPolicyInfo(t: *PolicyTree, c: *const Certificate, info: *PolicyInfo) PolicyTree.Fail!?[]const u8 {
    const a = t.a;
    if (c.certificate_policies) |v| {
        var list: std.ArrayList([]const u8) = .empty;
        const dup = parsePolicies(t, v, &list, &info.any_policy) catch |err| switch (err) {
            error.InvalidDer => return "has a malformed certificatePolicies extension",
            else => |e| return e,
        };
        if (dup) |p| return try std.fmt.allocPrint(a, "lists certificate policy {s} twice", .{try der.formatOid(a, p)});
        info.policies = list.items;
    }
    if (c.policy_mappings) |v| {
        info.mappings = parseMappings(t, v) catch |err| switch (err) {
            error.InvalidDer => return "has a malformed policyMappings extension",
            else => |e| return e,
        };
        // RFC 5280 4.2.1.5, 6.1.4 (a).
        for (info.mappings) |m| if (try t.same(m[0], oids.any_policy) or try t.same(m[1], oids.any_policy))
            return "maps a policy to or from anyPolicy, which RFC 5280 forbids";
    }
    if (c.policy_constraints) |v| parsePolicyConstraints(v, info) catch return "has a malformed policyConstraints extension";
    if (c.inhibit_any_policy) |v| {
        const n = der.parse(v) catch return "has a malformed inhibitAnyPolicy extension";
        if (n.tag != der.tag.integer) return "has a malformed inhibitAnyPolicy extension";
        info.inhibit_any_policy = skipCerts(n.body) catch return "has a malformed inhibitAnyPolicy extension";
    }
    return null;
}

/// certificatePolicies: the policies other than anyPolicy into `list`,
/// and whether anyPolicy is one. A policy listed twice, if one is.
fn parsePolicies(t: *PolicyTree, v: []const u8, list: *std.ArrayList([]const u8), any: *bool) (Error || PolicyTree.Fail)!?[]const u8 {
    const seq = try der.parse(v);
    if (seq.tag != der.tag.sequence or seq.body.len == 0) return error.InvalidDer;
    var r = seq.reader();
    while (!r.atEnd()) {
        var pr = (try r.expect(der.tag.sequence)).reader();
        const id = try pr.expect(der.tag.oid);
        // policyQualifiers, of no use here.
        _ = try pr.optional(der.tag.sequence);
        if (!pr.atEnd() or id.body.len == 0) return error.InvalidDer;
        if (try t.same(id.body, oids.any_policy)) {
            if (any.*) return id.body;
            any.* = true;
            continue;
        }
        for (list.items) |p| if (try t.same(p, id.body)) return id.body;
        try list.append(t.a, id.body);
    }
    return null;
}

fn parseMappings(t: *PolicyTree, v: []const u8) (Error || PolicyTree.Fail)![]const [2][]const u8 {
    const seq = try der.parse(v);
    if (seq.tag != der.tag.sequence or seq.body.len == 0) return error.InvalidDer;
    var out: std.ArrayList([2][]const u8) = .empty;
    var r = seq.reader();
    while (!r.atEnd()) {
        var mr = (try r.expect(der.tag.sequence)).reader();
        const from = try mr.expect(der.tag.oid);
        const to = try mr.expect(der.tag.oid);
        if (!mr.atEnd() or from.body.len == 0 or to.body.len == 0) return error.InvalidDer;
        try t.charge(1);
        try out.append(t.a, .{ from.body, to.body });
    }
    return out.items;
}

/// policyConstraints: requireExplicitPolicy [0], inhibitPolicyMapping
/// [1], at least one of them (RFC 5280 4.2.1.11).
fn parsePolicyConstraints(v: []const u8, info: *PolicyInfo) Error!void {
    const seq = try der.parse(v);
    if (seq.tag != der.tag.sequence) return error.InvalidDer;
    var r = seq.reader();
    if (try r.optional(der.tag.context(0, false))) |e| info.require_explicit_policy = try skipCerts(e.body);
    if (try r.optional(der.tag.context(1, false))) |e| info.inhibit_policy_mapping = try skipCerts(e.body);
    if (!r.atEnd() or (info.require_explicit_policy == null and info.inhibit_policy_mapping == null)) return error.InvalidDer;
}

/// SkipCerts (INTEGER 0..MAX) contents. Numbers too large for 64 bits are
/// as good as infinite.
fn skipCerts(body: []const u8) Error!u64 {
    if (body.len == 0 or body[0] & 0x80 != 0) return error.InvalidDer;
    var b = body;
    while (b.len > 1 and b[0] == 0) b = b[1..];
    if (b.len > 8) return std.math.maxInt(u64);
    var n: u64 = 0;
    for (b) |x| n = (n << 8) | x;
    return n;
}

/// Where and why the valid_policy_tree became NULL.
const PolicyEnd = struct {
    cert: *const Certificate,
    why: enum { no_policies, no_match, any_inhibited, mapping_inhibited },
};

/// RFC 5280 6.1 policy processing of `certs`, the leaf first and the trust
/// anchor last (whose own extensions are not processed): why the chain
/// fails it, if it does.
fn policyViolation(a: Allocator, certs: []const Certificate) (Error || Allocator.Error)!?[]const u8 {
    if (certs.len < 2) return null;
    var t: PolicyTree = .{ .a = a };
    var at = &certs[certs.len - 2];
    return processPolicies(&t, certs, &at) catch |err| switch (err) {
        error.PolicyTreeTooLarge => try std.fmt.allocPrint(a, "certificate '{s}' makes the chain's policy tree too large to check (over {d} nodes)", .{ try displayName(a, at.subject), max_policy_nodes }),
        error.PolicyWorkExceeded => try std.fmt.allocPrint(a, "certificate '{s}' has too many certificate policies or policy mappings to check", .{try displayName(a, at.subject)}),
        else => |e| return e,
    };
}

/// The steps of RFC 5280 6.1.3 (d)-(f), 6.1.4 (a), (b), (h)-(j) and 6.1.5
/// (a), (b), (g) that concern policies; `at` follows the certificate being
/// processed.
fn processPolicies(t: *PolicyTree, certs: []const Certificate, at: **const Certificate) (Error || PolicyTree.Fail)!?[]const u8 {
    const a = t.a;
    const n = certs.len - 1;
    try t.nodes.append(a, .{ .policy = oids.any_policy, .parent = 0 });
    var explicit_policy: u64 = n + 1;
    var policy_mapping: u64 = n + 1;
    var inhibit_any_policy: u64 = n + 1;
    // The certificate whose requireExplicitPolicy set explicit_policy.
    var requirer = &certs[0];
    var end: ?PolicyEnd = null;
    var leaf_requires = false;
    // Nodes of depth i - 1 are nodes[above..level], of depth i
    // nodes[level..].
    var above: usize = 0;
    var level: usize = 1;
    for (1..n + 1) |i| {
        const c = &certs[n - i];
        at.* = c;
        var info: PolicyInfo = .{};
        if (try readPolicyInfo(t, c, &info)) |problem| return try std.fmt.allocPrint(a, "certificate '{s}' {s}", .{ try displayName(a, c.subject), problem });
        if (!t.empty) {
            if (info.policies) |policies| {
                // (d) (1): each policy under the nodes that expect it, else
                // under anyPolicy.
                const any_above = try t.anyPolicyNode(above, level);
                for (policies) |p| {
                    var matched = false;
                    for (above..level) |k| {
                        if (t.nodes.items[k].deleted or !try t.expects(k, p)) continue;
                        try t.add(k, p, null);
                        matched = true;
                    }
                    if (!matched) if (any_above) |k| try t.add(k, p, null);
                }
                // (d) (2): anyPolicy stands for every expected policy not
                // yet a child, unless inhibited (a self-issued CA is exempt).
                const any_allowed = inhibit_any_policy > 0 or (i < n and c.selfIssued());
                if (info.any_policy and any_allowed) {
                    for (above..level) |k| {
                        const node = t.nodes.items[k];
                        if (node.deleted) continue;
                        const own = [1][]const u8{node.policy};
                        for (node.mapped orelse &own) |v| {
                            const has = for (level..t.nodes.items.len) |m| {
                                const child = t.nodes.items[m];
                                if (child.parent == k and !child.deleted and try t.same(child.policy, v)) break true;
                            } else false;
                            if (!has) try t.add(k, v, null);
                        }
                    }
                }
                // (d) (3)
                try t.prune(level);
                if (t.empty) end = .{ .cert = c, .why = if (info.any_policy and !any_allowed) .any_inhibited else .no_match };
            } else {
                // (e)
                t.empty = true;
                end = .{ .cert = c, .why = .no_policies };
            }
        }
        // (f)
        if (explicit_policy == 0 and t.empty) return try explicitPolicyMessage(a, requirer, end);
        if (i == n) {
            leaf_requires = if (info.require_explicit_policy) |r| r == 0 else false;
            break;
        }

        // 6.1.4 (b): map the policies of depth i, unless inhibited, when
        // their nodes are deleted.
        if (info.mappings.len > 0 and !t.empty) {
            var deleted = false;
            for (info.mappings, 0..) |m, j| {
                const from = m[0];
                const seen = for (info.mappings[0..j]) |earlier| {
                    if (try t.same(earlier[0], from)) break true;
                } else false;
                if (seen) continue;
                if (policy_mapping > 0) {
                    var to: std.ArrayList([]const u8) = .empty;
                    for (info.mappings[j..]) |other| {
                        if (!try t.same(other[0], from)) continue;
                        const dup = for (to.items) |s| {
                            if (try t.same(s, other[1])) break true;
                        } else false;
                        if (!dup) try to.append(a, other[1]);
                    }
                    var found = false;
                    for (level..t.nodes.items.len) |k| {
                        const node = &t.nodes.items[k];
                        if (node.deleted or !try t.same(node.policy, from)) continue;
                        node.mapped = to.items;
                        found = true;
                    }
                    // A policy anyPolicy stood for at depth i: a node for it.
                    if (!found) if (try t.anyPolicyNode(level, t.nodes.items.len)) |k|
                        try t.add(t.nodes.items[k].parent, from, to.items);
                } else {
                    for (level..t.nodes.items.len) |k| {
                        const node = t.nodes.items[k];
                        if (node.deleted or !try t.same(node.policy, from)) continue;
                        t.delete(k);
                        deleted = true;
                    }
                }
            }
            if (deleted) {
                try t.prune(level);
                if (t.empty) end = .{ .cert = c, .why = .mapping_inhibited };
            }
        }
        // (h)
        if (!c.selfIssued()) {
            if (explicit_policy > 0) explicit_policy -= 1;
            if (policy_mapping > 0) policy_mapping -= 1;
            if (inhibit_any_policy > 0) inhibit_any_policy -= 1;
        }
        // (i), (j)
        if (info.require_explicit_policy) |r| if (r < explicit_policy) {
            explicit_policy = r;
            requirer = c;
        };
        if (info.inhibit_policy_mapping) |r| policy_mapping = @min(policy_mapping, r);
        if (info.inhibit_any_policy) |r| inhibit_any_policy = @min(inhibit_any_policy, r);
        above = level;
        level = t.nodes.items.len;
    }
    // 6.1.5 (a), (b). With user-initial-policy-set {anyPolicy}, (g)'s
    // intersection is the whole tree.
    if (explicit_policy > 0) explicit_policy -= 1;
    if (leaf_requires) {
        explicit_policy = 0;
        requirer = &certs[0];
    }
    if (explicit_policy == 0 and t.empty) return try explicitPolicyMessage(a, requirer, end);
    return null;
}

fn explicitPolicyMessage(a: Allocator, requirer: *const Certificate, end: ?PolicyEnd) (Error || Allocator.Error)![]const u8 {
    const head = "certificate '{s}' requires a certificate policy valid for the whole chain (requireExplicitPolicy), but ";
    const req = try displayName(a, requirer.subject);
    const e = end orelse return std.fmt.allocPrint(a, head ++ "there is none", .{req});
    const name = try displayName(a, e.cert.subject);
    return switch (e.why) {
        .no_policies => std.fmt.allocPrint(a, head ++ "'{s}' has no certificate policies", .{ req, name }),
        .no_match => std.fmt.allocPrint(a, head ++ "no policy of '{s}' is valid for the certificates above it", .{ req, name }),
        .any_inhibited => std.fmt.allocPrint(a, head ++ "'{s}' relies on anyPolicy, which is inhibited there (inhibitAnyPolicy)", .{ req, name }),
        .mapping_inhibited => std.fmt.allocPrint(a, head ++ "'{s}' maps its policies, and policy mapping is inhibited there (inhibitPolicyMapping)", .{ req, name }),
    };
}

/// The certificates from `leaf` up through `pool` and `roots`, linked by
/// name and verified signatures (validity and CA constraints are
/// `evaluateTrust`'s business), for revocation checks: the issuer of each
/// is the next. `anchored` tells that the last one is a trusted root or
/// self-issued, so that it has no issuer to ask; otherwise its issuer was
/// not found.
pub const Chain = struct { certs: []const Certificate, anchored: bool };

pub fn buildChain(a: Allocator, leaf: *const Certificate, pool: []const Certificate, roots: ?*const Bundle) Allocator.Error!Chain {
    var certs: std.ArrayList(Certificate) = .empty;
    var cur = leaf.*;
    var issuer_checks: usize = 0;
    while (certs.items.len < 12) {
        try certs.append(a, cur);
        if (roots) |rs| if (rootFor(rs, nameBody(cur.subject))) |root| {
            if (std.mem.eql(u8, root.spki, cur.spki)) return .{ .certs = certs.items, .anchored = true };
        };
        if (cur.selfIssued()) return .{ .certs = certs.items, .anchored = true };
        if (roots) |rs| if (rootFor(rs, nameBody(cur.issuer))) |root| {
            if (cur.signedBy(&root)) {
                try certs.append(a, root);
                return .{ .certs = certs.items, .anchored = true };
            }
        };
        const next = for (pool) |*c| {
            if (std.mem.eql(u8, c.der, cur.der) or !std.mem.eql(u8, cur.issuer, c.subject)) continue;
            if (issuer_checks == 16) break null;
            issuer_checks += 1;
            if (cur.signedBy(c)) break c.*;
        } else null;
        cur = next orelse return .{ .certs = certs.items, .anchored = false };
        // A loop of cross-signed certificates.
        for (certs.items) |c| if (std.mem.eql(u8, c.der, cur.der)) return .{ .certs = certs.items, .anchored = false };
    }
    return .{ .certs = certs.items, .anchored = false };
}

fn untrusted(a: Allocator, chain: []const []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!Trust {
    return .{ .trusted = false, .message = try std.fmt.allocPrint(a, fmt, args), .chain = try a.dupe([]const u8, chain) };
}

/// Add a trusted certificate to `roots` the way std's Bundle indexes them
/// (by the contents of the subject Name), but parsed with this module's
/// bounds-checked reader: std's certificate parser trusts the lengths it
/// reads, and a malformed --trust file made it read out of bounds.
pub fn addRoot(gpa: Allocator, roots: *Bundle, cert_der: []const u8) (Error || Allocator.Error)!void {
    const c = try Certificate.parse(cert_der);
    const start = std.math.cast(u32, roots.bytes.items.len) orelse return error.OutOfMemory;
    if (c.der.len > std.math.maxInt(u32) - start) return error.OutOfMemory;
    const body = nameBody(c.subject);
    const off: u32 = @intCast(@intFromPtr(body.ptr) - @intFromPtr(c.der.ptr));
    try roots.bytes.appendSlice(gpa, c.der);
    const key: std.crypto.Certificate.der.Element.Slice = .{ .start = start + off, .end = start + off + @as(u32, @intCast(body.len)) };
    const gop = try roots.map.getOrPutContext(gpa, key, .{ .cb = roots });
    if (gop.found_existing) roots.bytes.items.len = start else gop.value_ptr.* = start;
}

/// A root certificate of `roots` with subject `body`. Roots come from the
/// system store or user-given files and are parsed with the same care.
fn rootFor(roots: *const Bundle, body: []const u8) ?Certificate {
    const index = roots.find(body) orelse return null;
    const bytes = roots.bytes.items[index..];
    const e = der.parse(bytes) catch return null;
    return Certificate.parse(e.raw) catch null;
}

test "parse certificate and verify its self-signature" {
    // openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -subj "/CN=Test Root/O=pdftools" -days 36500
    const pem =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBpTCCAUugAwIBAgIUbKbqRpSzDnXudmgqHgO7lUqoACUwCgYIKoZIzj0EAwIw
        \\JzESMBAGA1UEAwwJVGVzdCBSb290MREwDwYDVQQKDAhwZGZ0b29sczAgFw0yNjEy
        \\MDcwNzUwMzhaGA8yMTI2MTExMzA3NTAzOFowJzESMBAGA1UEAwwJVGVzdCBSb290
        \\MREwDwYDVQQKDAhwZGZ0b29sczBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABMH5
        \\xQk50RFrTBaFDRpaBbhzdvl4A6ctuGvcGqYSTkWPr+r5UWFt+RaTVxhCLmcRKkoy
        \\nVaP3COakqY2++JilMKjUzBRMB0GA1UdDgQWBBQvSddljg8ZDSoi4u4f+U5+lQWP
        \\ajAfBgNVHSMEGDAWgBQvSddljg8ZDSoi4u4f+U5+lQWPajAPBgNVHRMBAf8EBTAD
        \\AQH/MAoGCCqGSM49BAMCA0gAMEUCIFo3ETcVzYrc/ZPiSUpdElGLZiECycoX9Kp9
        \\1g1t6DBEAiEAjwnHkVW1FUNRqFCM/UwuUk3YF8kicg9IDaww9aBnSs4=
        \\-----END CERTIFICATE-----
    ;
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blocks = try der.pemBlocks(a, pem);
    const c = try Certificate.parse(blocks[0].der);
    try t.expectEqual(@as(i64, 3), c.version);
    try t.expect(c.is_ca.?);
    try t.expect(c.selfIssued());
    try t.expect(c.public_key == .ec and c.public_key.ec.curve == .p256);
    try t.expectEqualStrings("Test Root", (try nameAttribute(a, c.subject, oids.common_name)).?);
    try t.expectEqualStrings("O=pdftools, CN=Test Root", try formatName(a, c.subject));
    try t.expect(c.signedBy(&c));
    try t.expectEqualStrings("2126-11-13 07:50:38 UTC", try der.formatTime(a, c.not_after));

    // A flipped bit in the signed part (the subject's name) breaks the
    // signature. (In its signature algorithm, parse refuses it: the inner
    // and outer ones differ.)
    const copy = try a.dupe(u8, blocks[0].der);
    copy[std.mem.lastIndexOf(u8, copy, "Test Root").?] ^= 1;
    const bad = try Certificate.parse(copy);
    try t.expect(!bad.signedBy(&c));
    copy[40] ^= 1;
    try t.expectError(error.InvalidDer, Certificate.parse(copy));

    // Truncations never read out of bounds.
    for (0..blocks[0].der.len) |n| _ = Certificate.parse(blocks[0].der[0..n]) catch continue;
}

test "issuers must be CA certificates within their path length" {
    // A root; a v1 certificate (no basicConstraints) it issued, and a leaf
    // issued by that; a CA with pathLenConstraint 0 and a sub-CA under it
    // that issued a leaf.
    const root =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBlTCCATugAwIBAgIUE9UuBw6b1YWJ1PzoAkWdBvLq1CwwCgYIKoZIzj0EAwIw
        \\GDEWMBQGA1UEAwwNUG9DIFRlc3QgUm9vdDAeFw0yNjEyMDcwOTMwNDVaFw0zNjEy
        \\MDQwOTMwNDVaMBgxFjAUBgNVBAMMDVBvQyBUZXN0IFJvb3QwWTATBgcqhkjOPQIB
        \\BggqhkjOPQMBBwNCAAQb1kGcGalno5WaBEguIeLa/4lDpyeAMymsAXWbuQGNdMwI
        \\Dy+SUj3B7B8LGOcfB1QZ329pVbtVx52m7H+IEg6Oo2MwYTAdBgNVHQ4EFgQUoQAi
        \\zSuKk1CdgLXUh4X098L7ikIwHwYDVR0jBBgwFoAUoQAizSuKk1CdgLXUh4X098L7
        \\ikIwDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAgQwCgYIKoZIzj0EAwID
        \\SAAwRQIgFzXuyJF1ycSZ8MdQGrKn8rUNbFvc4BBDj33QTC+dk2gCIQCzbimlKO7r
        \\Ahp1B1G2k8BiNI8A9jDnDYtq6afy2DgOJQ==
        \\-----END CERTIFICATE-----
    ;
    const v1 =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBGzCBwgIBBzAKBggqhkjOPQQDAjAYMRYwFAYDVQQDDA1Qb0MgVGVzdCBSb290MB4XDTI2MTIw
        \\NzA5MzEyM1oXDTI3MTIwNzA5MzEyM1owHDEaMBgGA1UEAwwRUG9DIHYxIEVuZCBFbnRpdHkwWTAT
        \\BgcqhkjOPQIBBggqhkjOPQMBBwNCAAQvt90tyzbUPEBPLoCyYlvvDMYBAnSigpcGmDrBoYlCh1AF
        \\IYZgCcmYyCSaWZQi/K3Jo7ESNGgJNOhn2wVAF1sHMAoGCCqGSM49BAMCA0gAMEUCIQD/PLV8RjcV
        \\LIE+eh6HO4DlI0n1xgCWH71vQlIiAzP13AIgQAoBF4BETo5UQ28bysAebCiQMOXQZM3x6s3RTh+Q
        \\C8c=
        \\-----END CERTIFICATE-----
    ;
    const leaf =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBmDCCAT+gAwIBAgIBYzAKBggqhkjOPQQDAjAcMRowGAYDVQQDDBFQb0MgdjEg
        \\RW5kIEVudGl0eTAeFw0yNjEyMDcwOTMxMjNaFw0yNzEyMDcwOTMxMjNaMCMxITAf
        \\BgNVBAMMGFBvQyBMZWFmIElzc3VlZCBCeSB2MSBFRTBZMBMGByqGSM49AgEGCCqG
        \\SM49AwEHA0IABE1jNit4uUGlzIxmaYLgp1qPBpQ9zZeMZvCNqWszyCKhIV/906oj
        \\54/FT6IphRDfup91TnD3EhYTAyj/uPIOhWajazBpMAwGA1UdEwEB/wQCMAAwDgYD
        \\VR0PAQH/BAQDAgbAMB0GA1UdDgQWBBRR8gl3+9dKcnS9fcLcKU4MifqyczAqBgNV
        \\HSMEIzAhoRykGjAYMRYwFAYDVQQDDA1Qb0MgVGVzdCBSb290ggEHMAoGCCqGSM49
        \\BAMCA0cAMEQCIHdtWlJpGWXtHW/EpDoWax6EhqpfaCLaQItKbNTcTW6UAiAB5pye
        \\jWjbCv8qQyP2ot0e5dnGGRynBxOqlB2KCqC/Fw==
        \\-----END CERTIFICATE-----
    ;
    const int0 =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBhzCCAS2gAwIBAgIBHjAKBggqhkjOPQQDAjAYMRYwFAYDVQQDDA1Qb0MgVGVz
        \\dCBSb290MB4XDTI2MTIwNzA5MzE1MFoXDTI3MTIwNzA5MzE1MFowGjEYMBYGA1UE
        \\AwwPUG9DIENBIHBhdGhsZW4wMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAECWax
        \\XuLB77XIwyDSp3gKDrE7+xC8DHy2k2/sFlLnt4XpjZHrfr0gbCzXomHoHV/6hvwl
        \\dIgw7T/5wz5qdRSXa6NmMGQwEgYDVR0TAQH/BAgwBgEB/wIBADAOBgNVHQ8BAf8E
        \\BAMCAgQwHQYDVR0OBBYEFMIMqUdTNr5QMgPT9GF/bnaUnik+MB8GA1UdIwQYMBaA
        \\FKEAIs0ripNQnYC11IeF9PfC+4pCMAoGCCqGSM49BAMCA0gAMEUCIQCBirsMwTj4
        \\dECuTFyIuWrYNnPJaW/6bsaedJ3B3bkUlQIgXvWpfSh+hY3P15oDPViXo5i7CKJM
        \\LUiM2G7DaNve33s=
        \\-----END CERTIFICATE-----
    ;
    const int1 =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBkDCCATagAwIBAgIBHzAKBggqhkjOPQQDAjAaMRgwFgYDVQQDDA9Qb0MgQ0Eg
        \\cGF0aGxlbjAwHhcNMjYxMjA3MDkzMTUwWhcNMjcxMjA3MDkzMTUwWjAkMSIwIAYD
        \\VQQDDBlQb0MgU3ViIENBIHVuZGVyIHBhdGhsZW4wMFkwEwYHKoZIzj0CAQYIKoZI
        \\zj0DAQcDQgAEU6yCCVWlaJ5jm5L4cNHe7hJOS/4T0b2WBLOpTa2lDhe1UdnU19bT
        \\88vKt6rEGIHUmHEqwbjAn8rjutN2vF04uKNjMGEwDwYDVR0TAQH/BAUwAwEB/zAO
        \\BgNVHQ8BAf8EBAMCAgQwHQYDVR0OBBYEFPV7gSaxiwFjR47dyVyOCTjNDk+VMB8G
        \\A1UdIwQYMBaAFMIMqUdTNr5QMgPT9GF/bnaUnik+MAoGCCqGSM49BAMCA0gAMEUC
        \\IQDKqznreXbw6zpegMqr5W/tphexOhZYC1HtXnHtrFvleQIgLa3QS4U6puNZqFl8
        \\LMGBCpQr/3ahsKl6sVDC3j+3YQE=
        \\-----END CERTIFICATE-----
    ;
    const leaf_pl =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBlTCCATygAwIBAgIBIDAKBggqhkjOPQQDAjAkMSIwIAYDVQQDDBlQb0MgU3Vi
        \\IENBIHVuZGVyIHBhdGhsZW4wMB4XDTI2MTIwNzA5MzE1MFoXDTI3MTIwNzA5MzE1
        \\MFowIzEhMB8GA1UEAwwYUG9DIExlYWYgSXNzdWVkIEJ5IHYxIEVFMFkwEwYHKoZI
        \\zj0CAQYIKoZIzj0DAQcDQgAETWM2K3i5QaXMjGZpguCnWo8GlD3Nl4xm8I2pazPI
        \\IqEhX/3TqiPnj8VPoimFEN+6n3VOcPcSFhMDKP+48g6FZqNgMF4wDAYDVR0TAQH/
        \\BAIwADAOBgNVHQ8BAf8EBAMCBsAwHQYDVR0OBBYEFFHyCXf710pydL19wtwpTgyJ
        \\+rJzMB8GA1UdIwQYMBaAFPV7gSaxiwFjR47dyVyOCTjNDk+VMAoGCCqGSM49BAMC
        \\A0cAMEQCIBTgxbnL8aPHTmoKy1BmLy8p/Glk2Af+DirAeC4IgPbIAiA0AptQuvwo
        \\9/1hmfeZln+CdLPBK5dcc1vDDYEYjUgUvg==
        \\-----END CERTIFICATE-----
    ;
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var certs: [6]Certificate = undefined;
    for (&certs, [_][]const u8{ root, v1, leaf, int0, int1, leaf_pl }) |*c, pem| {
        c.* = try Certificate.parse((try der.pemBlocks(a, pem))[0].der);
    }
    try t.expectEqual(@as(i64, 1), certs[1].version);
    try t.expectEqual(@as(?u64, 0), certs[3].path_len);
    const at = 1796688000; // 2026-12-08
    var roots: Bundle = .empty;
    defer roots.deinit(t.allocator);
    try addRoot(t.allocator, &roots, certs[0].der);
    try addRoot(t.allocator, &roots, certs[0].der); // once only
    try t.expectEqual(certs[0].der.len, roots.bytes.items.len);
    try t.expectEqual(@as(?u32, 0), roots.find(nameBody(certs[0].subject)));
    // Truncated or overlong certificates are refused, not read past.
    try t.expectError(error.InvalidDer, addRoot(t.allocator, &roots, certs[1].der[0 .. certs[1].der.len - 1]));

    const by_v1 = try evaluateTrust(a, &certs[2], &.{certs[1]}, &roots, at, .documents);
    try t.expect(!by_v1.trusted);
    try t.expect(std.mem.indexOf(u8, by_v1.message, "not a CA") != null);
    const too_deep = try evaluateTrust(a, &certs[5], &.{ certs[4], certs[3] }, &roots, at, .documents);
    try t.expect(!too_deep.trusted);
    try t.expect(std.mem.indexOf(u8, too_deep.message, "allows 0") != null);
    // The sub-CA itself is within the limit.
    try t.expect((try evaluateTrust(a, &certs[4], &.{certs[3]}, &roots, at, .documents)).trusted);

    // Same-named decoys with other keys: each costs a signature check, so
    // only so many are tried.
    var pool: [17]Certificate = undefined;
    const key_end = @intFromPtr(certs[3].spki.ptr) - @intFromPtr(certs[3].der.ptr) + certs[3].spki.len;
    for (&pool, 0..) |*c, k| {
        const copy = try a.dupe(u8, certs[3].der);
        copy[key_end - 1 - k] ^= 1;
        c.* = try Certificate.parse(copy);
    }
    pool[16] = certs[3];
    try t.expect((try evaluateTrust(a, &certs[4], pool[1..], &roots, at, .documents)).trusted);
    const decoys = try evaluateTrust(a, &certs[4], &pool, &roots, at, .documents);
    try t.expectEqualStrings("too many candidate issuer certificates", decoys.message);

    // Version numbers beyond v3 are rejected, not overflowed.
    const copy = try a.dupe(u8, certs[0].der);
    const vpos = std.mem.indexOf(u8, copy, &.{ 0xA0, 0x03, 0x02, 0x01, 0x02 }).?;
    copy[vpos + 4] = 0x7F;
    try t.expectError(error.InvalidDer, Certificate.parse(copy));
}

/// A certificate for the policy tests: names and policy extensions only.
const PolicyCert = struct {
    name: []const u8,
    issuer: []const u8,
    policies: ?[]const []const u8 = null,
    mappings: []const [2][]const u8 = &.{},
    /// policyConstraints and inhibitAnyPolicy values (DER).
    constraints: ?[]const u8 = null,
    inhibit_any: ?[]const u8 = null,

    fn make(p: PolicyCert, a: Allocator) !Certificate {
        var c: Certificate = .{
            .der = "",
            .tbs = "",
            .version = 3,
            .serial = "",
            .issuer = try testName(a, p.issuer),
            .subject = try testName(a, p.name),
            .not_before = 0,
            .not_after = 0,
            .spki = "",
            .public_key = .{ .unsupported = "" },
            .sig_alg = .{ .tag = der.tag.sequence, .body = "", .raw = "" },
            .signature = "",
            .policy_constraints = p.constraints,
            .inhibit_any_policy = p.inhibit_any,
        };
        if (p.policies) |ids| {
            var parts: std.ArrayList([]const u8) = .empty;
            for (ids) |id| try parts.append(a, try der.encode(a, der.tag.sequence, &.{try der.encodeOid(a, id)}));
            c.certificate_policies = try der.encode(a, der.tag.sequence, parts.items);
        }
        if (p.mappings.len > 0) {
            var parts: std.ArrayList([]const u8) = .empty;
            for (p.mappings) |m| try parts.append(a, try der.encode(a, der.tag.sequence, &.{ try der.encodeOid(a, m[0]), try der.encodeOid(a, m[1]) }));
            c.policy_mappings = try der.encode(a, der.tag.sequence, parts.items);
        }
        return c;
    }

    fn testName(a: Allocator, cn: []const u8) ![]const u8 {
        const atv = try der.encode(a, der.tag.sequence, &.{ try der.encodeOid(a, oids.common_name), try der.encode(a, der.tag.utf8_string, &.{cn}) });
        return der.encode(a, der.tag.sequence, &.{try der.encode(a, der.tag.set, &.{atv})});
    }

    /// policyConstraints: requireExplicitPolicy `r`, inhibitPolicyMapping `m`.
    fn constraintsOf(a: Allocator, r: ?u8, m: ?u8) ![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        if (r) |v| try parts.append(a, try der.encode(a, der.tag.context(0, false), &.{&[_]u8{v}}));
        if (m) |v| try parts.append(a, try der.encode(a, der.tag.context(1, false), &.{&[_]u8{v}}));
        return der.encode(a, der.tag.sequence, parts.items);
    }

    /// The policy verdict on `chain`, the leaf first and the anchor last:
    /// null, or a message that contains `want`.
    fn expect(a: Allocator, chain: []const PolicyCert, want: ?[]const u8) !void {
        const certs = try a.alloc(Certificate, chain.len);
        for (certs, chain) |*c, p| c.* = try p.make(a);
        const got = try policyViolation(a, certs);
        errdefer std.debug.print("expected {?s}, got {?s}\n", .{ want, got });
        if (want) |w| {
            try std.testing.expect(got != null and std.mem.indexOf(u8, got.?, w) != null);
        } else try std.testing.expect(got == null);
    }
};

test "certificate policies (RFC 5280 6.1)" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expect = PolicyCert.expect;
    const p1 = der.oid("1.3.6.1.4.1.55555.2.1");
    const p2 = der.oid("1.3.6.1.4.1.55555.2.2");
    const p3 = der.oid("1.3.6.1.4.1.55555.2.3");
    const any = oids.any_policy;
    const anchor: PolicyCert = .{ .name = "Anchor", .issuer = "Anchor" };
    const req0 = try PolicyCert.constraintsOf(a, 0, null);

    // Without policy extensions, or without a requirement, nothing fails.
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "CA" }, .{ .name = "CA", .issuer = "Anchor" }, anchor }, null);
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "CA", .policies = &.{p2} }, .{ .name = "CA", .issuer = "Anchor", .policies = &.{p1} }, anchor }, null);

    // requireExplicitPolicy k: a policy must be valid for the whole chain
    // once k more certificates followed (self-issued ones not counted).
    for ([_]struct { u8, bool, ?[]const u8 }{
        .{ 2, false, "certificate 'CA 1' requires a certificate policy valid for the whole chain (requireExplicitPolicy), but 'CA 2' has no certificate policies" },
        .{ 3, false, null },
        .{ 2, true, null },
    }) |c| {
        const ca2: []const u8 = if (c[1]) "CA 1" else "CA 2";
        try expect(a, &.{
            .{ .name = "Leaf", .issuer = ca2, .policies = &.{p1} },
            .{ .name = ca2, .issuer = "CA 1" },
            .{ .name = "CA 1", .issuer = "Anchor", .policies = &.{p1}, .constraints = try PolicyCert.constraintsOf(a, c[0], null) },
            anchor,
        }, c[2]);
    }
    // The leaf's own requireExplicitPolicy 0 (6.1.5 (b)).
    const ca_p1: PolicyCert = .{ .name = "CA", .issuer = "Anchor", .policies = &.{p1} };
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "CA", .policies = &.{p2}, .constraints = req0 }, ca_p1, anchor }, "certificate 'Leaf' requires a certificate policy valid for the whole chain (requireExplicitPolicy), but no policy of 'Leaf' is valid for the certificates above it");
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "CA", .policies = &.{p1}, .constraints = req0 }, ca_p1, anchor }, null);
    // A number too large for 64 bits is no requirement.
    const huge = try der.encode(a, der.tag.sequence, &.{try der.encode(a, der.tag.context(0, false), &.{"\x01\x00\x00\x00\x00\x00\x00\x00\x00"})});
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "CA" }, .{ .name = "CA", .issuer = "Anchor", .constraints = huge }, anchor }, null);

    // inhibitAnyPolicy 1: a CA's anyPolicy still counts below it, the
    // leaf's not; a self-issued CA's does.
    const any_ca: PolicyCert = .{ .name = "CA 1", .issuer = "Anchor", .policies = &.{any}, .constraints = req0, .inhibit_any = "\x02\x01\x01" };
    const any_ca2: PolicyCert = .{ .name = "CA 2", .issuer = "CA 1", .policies = &.{any} };
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "CA 2", .policies = &.{any} }, any_ca2, any_ca, anchor }, "'Leaf' relies on anyPolicy, which is inhibited there (inhibitAnyPolicy)");
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "CA 2", .policies = &.{p1} }, any_ca2, any_ca, anchor }, null);
    var any_ca0 = any_ca;
    any_ca0.inhibit_any = "\x02\x01\x00";
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "CA 2", .policies = &.{p1} }, any_ca2, any_ca0, anchor }, "'CA 2' relies on anyPolicy");
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "CA 1", .policies = &.{p1} }, .{ .name = "CA 1", .issuer = "CA 1", .policies = &.{any} }, any_ca0, anchor }, null);

    // inhibitPolicyMapping 1 allows the next CA's mapping, not the one
    // after; 2 allows both.
    for ([_]struct { u8, ?[]const u8 }{
        .{ 1, "'CA 3' maps its policies, and policy mapping is inhibited there (inhibitPolicyMapping)" },
        .{ 2, null },
    }) |c| try expect(a, &.{
        .{ .name = "Leaf", .issuer = "CA 3", .policies = &.{p3} },
        .{ .name = "CA 3", .issuer = "CA 2", .policies = &.{p2}, .mappings = &.{.{ p2, p3 }} },
        .{ .name = "CA 2", .issuer = "CA 1", .policies = &.{p1}, .mappings = &.{.{ p1, p2 }} },
        .{ .name = "CA 1", .issuer = "Anchor", .policies = &.{p1}, .constraints = try PolicyCert.constraintsOf(a, 0, c[0]) },
        anchor,
    }, c[1]);
    // A mapping of a policy that anyPolicy stands for; a mapping of a
    // policy the CA does not have maps nothing.
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "CA", .policies = &.{p2} }, .{ .name = "CA", .issuer = "Anchor", .policies = &.{any}, .mappings = &.{.{ p1, p2 }}, .constraints = req0 }, anchor }, null);
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "CA", .policies = &.{p2} }, .{ .name = "CA", .issuer = "Anchor", .policies = &.{p3}, .mappings = &.{.{ p1, p2 }}, .constraints = req0 }, anchor }, "no policy of 'Leaf' is valid");

    // Malformed extensions, whether or not a policy is required; the
    // anchor's own are not read.
    const leaf: PolicyCert = .{ .name = "Leaf", .issuer = "CA" };
    for ([_]struct { PolicyCert, []const u8 }{
        .{ .{ .name = "CA", .issuer = "Anchor", .constraints = "\x30\x00" }, "certificate 'CA' has a malformed policyConstraints extension" },
        .{ .{ .name = "CA", .issuer = "Anchor", .inhibit_any = "\x02\x01\xFF" }, "certificate 'CA' has a malformed inhibitAnyPolicy extension" },
        .{ .{ .name = "CA", .issuer = "Anchor", .policies = &.{} }, "certificate 'CA' has a malformed certificatePolicies extension" },
        .{ .{ .name = "CA", .issuer = "Anchor", .policies = &.{ any, p1, any } }, "certificate 'CA' lists certificate policy 2.5.29.32.0 twice" },
        .{ .{ .name = "CA", .issuer = "Anchor", .mappings = &.{.{ any, p1 }} }, "certificate 'CA' maps a policy to or from anyPolicy" },
    }) |c| try expect(a, &.{ leaf, c[0], anchor }, c[1]);
    var bad_anchor = anchor;
    bad_anchor.policies = &.{};
    bad_anchor.constraints = req0;
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "Anchor" }, bad_anchor }, null);

    // Each of k policies mapped to all k: k, k^2, k^3 nodes in the levels
    // below two such CAs, over the limit with k = 10.
    for ([_]struct { u8, ?[]const u8 }{
        .{ 9, null },
        .{ 10, "certificate 'Leaf' makes the chain's policy tree too large to check (over 1000 nodes)" },
    }) |c| {
        const ids = try a.alloc([]const u8, c[0]);
        var maps: std.ArrayList([2][]const u8) = .empty;
        for (ids, 1..) |*id, j| id.* = try std.mem.concat(a, u8, &.{ der.oid("1.3.6.1.4.1.55555.3"), &.{@intCast(j)} });
        for (ids) |x| for (ids) |y| try maps.append(a, .{ x, y });
        try expect(a, &.{
            .{ .name = "Leaf", .issuer = "CA 2", .policies = ids },
            .{ .name = "CA 2", .issuer = "CA 1", .policies = ids, .mappings = maps.items },
            .{ .name = "CA 1", .issuer = "Anchor", .policies = ids, .mappings = maps.items },
            anchor,
        }, c[1]);
    }
    // Thousands of policies take too many comparisons.
    const many = try a.alloc([]const u8, 2000);
    for (many, 0..) |*id, j| id.* = try std.mem.concat(a, u8, &.{ der.oid("1.3.6.1.4.1.55555.4"), &.{ 0x80 | @as(u8, @intCast(j >> 7)), @intCast(j & 0x7F) } });
    try expect(a, &.{ .{ .name = "Leaf", .issuer = "Anchor", .policies = many }, anchor }, "certificate 'Leaf' has too many certificate policies or policy mappings to check");
}

test "RSA PKCS#1 v1.5 and PSS checks" {
    const t = std.testing;
    // RSA-PSS vector from std's Certificate tests (SHA-256, salt 32).
    const modulus_hex = "a1757161bd6ddb93e4a96329dfed3cf5bd729156686893b74e36cabfc929781316ab7a2ecab1d5a0e3fe1d2ab4b14f34dbb02d3a7c879fded3b2ba26d41f554a183f906b3b32a7c11be8194d25f7a26fef17020373fea72906ba2db5259a4ab4ba91937f078bcb57f9f82b06ca6dac17a2e0b673c721b1f7d0600b208fef0d43";
    const signature_hex = "32079b2b70f8828e4c70331abc9f08d2ccb805b29b7330c80f4ed17ddaa8c72b544faed138e9e7d41ca55e5770f408cb13d1149da7f1c13034dc5ce0da35dfc8417a2a8bfee1056b81e73954aae23acf6113c8db5b57b4a9242fd943c59c6b693d3d5d2dc40146dd75fc631507d1e43c6ce4f5a44b243804018107ae8bcacc86";
    var n: [modulus_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&n, modulus_hex);
    var sig: [signature_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&sig, signature_hex);
    const key: PublicKey = .{ .rsa = .{ .n = &n, .e = &.{ 1, 0, 1 } } };
    var out: [HashAlg.max_len]u8 = undefined;
    const d = HashAlg.sha256.digest(&.{"Zig RSA-PSS wrapper regression"}, &out);
    const pss: Scheme = .{ .rsa_pss = .{ .hash = .sha256, .mgf_hash = .sha256, .salt_len = 32 } };
    try verifyDigest(key, pss, .sha256, d, &sig);
    try t.expectError(error.BadSignature, verifyDigest(key, .{ .rsa_pkcs1 = .sha256 }, .sha256, d, &sig));
    sig[5] ^= 1;
    try t.expectError(error.BadSignature, verifyDigest(key, pss, .sha256, d, &sig));

    var em: [128]u8 = undefined;
    try pkcs1Encode(&em, .sha256, d);
    try pkcs1Check(&em, .sha256, d);
    try t.expectError(error.BadSignature, pkcs1Check(&em, .sha1, d[0..20]));
}

test "inner and outer signature algorithms, RSA keys and their strength" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = @import("keys.zig").readFixture(a, "ca.pem") orelse return error.SkipZigTest;
    const good = (try der.pemBlocks(a, text))[0].der;
    const ca = try Certificate.parse(good);
    // sha256WithRSAEncryption inside the TBSCertificate (its first
    // occurrence) made sha384WithRSAEncryption: no longer the outer one.
    const copy = try a.dupe(u8, good);
    const sha256_rsa = [_]u8{ 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B };
    const at = std.mem.indexOf(u8, copy, &sha256_rsa).?;
    copy[at + sha256_rsa.len - 1] = 0x0C;
    try t.expectError(error.InvalidDer, Certificate.parse(copy));

    // The public exponent must be odd and at least 3, the modulus at least
    // 1024 bits.
    var n: [128]u8 = @splat(0xC5);
    var buf: [512]u8 = undefined;
    const sig: [128]u8 = @splat(1);
    for ([_][]const u8{ &.{1}, &.{2}, &.{ 0x01, 0x00, 0x00 }, &.{} }) |e| {
        try t.expectError(error.InvalidKey, rsaPublic(&n, e, &sig, &buf));
    }
    try t.expectError(error.InvalidKey, rsaPublic(n[0..64], &.{ 0x01, 0x00, 0x01 }, sig[0..64], &buf));
    n[127] |= 1;
    _ = try rsaPublic(&n, &.{ 0x01, 0x00, 0x01 }, &sig, &buf);

    try t.expectEqual(Strength.Level.ok, (try strength(a, ca.public_key, .sha256)).level);
    const sha1 = try strength(a, ca.public_key, .sha1);
    try t.expectEqual(Strength.Level.weak, sha1.level);
    try t.expectEqualStrings("SHA-1", sha1.reason);
    const k1024: PublicKey = .{ .rsa = .{ .n = &n, .e = &.{3} } };
    try t.expectEqual(Strength.Level.weak, (try strength(a, k1024, .sha256)).level);
    const k512: PublicKey = .{ .rsa = .{ .n = n[0..64], .e = &.{3} } };
    const broken = try strength(a, k512, .sha256);
    try t.expectEqual(Strength.Level.broken, broken.level);
    try t.expectEqualStrings("an RSA key of 512 bits", broken.reason);
}
