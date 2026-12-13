//! Certificate revocation for signature verification: CRLs (RFC 5280)
//! and OCSP responses (RFC 6960), checked against a certificate, its
//! issuer and the signature's time.
//!
//! The data comes from the document (`Material`: the CMS signed attribute
//! adbe-revocationInfoArchival, the SignedData crls field, CAdES
//! revocationValues and the PAdES DSS dictionary) and, only when the
//! caller passes an `Online`, from the certificate's OCSP responder and
//! CRL distribution points over HTTP.
//!
//! Everything parsed here is untrusted; der.zig checks every length, and
//! the public-key operations one document can cause are counted.

const std = @import("std");
const Allocator = std.mem.Allocator;
const der = @import("der.zig");
const x509 = @import("x509.zig");
const net = @import("net.zig");
const Element = der.Element;
const Certificate = x509.Certificate;
const HashAlg = x509.HashAlg;

pub const Error = der.Error || Allocator.Error;

pub const oids = struct {
    pub const ocsp_basic = der.oid("1.3.6.1.5.5.7.48.1.1");
    pub const ocsp_nonce = der.oid("1.3.6.1.5.5.7.48.1.2");
    pub const ocsp_crl_id = der.oid("1.3.6.1.5.5.7.48.1.3");
    pub const ocsp_archive_cutoff = der.oid("1.3.6.1.5.5.7.48.1.6");
    pub const ocsp_extended_revoke = der.oid("1.3.6.1.5.5.7.48.1.9");
    /// id-ri-ocsp-response: an OCSPResponse among RevocationInfoChoices.
    pub const ri_ocsp_response = der.oid("1.3.6.1.5.5.7.16.2");
    pub const adbe_revocation_info = der.oid("1.2.840.113583.1.1.8");
    pub const revocation_values = der.oid("1.2.840.113549.1.9.16.2.24");
    pub const certificate_values = der.oid("1.2.840.113549.1.9.16.2.23");
    pub const crl_number = der.oid("2.5.29.20");
    pub const reason_code = der.oid("2.5.29.21");
    pub const invalidity_date = der.oid("2.5.29.24");
    pub const delta_crl_indicator = der.oid("2.5.29.27");
    pub const issuing_distribution_point = der.oid("2.5.29.28");
    pub const certificate_issuer = der.oid("2.5.29.29");
    pub const authority_key_id = der.oid("2.5.29.35");
    pub const freshest_crl = der.oid("2.5.29.46");
    pub const expired_certs_on_crl = der.oid("2.5.29.60");
};

/// CRLReason.
pub const Reason = enum(u8) {
    unspecified = 0,
    key_compromise = 1,
    ca_compromise = 2,
    affiliation_changed = 3,
    superseded = 4,
    cessation_of_operation = 5,
    certificate_hold = 6,
    remove_from_crl = 8,
    privilege_withdrawn = 9,
    aa_compromise = 10,

    fn fromElement(e: Element) ?Reason {
        if (e.tag != der.tag.enumerated or e.body.len != 1) return null;
        return std.enums.fromInt(Reason, e.body[0]);
    }

    pub fn text(r: Reason) []const u8 {
        return switch (r) {
            .unspecified => "unspecified",
            .key_compromise => "key compromise",
            .ca_compromise => "CA compromise",
            .affiliation_changed => "affiliation changed",
            .superseded => "superseded",
            .cessation_of_operation => "cessation of operation",
            .certificate_hold => "certificate hold",
            .remove_from_crl => "removed from CRL",
            .privilege_withdrawn => "privilege withdrawn",
            .aa_compromise => "AA compromise",
        };
    }
};

fn boolValue(e: Element) bool {
    return e.body.len == 1 and e.body[0] != 0;
}

/// INTEGER contents compared as unsigned magnitudes.
fn sameSerial(x: []const u8, y: []const u8) bool {
    var p = x;
    var q = y;
    while (p.len > 1 and p[0] == 0) p = p[1..];
    while (q.len > 1 and q[0] == 0) q = q[1..];
    return std.mem.eql(u8, p, q);
}

// CRLs

/// IssuingDistributionPoint: what a CRL covers.
pub const Scope = struct {
    /// GeneralNames contents of the distributionPoint fullName.
    names: ?[]const u8 = null,
    only_user: bool = false,
    only_ca: bool = false,
    only_attribute: bool = false,
    some_reasons: bool = false,
    indirect: bool = false,

    fn parse(value: []const u8) Error!Scope {
        var s: Scope = .{};
        const seq = try der.parse(value);
        if (seq.tag != der.tag.sequence) return error.InvalidDer;
        var r = seq.reader();
        if (try r.optional(der.tag.context(0, true))) |dp| {
            if (dp.child(der.tag.context(0, true))) |full| s.names = full.body else |_| {}
        }
        if (try r.optional(der.tag.context(1, false))) |b| s.only_user = boolValue(b);
        if (try r.optional(der.tag.context(2, false))) |b| s.only_ca = boolValue(b);
        if (try r.optional(der.tag.context(3, false))) |_| s.some_reasons = true;
        if (try r.optional(der.tag.context(4, false))) |b| s.indirect = boolValue(b);
        if (try r.optional(der.tag.context(5, false))) |b| s.only_attribute = boolValue(b);
        return s;
    }
};

pub const Crl = struct {
    der: []const u8,
    /// TBSCertList, the signed part.
    tbs: []const u8,
    sig_alg: Element,
    signature: []const u8,
    /// The issuer Name element.
    issuer: []const u8,
    this_update: i64,
    next_update: ?i64 = null,
    /// revokedCertificates contents; `lookup` reads the entries.
    entries: []const u8 = "",
    /// A delta CRL (deltaCRLIndicator), not a complete list.
    delta: bool = false,
    scope: Scope = .{},
    /// ExpiredCertsOnCRL: entries are kept after the certificates expire.
    expired_certs_on_crl: ?i64 = null,
    /// A critical extension this code does not know: RFC 5280 says not
    /// to use such a CRL.
    unknown_critical: bool = false,

    pub fn parse(bytes: []const u8) Error!Crl {
        const top = try der.parse(bytes);
        if (top.tag != der.tag.sequence) return error.InvalidDer;
        var r = top.reader();
        const tbs = try r.expect(der.tag.sequence);
        const sig_alg = try r.expect(der.tag.sequence);
        const sig = try (try r.expect(der.tag.bit_string)).bitString();
        var t = tbs.reader();
        if (try t.optional(der.tag.integer)) |v| if ((try v.smallInt()) != 1) return error.InvalidDer;
        _ = try t.expect(der.tag.sequence); // signature algorithm, repeated
        const issuer = try t.expect(der.tag.sequence);
        var crl: Crl = .{
            .der = top.raw,
            .tbs = tbs.raw,
            .sig_alg = sig_alg,
            .signature = sig,
            .issuer = issuer.raw,
            .this_update = try der.parseTime(try t.next()),
        };
        if (t.peekTag()) |pt| if (pt == der.tag.utc_time or pt == der.tag.generalized_time) {
            crl.next_update = try der.parseTime(try t.next());
        };
        if (try t.optional(der.tag.sequence)) |list| crl.entries = list.body;
        if (try t.optional(der.tag.context(0, true))) |wrapper| {
            var er = (try wrapper.child(der.tag.sequence)).reader();
            while (!er.atEnd()) try crl.extension(try er.expect(der.tag.sequence));
        }
        return crl;
    }

    fn extension(crl: *Crl, ext: Element) Error!void {
        var r = ext.reader();
        const id = try r.expect(der.tag.oid);
        const critical = if (try r.optional(der.tag.boolean)) |b| boolValue(b) else false;
        const value = (try r.expect(der.tag.octet_string)).body;
        if (id.isOid(oids.delta_crl_indicator)) {
            crl.delta = true;
        } else if (id.isOid(oids.issuing_distribution_point)) {
            crl.scope = try Scope.parse(value);
        } else if (id.isOid(oids.expired_certs_on_crl)) {
            crl.expired_certs_on_crl = der.parseTime(try der.parse(value)) catch null;
        } else if (id.isOid(oids.crl_number) or id.isOid(oids.authority_key_id) or id.isOid(oids.freshest_crl)) {
            // informational here
        } else if (critical) {
            crl.unknown_critical = true;
        }
    }

    pub const Entry = struct { revoked_at: i64, reason: ?Reason = null };

    /// The entry for the certificate with INTEGER contents `serial` issued
    /// by Name `cert_issuer`, null when it is not listed.
    /// error.InvalidDer also stands for an unknown critical entry
    /// extension: the CRL cannot be used then.
    pub fn lookup(crl: *const Crl, serial: []const u8, cert_issuer: []const u8) Error!?Entry {
        var r: der.Reader = .init(crl.entries);
        // In an indirect CRL, certificateIssuer applies to its entry and
        // those that follow; the default is the CRL's issuer.
        var entry_issuer = crl.issuer;
        while (!r.atEnd()) {
            var er = (try r.expect(der.tag.sequence)).reader();
            const sn = try er.expect(der.tag.integer);
            var e: Entry = .{ .revoked_at = try der.parseTime(try er.next()) };
            if (try er.optional(der.tag.sequence)) |exts| {
                var xr = exts.reader();
                while (!xr.atEnd()) {
                    var x = (try xr.expect(der.tag.sequence)).reader();
                    const id = try x.expect(der.tag.oid);
                    const critical = if (try x.optional(der.tag.boolean)) |b| boolValue(b) else false;
                    const value = (try x.expect(der.tag.octet_string)).body;
                    if (id.isOid(oids.reason_code)) {
                        e.reason = Reason.fromElement(try der.parse(value));
                    } else if (id.isOid(oids.certificate_issuer)) {
                        if (!crl.scope.indirect) return error.InvalidDer;
                        // GeneralNames { [4] directoryName Name }
                        var gr = (try der.parse(value)).reader();
                        while (!gr.atEnd()) {
                            const g = try gr.next();
                            if (g.tag == der.tag.context(4, true)) {
                                entry_issuer = (try g.child(der.tag.sequence)).raw;
                                break;
                            }
                        }
                    } else if (id.isOid(oids.invalidity_date)) {
                        // the revocation date is what counts here
                    } else if (critical) {
                        return error.InvalidDer;
                    }
                }
            }
            if (sameSerial(sn.body, serial) and std.mem.eql(u8, entry_issuer, cert_issuer)) return e;
        }
        return null;
    }
};

// OCSP

/// CertID: how OCSP names a certificate.
pub const CertId = struct {
    hash: ?HashAlg,
    name_hash: []const u8,
    key_hash: []const u8,
    serial: []const u8,

    fn parse(e: Element) Error!CertId {
        if (e.tag != der.tag.sequence) return error.InvalidDer;
        var r = e.reader();
        const alg = try (try r.expect(der.tag.sequence)).child(der.tag.oid);
        return .{
            .hash = HashAlg.fromOid(alg.body),
            .name_hash = (try r.expect(der.tag.octet_string)).body,
            .key_hash = (try r.expect(der.tag.octet_string)).body,
            .serial = (try r.expect(der.tag.integer)).body,
        };
    }

    /// Whether this names `cert`, issued by `issuer`.
    pub fn matches(id: CertId, cert: *const Certificate, issuer: *const Certificate) bool {
        const h = id.hash orelse return false;
        if (!sameSerial(id.serial, cert.serial)) return false;
        var buf: [HashAlg.max_len]u8 = undefined;
        if (!std.mem.eql(u8, h.digest(&.{cert.issuer}, &buf), id.name_hash)) return false;
        const bits = issuer.publicKeyBits() catch return false;
        return std.mem.eql(u8, h.digest(&.{bits}, &buf), id.key_hash);
    }
};

/// The DER CertID of `cert` (issued by `issuer`) with hash `h`.
pub fn certIdDer(a: Allocator, h: HashAlg, cert: *const Certificate, issuer: *const Certificate) Error![]u8 {
    var b1: [HashAlg.max_len]u8 = undefined;
    var b2: [HashAlg.max_len]u8 = undefined;
    return der.encode(a, der.tag.sequence, &.{
        try der.encode(a, der.tag.sequence, &.{ try der.encodeOid(a, h.oid()), "\x05\x00" }),
        try der.encode(a, der.tag.octet_string, &.{h.digest(&.{cert.issuer}, &b1)}),
        try der.encode(a, der.tag.octet_string, &.{h.digest(&.{try issuer.publicKeyBits()}, &b2)}),
        try der.encode(a, der.tag.integer, &.{cert.serial}),
    });
}

pub const CertStatus = enum { good, revoked, unknown };

pub const SingleResponse = struct {
    id: CertId,
    status: CertStatus,
    revoked_at: ?i64 = null,
    reason: ?Reason = null,
    this_update: i64,
    next_update: ?i64 = null,

    fn parse(e: Element) Error!SingleResponse {
        if (e.tag != der.tag.sequence) return error.InvalidDer;
        var r = e.reader();
        const id = try CertId.parse(try r.next());
        const st = try r.next();
        var s: SingleResponse = .{ .id = id, .status = .unknown, .this_update = 0 };
        switch (st.tag) {
            der.tag.context(0, false) => s.status = .good,
            der.tag.context(1, true) => {
                s.status = .revoked;
                var rr = st.reader();
                s.revoked_at = try der.parseTime(try rr.expect(der.tag.generalized_time));
                if (try rr.optional(der.tag.context(0, true))) |rs| s.reason = Reason.fromElement(try rs.child(der.tag.enumerated));
            },
            der.tag.context(2, false) => s.status = .unknown,
            else => return error.InvalidDer,
        }
        s.this_update = try der.parseTime(try r.expect(der.tag.generalized_time));
        if (try r.optional(der.tag.context(0, true))) |nu| s.next_update = try der.parseTime(try nu.child(der.tag.generalized_time));
        return s;
    }
};

pub const ResponderId = union(enum) {
    /// A Name element.
    name: []const u8,
    /// SHA-1 of the responder's public key bits.
    key_hash: []const u8,
};

/// A BasicOCSPResponse.
pub const BasicResponse = struct {
    der: []const u8,
    tbs: []const u8,
    sig_alg: Element,
    signature: []const u8,
    responder: ResponderId,
    produced_at: i64,
    /// SingleResponse elements (`find` reads them).
    responses: []const u8,
    /// Certificates that came with the response (a delegated
    /// responder's).
    certs: []const Certificate,
    /// The nonce extension's value, if any.
    nonce: ?[]const u8 = null,
    unknown_critical: bool = false,

    pub fn parse(a: Allocator, bytes: []const u8) Error!BasicResponse {
        const top = try der.parse(bytes);
        if (top.tag != der.tag.sequence) return error.InvalidDer;
        var r = top.reader();
        const tbs = try r.expect(der.tag.sequence);
        const sig_alg = try r.expect(der.tag.sequence);
        const sig = try (try r.expect(der.tag.bit_string)).bitString();
        var certs: std.ArrayList(Certificate) = .empty;
        if (try r.optional(der.tag.context(0, true))) |w| {
            var cr = (try w.child(der.tag.sequence)).reader();
            while (!cr.atEnd() and certs.items.len < 8) {
                const e = try cr.next();
                try certs.append(a, Certificate.parse(e.raw) catch continue);
            }
        }
        var t = tbs.reader();
        if (try t.optional(der.tag.context(0, true))) |v| if ((try (try v.child(der.tag.integer)).smallInt()) != 0) return error.InvalidDer;
        const rid = try t.next();
        const responder: ResponderId = switch (rid.tag) {
            der.tag.context(1, true) => .{ .name = (try rid.child(der.tag.sequence)).raw },
            der.tag.context(2, true) => .{ .key_hash = (try rid.child(der.tag.octet_string)).body },
            else => return error.InvalidDer,
        };
        var resp: BasicResponse = .{
            .der = top.raw,
            .tbs = tbs.raw,
            .sig_alg = sig_alg,
            .signature = sig,
            .responder = responder,
            .produced_at = try der.parseTime(try t.expect(der.tag.generalized_time)),
            .responses = (try t.expect(der.tag.sequence)).body,
            .certs = certs.items,
        };
        if (try t.optional(der.tag.context(1, true))) |w| {
            var er = (try w.child(der.tag.sequence)).reader();
            while (!er.atEnd()) {
                var x = (try er.expect(der.tag.sequence)).reader();
                const id = try x.expect(der.tag.oid);
                const critical = if (try x.optional(der.tag.boolean)) |b| boolValue(b) else false;
                const value = (try x.expect(der.tag.octet_string)).body;
                if (id.isOid(oids.ocsp_nonce)) {
                    resp.nonce = value;
                } else if (!id.isOid(oids.ocsp_crl_id) and !id.isOid(oids.ocsp_archive_cutoff) and !id.isOid(oids.ocsp_extended_revoke) and critical) {
                    resp.unknown_critical = true;
                }
            }
        }
        return resp;
    }

    /// The response about `cert` (issued by `issuer`), if any.
    pub fn find(b: *const BasicResponse, cert: *const Certificate, issuer: *const Certificate) Error!?SingleResponse {
        var r: der.Reader = .init(b.responses);
        var n: usize = 0;
        while (!r.atEnd() and n < 64) : (n += 1) {
            const e = try r.next();
            const id = CertId.parse((e.child(der.tag.sequence) catch continue)) catch continue;
            if (id.matches(cert, issuer)) return try SingleResponse.parse(e);
        }
        return null;
    }

    /// Whether the response carries `nonce` (as RFC 8954's OCTET STRING,
    /// or bare as some responders write it).
    pub fn nonceMatches(b: *const BasicResponse, nonce: []const u8) bool {
        const v = b.nonce orelse return false;
        if (std.mem.eql(u8, v, nonce)) return true;
        const inner = der.parse(v) catch return false;
        return inner.tag == der.tag.octet_string and inner.raw.len == v.len and std.mem.eql(u8, inner.body, nonce);
    }
};

pub const ResponseStatus = enum(u8) {
    successful = 0,
    malformed_request = 1,
    internal_error = 2,
    try_later = 3,
    sig_required = 5,
    unauthorized = 6,
    _,

    pub fn text(s: ResponseStatus) []const u8 {
        return switch (s) {
            .successful => "successful",
            .malformed_request => "malformed request",
            .internal_error => "internal error",
            .try_later => "try later",
            .sig_required => "signature required",
            .unauthorized => "unauthorized",
            _ => "unknown status",
        };
    }
};

/// An OCSPResponse: its status and, when successful, the
/// BasicOCSPResponse DER.
pub const Response = struct { status: ResponseStatus, basic: ?[]const u8 };

pub fn parseResponse(bytes: []const u8) Error!Response {
    const top = try der.parse(bytes);
    if (top.tag != der.tag.sequence) return error.InvalidDer;
    var r = top.reader();
    const st = try r.expect(der.tag.enumerated);
    if (st.body.len != 1) return error.InvalidDer;
    const status: ResponseStatus = @fromBackingInt(@intCast(st.body[0]));
    if (status != .successful) return .{ .status = status, .basic = null };
    var rb = (try (try r.expect(der.tag.context(0, true))).child(der.tag.sequence)).reader();
    if (!(try rb.expect(der.tag.oid)).isOid(oids.ocsp_basic)) return error.InvalidDer;
    return .{ .status = status, .basic = (try rb.expect(der.tag.octet_string)).body };
}

/// An OCSPRequest for `cert` (issued by `issuer`), SHA-1 CertID as every
/// responder supports, with `nonce` (RFC 8954) when given.
pub fn ocspRequest(a: Allocator, cert: *const Certificate, issuer: *const Certificate, nonce: ?[]const u8) Error![]u8 {
    const request = try der.encode(a, der.tag.sequence, &.{try certIdDer(a, .sha1, cert, issuer)});
    const list = try der.encode(a, der.tag.sequence, &.{request});
    var exts: []const u8 = "";
    if (nonce) |n| {
        const ext = try der.encode(a, der.tag.sequence, &.{
            try der.encodeOid(a, oids.ocsp_nonce),
            try der.encode(a, der.tag.octet_string, &.{try der.encode(a, der.tag.octet_string, &.{n})}),
        });
        exts = try der.encode(a, der.tag.context(2, true), &.{try der.encode(a, der.tag.sequence, &.{ext})});
    }
    return der.encode(a, der.tag.sequence, &.{try der.encode(a, der.tag.sequence, &.{ list, exts })});
}

// What the document carries

pub const Method = enum {
    ocsp,
    crl,

    pub fn text(m: Method) []const u8 {
        return switch (m) {
            .ocsp => "OCSP",
            .crl => "CRL",
        };
    }
};

pub const Origin = enum {
    document,
    online,

    pub fn text(o: Origin) []const u8 {
        return switch (o) {
            .document => "from the document",
            .online => "online",
        };
    }
};

/// Revocation data gathered from a document.
pub const Material = struct {
    /// CertificateList encodings.
    crls: std.ArrayList([]const u8) = .empty,
    /// BasicOCSPResponse encodings.
    ocsp: std.ArrayList([]const u8) = .empty,
    /// Certificates that help: delegated responders, CRL issuers, chain.
    certs: std.ArrayList(Certificate) = .empty,

    /// More data than this is ignored: genuine documents carry a few
    /// CRLs and responses per signature.
    pub const max_items = 256;

    fn addUnique(list: *std.ArrayList([]const u8), a: Allocator, bytes: []const u8) Allocator.Error!void {
        if (list.items.len >= max_items) return;
        for (list.items) |x| if (std.mem.eql(u8, x, bytes)) return;
        try list.append(a, bytes);
    }

    pub fn addCrl(m: *Material, a: Allocator, bytes: []const u8) Allocator.Error!void {
        const e = der.parse(bytes) catch return;
        if (e.tag == der.tag.sequence) try addUnique(&m.crls, a, e.raw);
    }

    pub fn addBasicOcsp(m: *Material, a: Allocator, bytes: []const u8) Allocator.Error!void {
        const e = der.parse(bytes) catch return;
        if (e.tag == der.tag.sequence) try addUnique(&m.ocsp, a, e.raw);
    }

    /// A complete OCSPResponse; unsuccessful ones carry nothing.
    pub fn addOcspResponse(m: *Material, a: Allocator, bytes: []const u8) Allocator.Error!void {
        const r = parseResponse(bytes) catch return;
        if (r.basic) |b| try m.addBasicOcsp(a, b);
    }

    pub fn addCert(m: *Material, a: Allocator, bytes: []const u8) Allocator.Error!void {
        if (m.certs.items.len >= max_items) return;
        const c = Certificate.parse(bytes) catch return;
        for (m.certs.items) |x| if (std.mem.eql(u8, x.der, c.der)) return;
        try m.certs.append(a, c);
    }

    /// Everything of `other` too.
    pub fn merge(m: *Material, a: Allocator, other: *const Material) Allocator.Error!void {
        for (other.crls.items) |x| try addUnique(&m.crls, a, x);
        for (other.ocsp.items) |x| try addUnique(&m.ocsp, a, x);
        for (other.certs.items) |c| try m.addCert(a, c.der);
    }

    /// adbe-revocationInfoArchival: SEQUENCE { crl [0] SEQUENCE OF
    /// CertificateList, ocsp [1] SEQUENCE OF OCSPResponse, otherRevInfo [2] }.
    pub fn addArchival(m: *Material, a: Allocator, value: Element) Allocator.Error!void {
        if (value.tag != der.tag.sequence) return;
        var r = value.reader();
        while (!r.atEnd()) {
            const part = r.next() catch return;
            const list = part.child(der.tag.sequence) catch continue;
            var lr = list.reader();
            while (!lr.atEnd()) {
                const item = lr.next() catch break;
                switch (part.tag) {
                    der.tag.context(0, true) => try m.addCrl(a, item.raw),
                    der.tag.context(1, true) => try m.addOcspResponse(a, item.raw),
                    else => {},
                }
            }
        }
    }

    /// CAdES RevocationValues: SEQUENCE { crlVals [0] SEQUENCE OF
    /// CertificateList, ocspVals [1] SEQUENCE OF BasicOCSPResponse, ... }.
    pub fn addRevocationValues(m: *Material, a: Allocator, value: Element) Allocator.Error!void {
        if (value.tag != der.tag.sequence) return;
        var r = value.reader();
        while (!r.atEnd()) {
            const part = r.next() catch return;
            const list = part.child(der.tag.sequence) catch continue;
            var lr = list.reader();
            while (!lr.atEnd()) {
                const item = lr.next() catch break;
                switch (part.tag) {
                    der.tag.context(0, true) => try m.addCrl(a, item.raw),
                    der.tag.context(1, true) => try m.addBasicOcsp(a, item.raw),
                    else => {},
                }
            }
        }
    }

    /// CAdES CertificateValues: SEQUENCE OF Certificate.
    pub fn addCertificateValues(m: *Material, a: Allocator, value: Element) Allocator.Error!void {
        if (value.tag != der.tag.sequence) return;
        var r = value.reader();
        while (!r.atEnd()) try m.addCert(a, (r.next() catch return).raw);
    }

    /// The SignedData crls field: RevocationInfoChoices, CRLs and [1]
    /// OtherRevocationInfoFormat (OCSP responses among them).
    pub fn addSignedDataCrls(m: *Material, a: Allocator, crls: Element) Allocator.Error!void {
        var r = crls.reader();
        while (!r.atEnd()) {
            const e = r.next() catch return;
            if (e.tag == der.tag.sequence) {
                try m.addCrl(a, e.raw);
            } else if (e.tag == der.tag.context(1, true)) {
                var or_ = e.reader();
                const fmt = or_.expect(der.tag.oid) catch continue;
                const info = or_.next() catch continue;
                if (fmt.isOid(oids.ri_ocsp_response)) try m.addOcspResponse(a, info.raw);
            }
        }
    }
};

// Checking

pub const State = enum {
    good,
    revoked,
    /// Data was found but gave no answer (stale, unverifiable, unknown to
    /// the responder, out of scope).
    unknown,
    /// No data at all.
    not_checked,
};

/// The revocation status of one certificate.
pub const Verdict = struct {
    /// The certificate's subject, as text.
    subject: []const u8,
    /// Its common name, organization or subject.
    name: []const u8,
    state: State = .not_checked,
    method: ?Method = null,
    origin: ?Origin = null,
    /// thisUpdate of the CRL or OCSP response that decided.
    issued: ?i64 = null,
    revoked_at: ?i64 = null,
    reason: ?Reason = null,
    /// Why there is no answer, or what qualifies it.
    note: ?[]const u8 = null,
};

/// Network access for `Checker`: OCSP and CRLs from the URLs in the
/// certificates, and issuer certificates from authorityInfoAccess.
pub const Online = struct {
    fetcher: net.Fetcher,
    io: std.Io,
    /// Requests left for this run: a document naming many URLs must not
    /// turn into many requests.
    requests_left: usize = 32,
    max_crl_size: usize = 16 << 20,
    max_ocsp_size: usize = 1 << 20,
    max_cert_size: usize = 1 << 20,
    /// CRLs and certificates fetched by URL (null: the fetch failed).
    cache: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    /// Why the last fetch failed.
    last_problem: []const u8 = "",
    /// Where to keep the responses and CRLs that decide a status, to
    /// embed them (`collect`).
    keep: ?*Collected = null,
    /// Contact hosts that are not public, and ports other than the
    /// scheme's (`--online-private`); the URLs come from documents and
    /// certificates.
    allow_private: bool = false,
    /// Time for all of this run's requests, from the first.
    budget: std.Io.Duration = .fromSeconds(30),
    deadline: ?std.Io.Timestamp = null,

    /// GET `url` (cached). Null when it failed; `last_problem` says why.
    fn get(o: *Online, a: Allocator, url: []const u8, max: usize, accept: []const u8) Allocator.Error!?[]const u8 {
        if (o.cache.get(url)) |hit| {
            if (hit == null) o.last_problem = try failedFor(a, url);
            return hit;
        }
        const body = try o.request(a, .{ .url = url, .max_size = max, .accept = accept });
        try o.cache.put(a, try a.dupe(u8, url), body);
        return body;
    }

    /// Why a request failed is not told: from refused addresses, closed
    /// ports, timeouts and status codes, a document could map a network
    /// it is checked in.
    fn request(o: *Online, a: Allocator, req_in: net.Request) Allocator.Error!?[]const u8 {
        if (o.requests_left == 0) {
            o.last_problem = "too many requests for one document";
            return null;
        }
        const now = std.Io.Timestamp.now(o.io, .awake);
        const deadline = o.deadline orelse now.addDuration(o.budget);
        o.deadline = deadline;
        const left = now.durationTo(deadline);
        if (left.toNanoseconds() <= 0) {
            o.last_problem = "the time for online checks ran out";
            return null;
        }
        o.requests_left -= 1;
        var req = req_in;
        req.allow_private = o.allow_private;
        // Each redirect is a request too.
        req.max_redirects = @intCast(@min(3, o.requests_left));
        req.timeout = left;
        const failed = try failedFor(a, req.url);
        const resp = o.fetcher.fetch(a, req) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            o.last_problem = failed;
            return null;
        };
        o.requests_left -|= resp.redirects;
        if (resp.status != 200) {
            o.last_problem = failed;
            return null;
        }
        return resp.body;
    }

    /// The certificates at `cert`'s caIssuers URLs (DER, PEM or a
    /// certs-only PKCS #7).
    pub fn fetchIssuers(o: *Online, a: Allocator, cert: *const Certificate) Allocator.Error![]const Certificate {
        var out: std.ArrayList(Certificate) = .empty;
        for (try cert.urls(a, .ca_issuers)) |url| {
            if (!net.allowedUrl(url, false)) continue;
            const body = (try o.get(a, url, o.max_cert_size, "application/pkix-cert, application/pkcs7-mime")) orelse continue;
            try appendCertificates(a, &out, body);
            if (out.items.len > 0) break;
        }
        return out.items;
    }
};

/// The one message for any failure of an online request.
fn failedFor(a: Allocator, url: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "the online check failed for {s}", .{net.hostOf(url)});
}

/// Validation data to embed in a document (PAdES baseline LT): a chain's
/// certificates and the OCSP responses and CRLs that decided their status.
pub const Collected = struct {
    certs: std.ArrayList([]const u8) = .empty,
    /// OCSPResponse encodings.
    ocsps: std.ArrayList([]const u8) = .empty,
    crls: std.ArrayList([]const u8) = .empty,
    /// One for each certificate checked.
    verdicts: std.ArrayList(Verdict) = .empty,

    fn add(c: *Collected, a: Allocator, list: *std.ArrayList([]const u8), bytes: []const u8) Allocator.Error!void {
        _ = c;
        for (list.items) |x| if (std.mem.eql(u8, x, bytes)) return;
        try list.append(a, bytes);
    }

    pub fn empty(c: *const Collected) bool {
        return c.ocsps.items.len == 0 and c.crls.items.len == 0;
    }
};

/// Fetch the revocation data of `leaf`'s chain at time `at`: the chain is
/// built from `pool`, completed from caIssuers URLs, and each certificate
/// but a self-issued root is checked online (OCSP, else the CRL).
pub fn collect(a: Allocator, online: *Online, leaf: *const Certificate, pool: []const Certificate, at: i64, out: *Collected) Allocator.Error!void {
    var all: std.ArrayList(Certificate) = .empty;
    try all.appendSlice(a, pool);
    var chain = try x509.buildChain(a, leaf, all.items, null);
    var rounds: usize = 0;
    while (!chain.anchored and rounds < 3) : (rounds += 1) {
        const got = try online.fetchIssuers(a, &chain.certs[chain.certs.len - 1]);
        if (got.len == 0) break;
        try all.appendSlice(a, got);
        const longer = try x509.buildChain(a, leaf, all.items, null);
        if (longer.certs.len <= chain.certs.len) break;
        chain = longer;
    }
    const material: Material = .{};
    var ops: usize = 64;
    var checker: Checker = .{ .a = a, .material = &material, .online = online, .ops_left = &ops };
    online.keep = out;
    defer online.keep = null;
    const n = if (chain.anchored) chain.certs.len - 1 else chain.certs.len;
    for (chain.certs, 0..) |*cert, i| {
        try out.add(a, &out.certs, cert.der);
        if (i >= n) continue;
        const issuer: ?*const Certificate = if (i + 1 < chain.certs.len) &chain.certs[i + 1] else null;
        try out.verdicts.append(a, try checker.check(cert, issuer, at));
    }
}

/// Certificates in `bytes`: one DER certificate, PEM blocks, or a
/// certs-only CMS SignedData.
fn appendCertificates(a: Allocator, out: *std.ArrayList(Certificate), bytes: []const u8) Allocator.Error!void {
    const blocks = der.pemBlocks(a, bytes) catch return;
    for (blocks) |b| {
        if (Certificate.parse(b.der)) |c| {
            try out.append(a, c);
            continue;
        } else |_| {}
        // ContentInfo { signedData, [0] SignedData { ..., [0] certificates } }
        var ci = (der.parse(b.der) catch continue).reader();
        _ = ci.expect(der.tag.oid) catch continue;
        const sd = (ci.expect(der.tag.context(0, true)) catch continue).child(der.tag.sequence) catch continue;
        var r = sd.reader();
        _ = r.expect(der.tag.integer) catch continue;
        _ = r.expect(der.tag.set) catch continue;
        _ = r.expect(der.tag.sequence) catch continue;
        const set = (r.optional(der.tag.context(0, true)) catch continue) orelse continue;
        var cr = set.reader();
        while (!cr.atEnd() and out.items.len < 8) {
            const e = cr.next() catch break;
            try out.append(a, Certificate.parse(e.raw) catch continue);
        }
    }
}

/// A certificate's common name, organization or subject, for messages.
fn nameOf(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return x509.displayName(a, name) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => "?",
    };
}

/// Slack for clocks and for data fetched just before signing.
const skew: i64 = 5 * 60;
/// How long data without a nextUpdate counts as current.
const no_next_update_window: i64 = 24 * 3600;

/// Signature checks made, shared by a document's signatures: the same
/// CRL or OCSP response often serves several. Keyed by the signed data
/// and the signer's certificate.
pub const Verified = std.AutoHashMapUnmanaged(VerifiedKey, bool);
const VerifiedKey = struct { data: usize, len: usize, cert: usize };

pub const Checker = struct {
    a: Allocator,
    material: *const Material,
    online: ?*Online = null,
    /// Public-key operations left for the whole document.
    ops_left: *usize,
    verified: ?*Verified = null,
    /// Ask the CAs (online) even when the document's data says "good": the
    /// time checked is not trusted, so a revocation after it, and why,
    /// matters.
    fresh: bool = false,

    const Found = struct {
        state: State,
        method: Method,
        origin: Origin,
        issued: i64,
        revoked_at: ?i64 = null,
        reason: ?Reason = null,
        note: ?[]const u8 = null,
    };

    /// The status of `cert`, issued by `issuer` (null when its
    /// certificate is not available), at Unix time `at`.
    pub fn check(c: *Checker, cert: *const Certificate, issuer: ?*const Certificate, at: i64) Allocator.Error!Verdict {
        const a = c.a;
        var v: Verdict = .{
            .subject = x509.formatName(a, cert.subject) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => "?",
            },
            .name = try nameOf(a, cert.subject),
        };
        const iss = issuer orelse {
            v.state = .unknown;
            v.note = "its issuer's certificate is not available";
            return v;
        };
        var notes: std.ArrayList([]const u8) = .empty;
        var best: ?Found = null;
        for (c.material.ocsp.items) |bytes| {
            if (try c.fromOcsp(bytes, cert, iss, at, .document, null, &notes)) |f| best = better(best, f);
        }
        for (c.material.crls.items) |bytes| {
            if (try c.fromCrl(bytes, cert, iss, at, .document, &notes)) |f| best = better(best, f);
        }
        const settled = decided(best) and !(c.fresh and best.?.state == .good);
        if (!settled) if (c.online) |o| {
            const ocsp = try c.onlineOcsp(o, cert, iss, at, &notes);
            if (ocsp) |f| best = better(best, f);
            if (!decided(ocsp)) if (try c.onlineCrl(o, cert, iss, at, &notes)) |f| {
                best = better(best, f);
            };
        };
        if (best) |f| {
            v.state = f.state;
            v.method = f.method;
            v.origin = f.origin;
            v.issued = f.issued;
            v.revoked_at = f.revoked_at;
            v.reason = f.reason;
            v.note = f.note;
            if (f.state == .unknown and notes.items.len > 0) v.note = try joinNotes(a, notes.items);
            return v;
        }
        if (notes.items.len > 0) {
            v.state = .unknown;
            v.note = try joinNotes(a, notes.items);
        } else {
            v.state = .not_checked;
            v.note = if (c.online != null) "no revocation data in the document, and no OCSP or HTTP CRL address in the certificate" else "no revocation data; use --online";
        }
        return v;
    }

    fn joinNotes(a: Allocator, notes: []const []const u8) Allocator.Error![]const u8 {
        // The first few, without repeats.
        var uniq: std.ArrayList([]const u8) = .empty;
        for (notes) |n| {
            for (uniq.items) |u| {
                if (std.mem.eql(u8, u, n)) break;
            } else if (uniq.items.len < 3) try uniq.append(a, n);
        }
        return std.mem.join(a, "; ", uniq.items);
    }

    fn decided(f: ?Found) bool {
        const x = f orelse return false;
        return x.state == .good or x.state == .revoked;
    }

    /// Revoked beats good beats unknown; among equals, the first.
    fn better(cur: ?Found, new: Found) Found {
        const old = cur orelse return new;
        const rank = struct {
            fn r(s: State) u8 {
                return switch (s) {
                    .revoked => 3,
                    .good => 2,
                    .unknown => 1,
                    .not_checked => 0,
                };
            }
        }.r;
        return if (rank(new.state) > rank(old.state)) new else old;
    }

    /// Whether `sig` over `data` verifies with `signer`'s key; null when
    /// the budget of public-key operations is spent.
    fn verify(c: *Checker, data: []const u8, alg: Element, sig: []const u8, signer: *const Certificate) Allocator.Error!?bool {
        const key: VerifiedKey = .{ .data = @intFromPtr(data.ptr), .len = data.len, .cert = @intFromPtr(signer.der.ptr) };
        if (c.verified) |v| if (v.get(key)) |ok| return ok;
        if (c.ops_left.* == 0) return null;
        c.ops_left.* -= 1;
        const ok = x509.verifySigned(data, alg, sig, signer.public_key);
        if (c.verified) |v| try v.put(c.a, key, ok);
        return ok;
    }

    /// Whether `cert` was issued by `issuer`, as `verify`.
    fn issuedBy(c: *Checker, cert: *const Certificate, issuer: *const Certificate) Allocator.Error!?bool {
        if (!std.mem.eql(u8, cert.issuer, issuer.subject)) return false;
        return c.verify(cert.tbs, cert.sig_alg, cert.signature, issuer);
    }

    const over_budget = "not checked: too many signatures to verify";

    /// Whether data issued at `this_update` (valid to `next_update`)
    /// says something about time `at`; null when it does, else why not.
    fn staleness(c: *Checker, what: []const u8, this_update: i64, next_update: ?i64, at: i64, cert: *const Certificate) Allocator.Error!?[]const u8 {
        const a = c.a;
        if (this_update + skew >= at) {
            // Issued after the time: the certificate was not revoked
            // before then, unless the issuer stopped listing it after it
            // expired.
            if (this_update > cert.not_after) return try std.fmt.allocPrint(a, "the {s} was issued after the certificate expired ({s}), when it may no longer be listed", .{ what, try der.formatTime(a, cert.not_after) });
            return null;
        }
        if (next_update) |nu| {
            if (at <= nu + skew) return null;
            return try std.fmt.allocPrint(a, "the {s} was valid from {s} to {s}, before the time checked", .{ what, try der.formatTime(a, this_update), try der.formatTime(a, nu) });
        }
        if (at - this_update <= no_next_update_window) return null;
        return try std.fmt.allocPrint(a, "the {s} was issued on {s}, long before the time checked, and gives no next update", .{ what, try der.formatTime(a, this_update) });
    }

    fn fromOcsp(c: *Checker, bytes: []const u8, cert: *const Certificate, issuer: *const Certificate, at: i64, origin: Origin, nonce: ?[]const u8, notes: *std.ArrayList([]const u8)) Allocator.Error!?Found {
        const a = c.a;
        const resp = BasicResponse.parse(a, bytes) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (origin == .online) try notes.append(a, "the OCSP response is malformed");
            return null;
        };
        const single = (resp.find(cert, issuer) catch null) orelse {
            if (origin == .online) try notes.append(a, "the OCSP response is about other certificates");
            return null;
        };
        const where = origin.text();
        if (try c.ocspSignerProblem(&resp, issuer)) |p| {
            try notes.append(a, try std.fmt.allocPrint(a, "OCSP response {s}: {s}", .{ where, p }));
            return null;
        }
        if (resp.unknown_critical) {
            try notes.append(a, try std.fmt.allocPrint(a, "OCSP response {s}: an unsupported critical extension", .{where}));
            return null;
        }
        if (nonce) |n| if (resp.nonce != null and !resp.nonceMatches(n)) {
            try notes.append(a, "the OCSP response's nonce does not match the request (a replayed response?)");
            return null;
        };
        var f: Found = .{ .state = .unknown, .method = .ocsp, .origin = origin, .issued = single.this_update };
        switch (single.status) {
            .revoked => {
                f.state = .revoked;
                f.revoked_at = single.revoked_at;
                f.reason = single.reason;
            },
            .unknown => {
                try notes.append(a, try std.fmt.allocPrint(a, "the OCSP responder ({s}) does not know the certificate", .{where}));
                return null;
            },
            .good => {
                if (try c.staleness("OCSP response", single.this_update, single.next_update, at, cert)) |p| {
                    try notes.append(a, try std.fmt.allocPrint(a, "{s} ({s})", .{ p, where }));
                    return null;
                }
                f.state = .good;
            },
        }
        if (origin == .online and nonce != null and resp.nonce == null) f.note = "the responder did not echo the nonce";
        return f;
    }

    /// Null when `resp` is signed by `issuer` or by a responder `issuer`
    /// authorized (id-kp-OCSPSigning), else why not.
    fn ocspSignerProblem(c: *Checker, resp: *const BasicResponse, issuer: *const Certificate) Allocator.Error!?[]const u8 {
        const a = c.a;
        var key_buf: [HashAlg.max_len]u8 = undefined;
        const issuer_is_responder = switch (resp.responder) {
            .name => |n| std.mem.eql(u8, n, issuer.subject),
            .key_hash => |h| std.mem.eql(u8, h, HashAlg.sha1.digest(&.{issuer.publicKeyBits() catch ""}, &key_buf)),
        };
        if (issuer_is_responder) {
            if ((try c.verify(resp.tbs, resp.sig_alg, resp.signature, issuer)) orelse return over_budget) return null;
            return "its signature does not verify with the issuer's key";
        }
        // A delegated responder: its certificate must come with the
        // response (or the document) and be issued by `issuer` for OCSP
        // signing.
        var tried: usize = 0;
        for ([_][]const Certificate{ resp.certs, c.material.certs.items }) |pool| for (pool) |*rc| {
            const named = switch (resp.responder) {
                .name => |n| std.mem.eql(u8, n, rc.subject),
                .key_hash => |h| std.mem.eql(u8, h, HashAlg.sha1.digest(&.{rc.publicKeyBits() catch ""}, &key_buf)),
            };
            if (!named or tried == 4) continue;
            tried += 1;
            if (!((try c.verify(resp.tbs, resp.sig_alg, resp.signature, rc)) orelse return over_budget)) continue;
            const who = try nameOf(a, rc.subject);
            if (!rc.hasKeyPurpose(x509.oids.kp_ocsp_signing))
                return try std.fmt.allocPrint(a, "signed by '{s}', which is not an OCSP responder (no id-kp-OCSPSigning)", .{who});
            if (!((try c.issuedBy(rc, issuer)) orelse return over_budget))
                return try std.fmt.allocPrint(a, "signed by '{s}', which '{s}' did not authorize", .{ who, try nameOf(a, issuer.subject) });
            if (!rc.validAt(resp.produced_at))
                return try std.fmt.allocPrint(a, "the responder certificate of '{s}' was not valid when the response was made", .{who});
            return null;
        };
        return "signed by a responder whose certificate is not available";
    }

    fn fromCrl(c: *Checker, bytes: []const u8, cert: *const Certificate, issuer: *const Certificate, at: i64, origin: Origin, notes: *std.ArrayList([]const u8)) Allocator.Error!?Found {
        const a = c.a;
        const crl = Crl.parse(bytes) catch {
            if (origin == .online) try notes.append(a, "the CRL is malformed");
            return null;
        };
        const where = origin.text();
        // Who signed it: the certificate's issuer (a direct CRL), or for
        // an indirect CRL a CRL issuer certified by the same CA.
        const direct = std.mem.eql(u8, crl.issuer, cert.issuer);
        if (!direct and !crl.scope.indirect) return null; // another CA's
        if (crl.delta) return null; // only complete CRLs are used
        if (try c.crlSignerProblem(&crl, issuer, direct)) |p| {
            try notes.append(a, try std.fmt.allocPrint(a, "CRL {s}: {s}", .{ where, p }));
            return null;
        }
        if (crl.unknown_critical) {
            try notes.append(a, try std.fmt.allocPrint(a, "CRL {s}: an unsupported critical extension", .{where}));
            return null;
        }
        const entry = crl.lookup(cert.serial, cert.issuer) catch {
            try notes.append(a, try std.fmt.allocPrint(a, "CRL {s}: an entry cannot be read", .{where}));
            return null;
        };
        if (entry) |e| if (e.reason != .remove_from_crl) {
            return .{ .state = .revoked, .method = .crl, .origin = origin, .issued = crl.this_update, .revoked_at = e.revoked_at, .reason = e.reason };
        };
        // Not listed: does the CRL cover this certificate?
        if (try c.scopeProblem(&crl, cert)) |p| {
            try notes.append(a, try std.fmt.allocPrint(a, "CRL {s}: {s}", .{ where, p }));
            return null;
        }
        if (try c.staleness("CRL", crl.this_update, crl.next_update, at, cert)) |p| {
            // ExpiredCertsOnCRL keeps entries of expired certificates.
            const keeps = if (crl.expired_certs_on_crl) |since| since <= cert.not_after else false;
            if (!(keeps and crl.this_update + skew >= at)) {
                try notes.append(a, try std.fmt.allocPrint(a, "{s} ({s})", .{ p, where }));
                return null;
            }
        }
        return .{ .state = .good, .method = .crl, .origin = origin, .issued = crl.this_update };
    }

    fn crlSignerProblem(c: *Checker, crl: *const Crl, issuer: *const Certificate, direct: bool) Allocator.Error!?[]const u8 {
        const a = c.a;
        if (direct) {
            if (issuer.key_usage) |ku| if (ku & Certificate.key_usage_crl_sign == 0) return "the issuer's certificate does not allow CRL signing";
            if ((try c.verify(crl.tbs, crl.sig_alg, crl.signature, issuer)) orelse return over_budget) return null;
            return try std.fmt.allocPrint(a, "its signature does not verify with the key of '{s}'", .{try nameOf(a, issuer.subject)});
        }
        // Indirect: a CRL issuer certificate issued by `issuer`.
        var tried: usize = 0;
        for (c.material.certs.items) |*ci| {
            if (!std.mem.eql(u8, ci.subject, crl.issuer) or tried == 4) continue;
            tried += 1;
            if (!((try c.verify(crl.tbs, crl.sig_alg, crl.signature, ci)) orelse return over_budget)) continue;
            if (ci.key_usage) |ku| if (ku & Certificate.key_usage_crl_sign == 0) return "the indirect CRL's issuer may not sign CRLs";
            if ((try c.issuedBy(ci, issuer)) orelse return over_budget) return null;
            return try std.fmt.allocPrint(a, "an indirect CRL from '{s}', which '{s}' did not certify", .{ try nameOf(a, ci.subject), try nameOf(a, issuer.subject) });
        }
        return "an indirect CRL whose issuer's certificate is not available";
    }

    /// Basic IssuingDistributionPoint checks: the certificate kind, the
    /// reasons and the distribution point name.
    fn scopeProblem(c: *Checker, crl: *const Crl, cert: *const Certificate) Allocator.Error!?[]const u8 {
        const s = crl.scope;
        const is_ca = cert.is_ca orelse false;
        if (s.only_attribute) return "it lists attribute certificates only";
        if (s.only_user and is_ca) return "it lists end-entity certificates only";
        if (s.only_ca and !is_ca) return "it lists CA certificates only";
        if (s.some_reasons) return "it covers only some revocation reasons";
        if (s.names) |names| {
            const dps = try cert.urls(c.a, .crl);
            if (dps.len == 0) return null;
            var r: der.Reader = .init(names);
            while (!r.atEnd()) {
                const g = r.next() catch break;
                if (g.tag != der.tag.context(6, false)) continue;
                for (dps) |u| if (std.mem.eql(u8, u, g.body)) return null;
            }
            return "its distribution point is not one the certificate names";
        }
        return null;
    }

    fn onlineOcsp(c: *Checker, o: *Online, cert: *const Certificate, issuer: *const Certificate, at: i64, notes: *std.ArrayList([]const u8)) Allocator.Error!?Found {
        const a = c.a;
        var asked: usize = 0;
        for (try cert.urls(a, .ocsp)) |url| {
            if (!net.allowedUrl(url, false) or asked == 2) continue;
            asked += 1;
            var nonce: [16]u8 = undefined;
            o.io.random(&nonce);
            const req = certRequest(a, cert, issuer, &nonce) orelse continue;
            const body = (try o.request(a, .{
                .url = url,
                .method = .POST,
                .body = req,
                .content_type = "application/ocsp-request",
                .accept = "application/ocsp-response",
                .max_size = o.max_ocsp_size,
            })) orelse {
                try notes.append(a, o.last_problem);
                continue;
            };
            const r = parseResponse(body) catch {
                try notes.append(a, try failedFor(a, url));
                continue;
            };
            const basic = r.basic orelse {
                try notes.append(a, try failedFor(a, url));
                continue;
            };
            if (try c.fromOcsp(basic, cert, issuer, at, .online, &nonce, notes)) |f| {
                if (o.keep) |k| if (decided(f)) try k.add(a, &k.ocsps, body);
                return f;
            }
        }
        return null;
    }

    fn certRequest(a: Allocator, cert: *const Certificate, issuer: *const Certificate, nonce: []const u8) ?[]const u8 {
        return ocspRequest(a, cert, issuer, nonce) catch null;
    }

    fn onlineCrl(c: *Checker, o: *Online, cert: *const Certificate, issuer: *const Certificate, at: i64, notes: *std.ArrayList([]const u8)) Allocator.Error!?Found {
        const a = c.a;
        var asked: usize = 0;
        for (try cert.urls(a, .crl)) |url| {
            if (!net.allowedUrl(url, false) or asked == 2) continue;
            asked += 1;
            const body = (try o.get(a, url, o.max_crl_size, "application/pkix-crl")) orelse {
                try notes.append(a, o.last_problem);
                continue;
            };
            // DER, or PEM ("X509 CRL") from some servers.
            var crl_der = body;
            if (body.len > 0 and body[0] != der.tag.sequence) {
                const blocks = der.pemBlocks(a, body) catch &.{};
                if (blocks.len > 0) crl_der = blocks[0].der;
            }
            _ = Crl.parse(crl_der) catch {
                try notes.append(a, try failedFor(a, url));
                continue;
            };
            if (try c.fromCrl(crl_der, cert, issuer, at, .online, notes)) |f| {
                if (o.keep) |k| if (decided(f)) try k.add(a, &k.crls, crl_der);
                return f;
            }
        }
        return null;
    }
};

const TestCerts = struct {
    ca: Certificate,
    intermediate: Certificate,
    revocable: Certificate,
    revoked: Certificate,
    p384: Certificate,

    fn load(a: Allocator) !TestCerts {
        return .{
            .ca = try testCert(a, "ca.pem"),
            .intermediate = try testCert(a, "intermediate.pem"),
            .revocable = try testCert(a, "revocation/revocable.pem"),
            .revoked = try testCert(a, "revocation/revoked.pem"),
            .p384 = try testCert(a, "signer-p384.pem"),
        };
    }
};

fn testFixture(a: Allocator, name: []const u8) ![]u8 {
    return @import("keys.zig").readFixture(a, name) orelse error.SkipZigTest;
}

fn testCert(a: Allocator, name: []const u8) !Certificate {
    return Certificate.parse((try der.pemBlocks(a, try testFixture(a, name)))[0].der);
}

/// The verdict on `cert` from document data `crls` and `ocsp` alone.
fn testCheck(a: Allocator, crls: []const []const u8, ocsp: []const []const u8, extra_certs: []const Certificate, cert: *const Certificate, issuer: *const Certificate, at: i64) !Verdict {
    var m: Material = .{};
    for (crls) |c| try m.addCrl(a, c);
    for (ocsp) |o| try m.addOcspResponse(a, o);
    try m.certs.appendSlice(a, extra_certs);
    var ops: usize = 64;
    var c: Checker = .{ .a = a, .material = &m, .ops_left = &ops };
    return c.check(cert, issuer, at);
}

fn expectNote(v: Verdict, state: State, part: []const u8) !void {
    errdefer std.debug.print("{s}: {s}, note: {?s}\n", .{ v.name, @tagName(v.state), v.note });
    try std.testing.expectEqual(state, v.state);
    try std.testing.expect(std.mem.indexOf(u8, v.note orelse "", part) != null);
}

test "CRLs" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try TestCerts.load(a);
    const ca_crl = try testFixture(a, "revocation/ca.crl");
    const nov = der.unixTime(2026, 11, 1, 0, 0, 0);
    const june = der.unixTime(2026, 6, 1, 0, 0, 0);

    const crl = try Crl.parse(ca_crl);
    try t.expectEqual(der.unixTime(2026, 7, 1, 0, 0, 0), crl.this_update);
    try t.expectEqual(@as(?i64, der.unixTime(2027, 7, 1, 0, 0, 0)), crl.next_update);
    const e = (try crl.lookup(c.revoked.serial, c.revoked.issuer)).?;
    try t.expectEqual(june, e.revoked_at);
    try t.expectEqual(Reason.key_compromise, e.reason.?);
    try t.expect((try crl.lookup(c.revocable.serial, c.revocable.issuer)) == null);
    // The same serial number from another issuer is another certificate.
    try t.expect((try crl.lookup(c.revoked.serial, c.intermediate.subject)) == null);

    // Listed or not, while the CRL is current (and before it was issued:
    // it lists revocations up to then).
    const good = try testCheck(a, &.{ca_crl}, &.{}, &.{}, &c.revocable, &c.ca, nov);
    try t.expectEqual(State.good, good.state);
    try t.expectEqual(Method.crl, good.method.?);
    try t.expectEqual(Origin.document, good.origin.?);
    try t.expectEqual(crl.this_update, good.issued.?);
    try t.expectEqual(State.good, (try testCheck(a, &.{ca_crl}, &.{}, &.{}, &c.revocable, &c.ca, june)).state);
    const rv = try testCheck(a, &.{ca_crl}, &.{}, &.{}, &c.revoked, &c.ca, nov);
    try t.expectEqual(State.revoked, rv.state);
    try t.expectEqual(june, rv.revoked_at.?);

    // Stale: the time is after nextUpdate.
    try expectNote(try testCheck(a, &.{ca_crl}, &.{}, &.{}, &c.revocable, &c.ca, der.unixTime(2028, 1, 1, 0, 0, 0)), .unknown, "before the time checked");
    const stale = try testFixture(a, "revocation/ca-stale.crl");
    try expectNote(try testCheck(a, &.{stale}, &.{}, &.{}, &c.revocable, &c.ca, nov), .unknown, "was valid from 2025-01-01 00:00:00 UTC to 2025-02-01 00:00:00 UTC");

    // A wrong signature.
    const forged = try a.dupe(u8, ca_crl);
    forged[forged.len - 1] ^= 1;
    try expectNote(try testCheck(a, &.{forged}, &.{}, &.{}, &c.revocable, &c.ca, nov), .unknown, "its signature does not verify with the key of 'pdftools Test CA'");
    // A revocation in a forged CRL counts for nothing either.
    try t.expectEqual(State.unknown, (try testCheck(a, &.{forged}, &.{}, &.{}, &c.revoked, &c.ca, nov)).state);

    // Another CA's CRL says nothing.
    const int_crl = try testFixture(a, "revocation/intermediate.crl");
    try expectNote(try testCheck(a, &.{int_crl}, &.{}, &.{}, &c.revocable, &c.ca, nov), .not_checked, "use --online");

    // A CRL for CA certificates only.
    const only_ca = try testFixture(a, "revocation/ca-onlyca.crl");
    try expectNote(try testCheck(a, &.{only_ca}, &.{}, &.{}, &c.revocable, &c.ca, nov), .unknown, "it lists CA certificates only");
    try t.expectEqual(State.good, (try testCheck(a, &.{only_ca}, &.{}, &.{}, &c.intermediate, &c.ca, nov)).state);

    // No issuer certificate, no check.
    try expectNote(try (struct {
        fn f(al: Allocator, crl_bytes: []const u8, cert: *const Certificate) !Verdict {
            var m: Material = .{};
            try m.addCrl(al, crl_bytes);
            var ops: usize = 8;
            var ch: Checker = .{ .a = al, .material = &m, .ops_left = &ops };
            return ch.check(cert, null, 0);
        }
    }).f(a, ca_crl, &c.revocable), .unknown, "its issuer's certificate is not available");
}

test "OCSP responses" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try TestCerts.load(a);
    const good_resp = try testFixture(a, "revocation/ocsp-good.der");
    const basic = (try parseResponse(good_resp)).basic.?;
    const resp = try BasicResponse.parse(a, basic);
    const produced = resp.produced_at;
    // A little after the response was made, and a year before.
    const at = produced + 3600;
    const before = produced - 365 * 86400;

    const good = try testCheck(a, &.{}, &.{good_resp}, &.{}, &c.revocable, &c.ca, at);
    try t.expectEqual(State.good, good.state);
    try t.expectEqual(Method.ocsp, good.method.?);
    try t.expectEqual(State.good, (try testCheck(a, &.{}, &.{good_resp}, &.{}, &c.revocable, &c.ca, before)).state);
    // About another certificate: no data.
    try t.expectEqual(State.not_checked, (try testCheck(a, &.{}, &.{good_resp}, &.{}, &c.revoked, &c.ca, at)).state);

    const rv = try testCheck(a, &.{}, &.{try testFixture(a, "revocation/ocsp-revoked.der")}, &.{}, &c.revoked, &c.ca, at);
    try t.expectEqual(State.revoked, rv.state);
    try t.expectEqual(der.unixTime(2026, 6, 1, 0, 0, 0), rv.revoked_at.?);
    try t.expectEqual(Reason.key_compromise, rv.reason.?);

    try expectNote(try testCheck(a, &.{}, &.{try testFixture(a, "revocation/ocsp-unknown.der")}, &.{}, &c.p384, &c.ca, at), .unknown, "does not know the certificate");

    // Signed by a responder the CA authorized; named by key hash.
    try t.expectEqual(State.good, (try testCheck(a, &.{}, &.{try testFixture(a, "revocation/ocsp-delegated.der")}, &.{}, &c.revocable, &c.ca, at)).state);
    try t.expectEqual(State.good, (try testCheck(a, &.{}, &.{try testFixture(a, "revocation/ocsp-keyid.der")}, &.{}, &c.revocable, &c.ca, at)).state);
    // Signed by a certificate of the CA that is not for OCSP.
    try expectNote(try testCheck(a, &.{}, &.{try testFixture(a, "revocation/ocsp-wrong-responder.der")}, &.{}, &c.revocable, &c.ca, at), .unknown, "signed by 'pdftools Test TSA', which is not an OCSP responder");
    // Another CA's response, about another certificate.
    const hopper = try testFixture(a, "revocation/ocsp-hopper.der");
    try t.expectEqual(State.not_checked, (try testCheck(a, &.{}, &.{hopper}, &.{}, &c.revocable, &c.ca, at)).state);

    // Valid for a minute only.
    const short = try testFixture(a, "revocation/ocsp-short.der");
    try t.expectEqual(State.good, (try testCheck(a, &.{}, &.{short}, &.{}, &c.revocable, &c.ca, produced)).state);
    try expectNote(try testCheck(a, &.{}, &.{short}, &.{}, &c.revocable, &c.ca, produced + 86400), .unknown, "before the time checked");

    // A tampered response.
    const forged = try a.dupe(u8, good_resp);
    const sig_at = std.mem.indexOf(u8, good_resp, resp.signature).?;
    forged[sig_at + 10] ^= 1;
    try expectNote(try testCheck(a, &.{}, &.{forged}, &.{}, &c.revocable, &c.ca, at), .unknown, "its signature does not verify");

    // OCSP is preferred to a CRL; a revocation wins over a good answer.
    const ca_crl = try testFixture(a, "revocation/ca.crl");
    const both = try testCheck(a, &.{ca_crl}, &.{good_resp}, &.{}, &c.revocable, &c.ca, at);
    try t.expectEqual(Method.ocsp, both.method.?);
    const mixed = try testCheck(a, &.{ca_crl}, &.{good_resp}, &.{}, &c.revoked, &c.ca, at);
    try t.expectEqual(State.revoked, mixed.state);
    try t.expectEqual(Method.crl, mixed.method.?);

    // Requests name the certificate as the responses do.
    const nonce = "0123456789abcdef";
    const req = try ocspRequest(a, &c.revocable, &c.ca, nonce);
    var r = (try der.parse(req)).reader();
    var tbs = (try r.expect(der.tag.sequence)).reader();
    var list = (try tbs.expect(der.tag.sequence)).reader();
    var one = (try list.expect(der.tag.sequence)).reader();
    const id = try CertId.parse(try one.expect(der.tag.sequence));
    try t.expect(id.matches(&c.revocable, &c.ca));
    try t.expect(!id.matches(&c.revoked, &c.ca));
    try t.expect(std.mem.indexOf(u8, req, nonce) != null);
}
