//! CMS SignedData (RFC 5652) as PDF signatures use it: parsing and
//! verifying the signer of a PKCS #7 / CAdES signature or an RFC 3161
//! time-stamp token, and building a detached CAdES signature (PAdES
//! baseline B: contentType, messageDigest and signingCertificateV2
//! signed attributes, no signingTime), optionally with a signature
//! time-stamp token as an unsigned attribute (baseline T).

const std = @import("std");
const Allocator = std.mem.Allocator;
const der = @import("der.zig");
const x509 = @import("x509.zig");
const keys = @import("keys.zig");
const Element = der.Element;
const HashAlg = x509.HashAlg;
const Certificate = x509.Certificate;

pub const Error = der.Error || Allocator.Error;

pub const oids = struct {
    pub const data = der.oid("1.2.840.113549.1.7.1");
    pub const signed_data = der.oid("1.2.840.113549.1.7.2");
    pub const content_type = der.oid("1.2.840.113549.1.9.3");
    pub const message_digest = der.oid("1.2.840.113549.1.9.4");
    pub const signing_time = der.oid("1.2.840.113549.1.9.5");
    pub const signing_certificate = der.oid("1.2.840.113549.1.9.16.2.12");
    pub const signing_certificate_v2 = der.oid("1.2.840.113549.1.9.16.2.47");
    pub const timestamp_token = der.oid("1.2.840.113549.1.9.16.2.14");
    pub const tst_info = der.oid("1.2.840.113549.1.9.16.1.4");
};

pub const SignerId = union(enum) {
    /// Issuer Name element and serial number INTEGER contents.
    issuer_serial: struct { issuer: []const u8, serial: []const u8 },
    subject_key_id: []const u8,
};

pub const SignerInfo = struct {
    sid: SignerId,
    digest_alg: Element,
    /// [0] IMPLICIT SignedAttributes, if present.
    signed_attrs: ?Element,
    sig_alg: Element,
    signature: []const u8,
    unsigned_attrs: ?Element,

    /// The first value of a signed (or unsigned) attribute.
    pub fn attribute(si: *const SignerInfo, signed: bool, attr_oid: []const u8) Error!?Element {
        const attrs = (if (signed) si.signed_attrs else si.unsigned_attrs) orelse return null;
        var r = attrs.reader();
        while (!r.atEnd()) {
            var ar = (try r.expect(der.tag.sequence)).reader();
            const t = try ar.expect(der.tag.oid);
            const values = try ar.expect(der.tag.set);
            if (!std.mem.eql(u8, t.body, attr_oid)) continue;
            var vr = values.reader();
            return try vr.next();
        }
        return null;
    }
};

pub const SignedData = struct {
    /// Certificates that parsed; others (attribute certificates, broken
    /// encodings) are skipped.
    certificates: []Certificate,
    content_type: []const u8,
    /// Encapsulated content, absent for detached signatures.
    content: ?[]const u8,
    /// The [1] RevocationInfoChoices (CRLs and other revocation data), if
    /// present.
    crls: ?Element = null,
    signers: []SignerInfo,

    /// The certificate `si` identifies.
    pub fn signerCert(sd: *const SignedData, si: *const SignerInfo) ?*const Certificate {
        for (sd.certificates) |*c| switch (si.sid) {
            .issuer_serial => |is| if (std.mem.eql(u8, c.issuer, is.issuer) and std.mem.eql(u8, c.serial, is.serial)) return c,
            .subject_key_id => |ski| if (c.subject_key_id) |k| if (std.mem.eql(u8, k, ski)) return c,
        };
        return null;
    }
};

/// Parse a ContentInfo holding SignedData. Trailing bytes are ignored.
pub fn parse(a: Allocator, bytes: []const u8) Error!SignedData {
    var ci = (try der.parse(bytes)).reader();
    if (!(try ci.expect(der.tag.oid)).isOid(oids.signed_data)) return error.InvalidDer;
    const sd = try (try ci.expect(der.tag.context(0, true))).child(der.tag.sequence);
    var r = sd.reader();
    _ = try r.expect(der.tag.integer);
    _ = try r.expect(der.tag.set); // digestAlgorithms
    var encap = (try r.expect(der.tag.sequence)).reader();
    const content_type = (try encap.expect(der.tag.oid)).body;
    var content: ?[]const u8 = null;
    if (try encap.optional(der.tag.context(0, true))) |ec| {
        var er = ec.reader();
        content = try (try er.next()).octets(a);
    }
    var certs: std.ArrayList(Certificate) = .empty;
    if (try r.optional(der.tag.context(0, true))) |set| {
        var cr = set.reader();
        while (!cr.atEnd()) {
            const e = try cr.next();
            if (e.tag != der.tag.sequence) continue;
            try certs.append(a, Certificate.parse(e.raw) catch continue);
        }
    }
    const crls = try r.optional(der.tag.context(1, true));
    var signers: std.ArrayList(SignerInfo) = .empty;
    var sr = (try r.expect(der.tag.set)).reader();
    while (!sr.atEnd()) try signers.append(a, try parseSignerInfo(try sr.expect(der.tag.sequence)));
    return .{ .certificates = certs.items, .content_type = content_type, .content = content, .crls = crls, .signers = signers.items };
}

fn parseSignerInfo(e: Element) Error!SignerInfo {
    var r = e.reader();
    _ = try r.expect(der.tag.integer);
    const sid_el = try r.next();
    const sid: SignerId = switch (sid_el.tag) {
        der.tag.sequence => blk: {
            var ir = sid_el.reader();
            const issuer = try ir.expect(der.tag.sequence);
            const serial = try ir.expect(der.tag.integer);
            break :blk .{ .issuer_serial = .{ .issuer = issuer.raw, .serial = serial.body } };
        },
        der.tag.context(0, false) => .{ .subject_key_id = sid_el.body },
        else => return error.InvalidDer,
    };
    const digest_alg = try r.expect(der.tag.sequence);
    const signed_attrs = try r.optional(der.tag.context(0, true));
    const sig_alg = try r.expect(der.tag.sequence);
    const signature = try r.expect(der.tag.octet_string);
    const unsigned_attrs = try r.optional(der.tag.context(1, true));
    return .{
        .sid = sid,
        .digest_alg = digest_alg,
        .signed_attrs = signed_attrs,
        .sig_alg = sig_alg,
        .signature = signature.body,
        .unsigned_attrs = unsigned_attrs,
    };
}

pub const Result = struct {
    cert: ?*const Certificate = null,
    digest_alg: ?HashAlg = null,
    scheme: ?x509.Scheme = null,
    /// messageDigest equals the digest of the content.
    digest_ok: bool = false,
    /// The signature verifies with the signer certificate's key.
    signature_ok: bool = false,
    /// Why the check failed or could not be made.
    problem: ?[]const u8 = null,
    /// signingTime signed attribute (claimed by the signer).
    signing_time: ?i64 = null,
    /// The signed attributes are complete (contentType present) and their
    /// signing-certificate attribute, if any, names the signer's
    /// certificate.
    attributes_ok: bool = true,
    /// A signing-certificate or signing-certificate-v2 attribute was
    /// found (and matches when `attributes_ok`).
    cert_attribute: bool = false,
    /// The digest algorithm is MD5 (or MD2), whose collisions let a
    /// signature be moved to other content.
    broken_digest: bool = false,

    pub fn ok(r: Result) bool {
        return r.digest_ok and r.signature_ok and r.attributes_ok;
    }
};

const md5_oids = [_][]const u8{
    der.oid("1.2.840.113549.2.5"), // md5
    der.oid("1.2.840.113549.2.2"), // md2
    der.oid("1.2.840.113549.1.1.4"), // md5WithRSAEncryption
    der.oid("1.2.840.113549.1.1.2"), // md2WithRSAEncryption
};

/// Whether an AlgorithmIdentifier names MD5 or MD2 (as a digest or in a
/// signature algorithm).
pub fn isMd5(alg: Element) bool {
    const o = alg.child(der.tag.oid) catch return false;
    for (md5_oids) |m| if (std.mem.eql(u8, o.body, m)) return true;
    return false;
}

/// Whether the signing-certificate (ESS, RFC 2634, SHA-1) or
/// signing-certificate-v2 (RFC 5035) attribute value `v` names `cert`:
/// its first ESSCertID's hash of the certificate, and issuer and serial
/// number when given.
fn namesCert(v: Element, v2: bool, cert: *const Certificate) bool {
    if (v.tag != der.tag.sequence) return false;
    var outer = v.reader();
    var ids = (outer.expect(der.tag.sequence) catch return false).reader();
    var id = (ids.expect(der.tag.sequence) catch return false).reader();
    var hash: HashAlg = if (v2) .sha256 else .sha1;
    if (v2) if (id.optional(der.tag.sequence) catch return false) |alg| {
        hash = HashAlg.fromOid((alg.child(der.tag.oid) catch return false).body) orelse return false;
    };
    const cert_hash = id.expect(der.tag.octet_string) catch return false;
    var buf: [HashAlg.max_len]u8 = undefined;
    if (!std.mem.eql(u8, cert_hash.body, hash.digest(&.{cert.der}, &buf))) return false;
    const issuer_serial = (id.optional(der.tag.sequence) catch return false) orelse return true;
    var isr = issuer_serial.reader();
    var names = (isr.expect(der.tag.sequence) catch return false).reader();
    const serial = isr.expect(der.tag.integer) catch return false;
    if (!std.mem.eql(u8, serial.body, cert.serial)) return false;
    while (!names.atEnd()) {
        const g = names.next() catch return false;
        // directoryName [4] EXPLICIT Name
        if (g.tag != der.tag.context(4, true)) continue;
        const name = g.child(der.tag.sequence) catch return false;
        if (std.mem.eql(u8, name.raw, cert.issuer)) return true;
    }
    return false;
}

/// Check signer `si` of `sd` over the content `parts` (concatenated).
pub fn verifySigner(a: Allocator, sd: *const SignedData, si: *const SignerInfo, parts: []const []const u8) Error!Result {
    var res: Result = .{};
    res.cert = sd.signerCert(si) orelse {
        res.problem = "the signer's certificate is not included";
        return res;
    };
    if (isMd5(si.digest_alg) or isMd5(si.sig_alg)) {
        res.broken_digest = true;
        res.problem = "the signature uses MD5, which is broken: it can be moved to other content";
        return res;
    }
    const digest_alg = HashAlg.fromOid((try si.digest_alg.child(der.tag.oid)).body) orelse {
        res.problem = try std.fmt.allocPrint(a, "unsupported digest algorithm {s}", .{try der.formatOid(a, (try si.digest_alg.child(der.tag.oid)).body)});
        return res;
    };
    res.digest_alg = digest_alg;
    const scheme = (try x509.schemeFromAlgId(si.sig_alg)) orelse {
        res.problem = try std.fmt.allocPrint(a, "unsupported signature algorithm {s}", .{try der.formatOid(a, (try si.sig_alg.child(der.tag.oid)).body)});
        return res;
    };
    res.scheme = scheme;
    if (try si.attribute(true, oids.signing_time)) |t| res.signing_time = der.parseTime(t) catch null;

    var cbuf: [HashAlg.max_len]u8 = undefined;
    const content_digest = digest_alg.digest(parts, &cbuf);
    var sbuf: [HashAlg.max_len]u8 = undefined;
    var signed_digest: []const u8 = content_digest;
    var sig_hash = digest_alg;
    if (si.signed_attrs) |attrs| {
        const md = (try si.attribute(true, oids.message_digest)) orelse {
            res.problem = "the messageDigest attribute is missing";
            return res;
        };
        res.digest_ok = md.tag == der.tag.octet_string and std.mem.eql(u8, md.body, content_digest);
        // RFC 5652 5.3: with signed attributes, contentType is required.
        if (try si.attribute(true, oids.content_type)) |ct| {
            if (!ct.isOid(sd.content_type)) {
                res.digest_ok = false;
                res.problem = "the contentType attribute does not match the content";
            }
        } else {
            res.attributes_ok = false;
            res.problem = "the contentType signed attribute is missing";
        }
        // The signing-certificate attributes bind the signature to one
        // certificate, so another with the same key cannot stand in.
        for ([_][]const u8{ oids.signing_certificate_v2, oids.signing_certificate }, [_]bool{ true, false }) |o, v2| {
            const v = (try si.attribute(true, o)) orelse continue;
            res.cert_attribute = true;
            if (!namesCert(v, v2, res.cert.?)) {
                res.attributes_ok = false;
                res.problem = "the signing-certificate attribute names another certificate than the signer's";
            }
        }
        // The signature covers the attributes DER-encoded as a SET.
        const set = try der.encode(a, der.tag.set, &.{attrs.body});
        sig_hash = scheme.hash() orelse digest_alg;
        signed_digest = sig_hash.digest(&.{set}, &sbuf);
    } else {
        res.digest_ok = true;
        if (scheme.hash()) |h| if (h != digest_alg) {
            sig_hash = h;
            signed_digest = h.digest(parts, &sbuf);
        };
    }
    x509.verifyDigest(res.cert.?.public_key, scheme, sig_hash, signed_digest, si.signature) catch |err| {
        if (res.problem == null) res.problem = switch (err) {
            error.BadSignature => "the signature does not verify with the signer's certificate",
            error.UnsupportedAlgorithm => "unsupported signature algorithm or key size",
            error.InvalidKey => "the signer's public key is invalid or does not fit the algorithm",
        };
        return res;
    };
    res.signature_ok = true;
    if (!res.digest_ok and res.problem == null) res.problem = "the document digest does not match the signed messageDigest";
    return res;
}

// Time stamps

pub const TimeStamp = struct {
    time: i64,
    /// Digest algorithm and value the stamp covers.
    imprint_alg: ?HashAlg,
    imprint: []const u8,
    /// The nonce INTEGER's contents, when the request had one.
    nonce: ?[]const u8 = null,
    sd: SignedData,
    result: Result,
};

/// Parse an RFC 3161 TimeStampToken and check its own signature.
pub fn parseTimeStamp(a: Allocator, token: []const u8) Error!TimeStamp {
    const sd = try parse(a, token);
    if (!std.mem.eql(u8, sd.content_type, oids.tst_info) or sd.signers.len == 0) return error.InvalidDer;
    const info = sd.content orelse return error.InvalidDer;
    var r = (try der.parse(info)).reader();
    _ = try r.expect(der.tag.integer); // version
    _ = try r.expect(der.tag.oid); // policy
    var mi = (try r.expect(der.tag.sequence)).reader();
    const alg = try (try mi.expect(der.tag.sequence)).child(der.tag.oid);
    const imprint = (try mi.expect(der.tag.octet_string)).body;
    _ = try r.expect(der.tag.integer); // serial
    const time = try der.parseTime(try r.expect(der.tag.generalized_time));
    _ = try r.optional(der.tag.sequence); // accuracy
    _ = try r.optional(der.tag.boolean); // ordering
    const nonce = try r.optional(der.tag.integer);
    var result = try verifySigner(a, &sd, &sd.signers[0], &.{info});
    // RFC 3161 2.4.1 (and RFC 5816): a token names its TSA's certificate.
    if (result.ok() and !result.cert_attribute) {
        result.attributes_ok = false;
        result.problem = "the time stamp has no signing-certificate attribute naming its authority's certificate";
    }
    return .{
        .time = time,
        .imprint_alg = HashAlg.fromOid(alg.body),
        .imprint = imprint,
        .nonce = if (nonce) |n| n.body else null,
        .sd = sd,
        .result = result,
    };
}

/// Whether a time stamp's imprint is the digest of `parts`.
pub fn timeStampCovers(ts: *const TimeStamp, parts: []const []const u8) bool {
    const alg = ts.imprint_alg orelse return false;
    var buf: [HashAlg.max_len]u8 = undefined;
    return std.mem.eql(u8, alg.digest(parts, &buf), ts.imprint);
}

// Building

pub const SignOptions = struct {
    /// Signer certificate (DER).
    cert: []const u8,
    /// Further certificates to include (DER), e.g. intermediates.
    chain: []const []const u8 = &.{},
    key: *const keys.PrivateKey,
    /// SHA-256 digest of the signed content.
    digest: []const u8,
    /// eContentType, and the content itself when it is encapsulated (as
    /// in a time-stamp token, whose content is the TSTInfo).
    content_type: []const u8 = oids.data,
    content: ?[]const u8 = null,
};

/// The signed attributes (DER SET) and the signature value over them.
pub const SignerSignature = struct { attrs: []const u8, value: []const u8 };

/// Sign: the signed attributes and the signature over them, to `assemble`
/// with or without unsigned attributes.
pub fn sign(a: Allocator, io: std.Io, opts: SignOptions) (Error || keys.Error || error{SigningFailed})!SignerSignature {
    const attrs = try signedAttributes(a, opts.cert, opts.content_type, opts.digest);
    var buf: [HashAlg.max_len]u8 = undefined;
    const to_sign = HashAlg.sha256.digest(&.{attrs}, &buf);
    return .{ .attrs = attrs, .value = try opts.key.sign(a, io, to_sign) };
}

/// A CAdES SignedData (ContentInfo DER) over `opts.digest`, detached
/// unless `opts.content` is given.
pub fn build(a: Allocator, io: std.Io, opts: SignOptions) (Error || keys.Error || error{SigningFailed})![]u8 {
    return assemble(a, opts, try sign(a, io, opts), &.{});
}

/// Upper bound of `build`'s output length.
pub fn maxLen(a: Allocator, opts: SignOptions) (Error || error{SigningFailed})!usize {
    const attrs = try signedAttributes(a, opts.cert, opts.content_type, opts.digest);
    const sig = try a.alloc(u8, opts.key.maxSignatureLen());
    @memset(sig, 0xFF);
    return (try assemble(a, opts, .{ .attrs = attrs, .value = sig }, &.{})).len;
}

/// The signed attributes, encoded as the SET the signature covers.
fn signedAttributes(a: Allocator, cert_der: []const u8, content_type: []const u8, digest: []const u8) Error![]u8 {
    const cert = Certificate.parse(cert_der) catch return error.InvalidDer;
    var cert_hash: [HashAlg.max_len]u8 = undefined;
    const ch = HashAlg.sha256.digest(&.{cert_der}, &cert_hash);
    // ESSCertIDv2 { certHash, issuerSerial { GeneralNames { [4] issuer }, serial } }
    // with the default hash algorithm (SHA-256) left out.
    const issuer_serial = try der.encode(a, der.tag.sequence, &.{
        try der.encode(a, der.tag.sequence, &.{try der.encode(a, der.tag.context(4, true), &.{cert.issuer})}),
        try der.encode(a, der.tag.integer, &.{cert.serial}),
    });
    const ess_cert_id = try der.encode(a, der.tag.sequence, &.{ try der.encode(a, der.tag.octet_string, &.{ch}), issuer_serial });
    const signing_cert = try der.encode(a, der.tag.sequence, &.{try der.encode(a, der.tag.sequence, &.{ess_cert_id})});

    var items = [_][]const u8{
        try attribute(a, oids.content_type, try der.encodeOid(a, content_type)),
        try attribute(a, oids.message_digest, try der.encode(a, der.tag.octet_string, &.{digest})),
        try attribute(a, oids.signing_certificate_v2, signing_cert),
    };
    return der.encodeSetOf(a, der.tag.set, &items);
}

/// An Attribute { type, SET { value } }.
pub fn attribute(a: Allocator, attr_oid: []const u8, value: []const u8) Error![]u8 {
    return der.encode(a, der.tag.sequence, &.{ try der.encodeOid(a, attr_oid), try der.encode(a, der.tag.set, &.{value}) });
}

/// The ContentInfo of a SignedData with one signer whose signed attributes
/// and signature are `signed`, and whose unsigned attributes (Attribute
/// encodings, see `attribute`) are `unsigned`.
pub fn assemble(a: Allocator, opts: SignOptions, signed: SignerSignature, unsigned: []const []const u8) Error![]u8 {
    const cert = Certificate.parse(opts.cert) catch return error.InvalidDer;
    const sha256_alg = try der.encode(a, der.tag.sequence, &.{try der.encodeOid(a, x509.oids.sha256)});
    const sig_alg = switch (opts.key.*) {
        .rsa => try der.encode(a, der.tag.sequence, &.{ try der.encodeOid(a, x509.oids.sha256_with_rsa), "\x05\x00" }),
        .ec => try der.encode(a, der.tag.sequence, &.{try der.encodeOid(a, x509.oids.ecdsa_with_sha256)}),
    };
    // [0] IMPLICIT: the SET's contents under the context tag.
    const attrs_el = try der.parse(signed.attrs);
    var unsigned_el: []const u8 = "";
    if (unsigned.len > 0) unsigned_el = try der.encodeSetOf(a, der.tag.context(1, true), try a.dupe([]const u8, unsigned));
    const signer_info = try der.encode(a, der.tag.sequence, &.{
        "\x02\x01\x01",
        try der.encode(a, der.tag.sequence, &.{ cert.issuer, try der.encode(a, der.tag.integer, &.{cert.serial}) }),
        sha256_alg,
        try der.encode(a, der.tag.context(0, true), &.{attrs_el.body}),
        sig_alg,
        try der.encode(a, der.tag.octet_string, &.{signed.value}),
        unsigned_el,
    });
    var certs: std.ArrayList([]const u8) = .empty;
    try certs.append(a, opts.cert);
    for (opts.chain) |c| try certs.append(a, c);
    const ct_oid = try der.encodeOid(a, opts.content_type);
    const encap = if (opts.content) |content|
        try der.encode(a, der.tag.sequence, &.{ ct_oid, try der.encode(a, der.tag.context(0, true), &.{try der.encode(a, der.tag.octet_string, &.{content})}) })
    else
        try der.encode(a, der.tag.sequence, &.{ct_oid});
    const signed_data = try der.encode(a, der.tag.sequence, &.{
        // Version 3 when the content is not id-data (RFC 5652 5.1).
        if (std.mem.eql(u8, opts.content_type, oids.data)) "\x02\x01\x01" else "\x02\x01\x03",
        try der.encode(a, der.tag.set, &.{sha256_alg}),
        encap,
        try der.encodeSetOf(a, der.tag.context(0, true), certs.items),
        try der.encode(a, der.tag.set, &.{signer_info}),
    });
    return der.encode(a, der.tag.sequence, &.{
        try der.encodeOid(a, oids.signed_data),
        try der.encode(a, der.tag.context(0, true), &.{signed_data}),
    });
}

test "build a CAdES signature and verify it" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{ .{ "signer-rsa.key", "signer-rsa.pem" }, .{ "signer-ec.key", "signer-ec.pem" }, .{ "signer-p384.key", "signer-p384.pem" } }) |pair| {
        const key_text = keys.readFixture(a, pair[0]) orelse return error.SkipZigTest;
        const key = try keys.parse(a, key_text);
        const cert_der = (try der.pemBlocks(a, keys.readFixture(a, pair[1]).?))[0].der;
        const content = "the signed byte ranges";
        var buf: [HashAlg.max_len]u8 = undefined;
        const opts: SignOptions = .{ .cert = cert_der, .key = &key, .digest = HashAlg.sha256.digest(&.{content}, &buf) };
        const sig = try build(a, t.io, opts);
        try t.expect(sig.len <= try maxLen(a, opts));

        // Padded with zeros, as in a PDF /Contents string.
        const padded = try a.alloc(u8, sig.len + 100);
        @memset(padded, 0);
        @memcpy(padded[0..sig.len], sig);
        const sd = try parse(a, padded);
        try t.expectEqual(@as(usize, 1), sd.signers.len);
        try t.expect(sd.content == null);
        const res = try verifySigner(a, &sd, &sd.signers[0], &.{ "the signed ", "byte ranges" });
        try t.expect(res.ok());
        try t.expectEqual(HashAlg.sha256, res.digest_alg.?);
        try t.expect(res.signing_time == null);
        try t.expect((try sd.signers[0].attribute(true, oids.signing_certificate_v2)) != null);

        const bad = try verifySigner(a, &sd, &sd.signers[0], &.{"other bytes"});
        try t.expect(!bad.digest_ok and bad.signature_ok);
    }
}
