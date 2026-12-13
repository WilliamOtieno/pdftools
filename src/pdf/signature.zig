//! Digital signature verification: every signature field of a document
//! with its signer, signing time and the verdicts on integrity (the
//! /ByteRange digest and the CMS signature), coverage (what the signature
//! does not cover, and what later incremental updates changed),
//! certificate validity at signing time, chain trust and revocation.
//!
//! Supported SubFilters: adbe.pkcs7.detached, ETSI.CAdES.detached,
//! adbe.pkcs7.sha1 and ETSI.RFC3161 (document time stamps). Revocation
//! data (CRLs, OCSP responses) comes from the signature and the DSS
//! dictionary, and from the CAs only when the caller allows the network
//! (see revocation.zig).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const obj = @import("object.zig");
const document = @import("document.zig");
const parser_mod = @import("parser.zig");
const forms = @import("forms.zig");
const textstr = @import("textstr.zig");
const der = @import("der.zig");
const x509 = @import("x509.zig");
const cms = @import("cms.zig");
const revocation = @import("revocation.zig");
const mdp = @import("mdp.zig");
const Document = document.Document;
const Object = obj.Object;
const Dict = obj.Dict;
const Array = obj.Array;
const Ref = obj.Ref;
const HashAlg = x509.HashAlg;
const Bundle = std.crypto.Certificate.Bundle;

pub const Status = enum {
    ok,
    /// Not a failure, but worth knowing (later changes, unusual ranges).
    warning,
    failed,
    /// Could not be checked (unsupported format, no trust store).
    unknown,
};

pub const Check = struct {
    status: Status = .unknown,
    message: []const u8 = "",
};

pub const Signer = struct {
    /// Subject common name, organization and the full name.
    common_name: ?[]const u8,
    organization: ?[]const u8,
    subject: []const u8,
    issuer: []const u8,
    /// Hexadecimal.
    serial: []const u8,
    not_before: i64,
    not_after: i64,
};

pub const TimeStampInfo = struct {
    time: i64,
    authority: ?[]const u8,
    check: Check,
};

pub const Coverage = struct {
    check: Check = .{},
    /// The signed ranges reach the end of the file.
    whole_file: bool = false,
    /// Bytes the signature covers (up to the end of its revision).
    signed_bytes: u64 = 0,
    file_bytes: u64 = 0,
    /// Incremental updates (cross-reference sections) after the signature.
    later_updates: usize = 0,
    /// What those updates changed, e.g. "1 signature field (Sig2)".
    later_changes: []const []const u8 = &.{},
};

/// What changed after signing, judged against what the signature permits
/// (see mdp.zig).
pub const Modifications = struct {
    /// ok, warning (an approval signature, after which the document
    /// changed beyond form filling and comments) or failed (a change the
    /// certification or a field lock does not permit). The message is
    /// empty when there is nothing to say: no later updates, and no
    /// certification or lock.
    check: Check = .{},
    /// The strongest kind of change.
    level: mdp.Level = .none,
    /// The most the signature permits: null when nothing limits changes.
    permitted: ?mdp.Level = null,
    /// Every change, grouped.
    changes: []const mdp.Change = &.{},
    /// The changes that are not permitted, and the locked fields changed.
    not_permitted: []const []const u8 = &.{},
    locked_fields: []const []const u8 = &.{},
    /// The field lock (FieldMDP) of this signature.
    lock: ?mdp.Lock = null,
};

pub const Signature = struct {
    /// Full field name.
    field: []const u8,
    /// Zero-based page of the field's widget.
    page: ?usize = null,
    visible: bool = false,
    signed: bool = false,
    /// /Type /DocTimeStamp: a document time stamp, not a signature.
    document_timestamp: bool = false,
    filter: ?[]const u8 = null,
    sub_filter: ?[]const u8 = null,
    signer: ?Signer = null,
    /// Unix seconds, and where it came from: "signingTime attribute",
    /// "/M entry, claimed by the signer" or "time stamp".
    signing_time: ?i64 = null,
    signing_time_source: ?[]const u8 = null,
    /// /Name, /Reason, /Location, /ContactInfo of the signature dictionary.
    name: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    location: ?[]const u8 = null,
    contact: ?[]const u8 = null,
    digest_algorithm: ?[]const u8 = null,
    signature_algorithm: ?[]const u8 = null,
    /// DocMDP permissions (1, 2 or 3) of a certification signature.
    certification: ?i64 = null,
    integrity: Check = .{},
    coverage: Coverage = .{},
    modifications: Modifications = .{},
    certificate: Check = .{},
    trust: Check = .{},
    chain: []const []const u8 = &.{},
    timestamp: ?TimeStampInfo = null,
    revocation: Revocation = .{},
    /// Long-term validation data: the document has a DSS dictionary, and
    /// that has a VRI entry for this signature (keyed by the SHA-1 of its
    /// /Contents).
    ltv: Ltv = .{},

    /// The signature does not match the document: integrity or the byte
    /// range failed.
    pub fn broken(s: *const Signature) bool {
        return s.signed and (s.integrity.status == .failed or s.coverage.check.status == .failed);
    }

    /// The document was changed after signing in a way the signature
    /// does not permit (its certification, or its field lock).
    pub fn notPermitted(s: *const Signature) bool {
        return s.signed and s.modifications.check.status == .failed;
    }

    /// Broken, changed in a way not permitted, or a certificate of the
    /// signer's chain was revoked before the signing time.
    pub fn invalid(s: *const Signature) bool {
        return s.broken() or s.notPermitted() or (s.signed and s.revocation.revoked);
    }
};

pub const Ltv = struct {
    dss: bool = false,
    vri: bool = false,
};

pub const Revocation = struct {
    /// Summary verdict; the message is empty when nothing was checked
    /// (no signer certificate).
    check: Check = .{},
    /// The time the certificates were checked at, where it came from, and
    /// whether a time stamp vouches for it (otherwise the signer claims it).
    time: ?i64 = null,
    time_source: ?[]const u8 = null,
    time_trusted: bool = false,
    /// The signer's chain from the signer up, without the trust anchor.
    certificates: []const revocation.Verdict = &.{},
    /// A certificate was revoked before the time checked.
    revoked: bool = false,
};

pub const Options = struct {
    /// Trusted roots for the chain check; null leaves trust unknown.
    roots: ?*const Bundle = null,
    /// Why `roots` is null, shown as the trust verdict.
    roots_unavailable: []const u8 = "no trusted roots were given",
    /// Fetch revocation data (and missing issuer certificates) from the
    /// CAs. Null: the document's data only, no network.
    online: ?*revocation.Online = null,
    /// Unix seconds; revocation is checked at this time for signatures
    /// that state no signing time.
    now: ?i64 = null,
};

const other_root_files_linux = [_][]const u8{"/data/data/com.termux/files/usr/etc/tls/cert.pem"};
const other_root_files_freebsd = [_][]const u8{"/usr/local/share/certs/ca-root-nss.crt"};

/// Trusted root certificates: the operating system's store and/or PEM
/// files. Expired roots are kept, since signatures are checked at their
/// signing time.
pub const Roots = struct {
    bundle: Bundle = .empty,
    /// Why no roots are available.
    problem: ?[]const u8 = null,

    /// On error.TrustFileUnreadable, `failed` is set to the file.
    pub fn load(gpa: Allocator, io: std.Io, system: bool, files: []const []const u8, failed: *[]const u8) (Allocator.Error || error{TrustFileUnreadable})!Roots {
        var r: Roots = .{};
        errdefer r.bundle.deinit(gpa);
        const epoch: std.Io.Timestamp = .{ .nanoseconds = 0 };
        if (system) {
            r.bundle.rescan(gpa, io, epoch) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => r.problem = "the system's trusted certificates could not be read",
            };
            if (r.bundle.map.count() == 0) try r.addOtherStores(gpa, io, epoch);
        }
        for (files) |f| r.addFile(gpa, io, f) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                failed.* = f;
                return error.TrustFileUnreadable;
            },
        };
        if (r.bundle.map.count() > 0) {
            r.problem = null;
        } else if (r.problem == null) {
            r.problem = if (system) "no trusted root certificates found on this system" else "no trusted root certificates given";
        }
        return r;
    }

    /// Root stores std does not look in: Termux's (its packages live under
    /// the app's prefix, not /etc), and on FreeBSD the ca_root_nss bundle
    /// without its /etc/ssl/cert.pem link, then the base system's certctl
    /// directory (FreeBSD 14 has no /etc/ssl/cert.pem of its own).
    fn addOtherStores(r: *Roots, gpa: Allocator, io: std.Io, epoch: std.Io.Timestamp) Allocator.Error!void {
        const files: []const []const u8 = switch (builtin.os.tag) {
            .linux => &other_root_files_linux,
            .freebsd => &other_root_files_freebsd,
            else => &.{},
        };
        for (files) |f| {
            r.bundle.addCertsFromFilePathAbsolute(gpa, io, epoch, f) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (r.bundle.map.count() > 0) return;
        }
        if (builtin.os.tag == .freebsd) r.bundle.addCertsFromDirPathAbsolute(gpa, io, epoch, "/etc/ssl/certs") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }

    /// The certificates of a PEM (or DER) file.
    fn addFile(r: *Roots, gpa: Allocator, io: std.Io, path: []const u8) !void {
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20));
        defer gpa.free(data);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        for (try der.pemBlocks(arena.allocator(), data)) |b| {
            if (b.label.len > 0 and !std.mem.eql(u8, b.label, "CERTIFICATE")) continue;
            try x509.addRoot(gpa, &r.bundle, b.der);
        }
    }

    pub fn deinit(r: *Roots, gpa: Allocator) void {
        r.bundle.deinit(gpa);
    }

    pub fn options(r: *const Roots) Options {
        if (r.problem) |p| return .{ .roots_unavailable = p };
        return .{ .roots = &r.bundle };
    }
};

/// Check every signature field of `doc`. `file` is the complete file the
/// document was opened from (byte ranges count from its first byte).
/// Everything is allocated in `a`.
pub fn verify(doc: *Document, a: Allocator, file: []const u8, opts: Options) ![]Signature {
    var out: std.ArrayList(Signature) = .empty;
    const fields = try collectFields(doc, a);
    if (fields.len == 0) return out.items;
    var pages: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    for (try doc.pages(), 0..) |p, i| {
        const pd = (try doc.resolveDict(.{ .ref = p })) orelse continue;
        const annots = (try doc.getArray(pd, "Annots")) orelse continue;
        for (annots.items) |e| if (e == .ref) try pages.put(a, e.ref.num, i);
    }
    var ctx: Ctx = .{ .doc = doc, .a = a, .file = file, .opts = opts, .contents_left = file.len + (1 << 20) };
    ctx.dss = dssMaterial(doc, a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .{},
    };
    ctx.dss_dict = dssDict(doc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    // Fields sharing a signature dictionary share its verdict.
    var checked: std.AutoHashMapUnmanaged(*const Dict, usize) = .empty;
    // (copy, original) indices of such fields.
    var copies: std.ArrayList([2]usize) = .empty;
    for (fields) |f| {
        var s: Signature = .{ .field = try a.dupe(u8, f.name) };
        for (f.widgets) |wr| {
            if (pages.get(wr.num)) |pi| {
                s.page = pi;
                const wd = (try doc.resolveDict(.{ .ref = wr })) orelse continue;
                s.visible = try isVisible(doc, wd);
                break;
            }
        }
        if (try doc.getDict(f.dict, "V")) |v| {
            s.signed = true;
            const gop = try checked.getOrPut(a, v);
            if (gop.found_existing) {
                var same = out.items[gop.value_ptr.*];
                same.field = s.field;
                same.page = s.page;
                same.visible = s.visible;
                try copies.append(a, .{ out.items.len, gop.value_ptr.* });
                try out.append(a, same);
                continue;
            }
            gop.value_ptr.* = out.items.len;
            if (checked.count() > max_signatures) {
                s.integrity = .{ .status = .unknown, .message = "not checked: the document has too many signatures" };
                try out.append(a, s);
                continue;
            }
            ctx.index = out.items.len;
            ctx.field = f.dict;
            ctx.check(&s, v) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    s.integrity = .{ .status = .failed, .message = try std.fmt.allocPrint(a, "cannot read the signature: {s}", .{@errorName(err)}) };
                },
            };
        }
        try out.append(a, s);
    }
    // Revocation needs every signature's verdict first: a later document
    // time stamp can vouch for an earlier signature's time.
    for (ctx.pending.items) |*p| try ctx.checkRevocation(&out.items[p.index], p, out.items);
    for (copies.items) |cp| out.items[cp[0]].revocation = out.items[cp[1]].revocation;
    return out.items;
}

/// A signature whose certification or field lock does not permit some of
/// the changes made after it.
pub const Violation = struct {
    field: []const u8,
    certification: ?i64,
    /// The changes not permitted, then the locked fields changed.
    not_permitted: []const []const u8,
    locked_fields: []const []const u8,
};

/// The signatures of `file` (opened as `doc`) that changes after them
/// invalidate, without checking the signatures themselves: to warn about
/// an edit.
pub fn violations(doc: *Document, a: Allocator, file: []const u8) ![]Violation {
    var out: std.ArrayList(Violation) = .empty;
    const fields = try collectFields(doc, a);
    var ctx: Ctx = .{ .doc = doc, .a = a, .file = file, .opts = .{}, .contents_left = 0 };
    for (fields) |f| {
        const v = (try doc.getDict(f.dict, "V")) orelse continue;
        const arr = (try doc.getArray(v, "ByteRange")) orelse continue;
        if (arr.items.len < 2 or arr.items.len % 2 != 0) continue;
        const start = (try doc.resolve(arr.items[arr.items.len - 2])).asInt() orelse continue;
        const len = (try doc.resolve(arr.items[arr.items.len - 1])).asInt() orelse continue;
        if (start < 0 or len < 0 or start +| len > file.len) continue;
        var s: Signature = .{ .field = f.name, .signed = true };
        s.document_timestamp = v.isType("DocTimeStamp");
        s.certification = try docMdp(doc, v);
        // Only a certification or a lock limits what may change.
        if (s.certification == null and (mdp.lockOf(doc, a, f.dict, v) catch null) == null) continue;
        ctx.field = f.dict;
        const later = try ctx.laterChanges(@intCast(start + len));
        try ctx.checkModifications(&s, v, @intCast(start + len), later);
        if (!s.notPermitted()) continue;
        try out.append(a, .{
            .field = f.name,
            .certification = s.certification,
            .not_permitted = s.modifications.not_permitted,
            .locked_fields = s.modifications.locked_fields,
        });
    }
    return out.items;
}

/// The revocation data and certificates of the document's DSS dictionary
/// (ETSI EN 319 142-1): its /Certs, /CRLs and /OCSPs and those of every
/// /VRI entry. All of it is offered to every signature; what applies is
/// found by issuer and serial number.
fn dssMaterial(doc: *Document, a: Allocator) !revocation.Material {
    var m: revocation.Material = .{};
    const dss = (try doc.getDict(try doc.catalog(), "DSS")) orelse return m;
    var budget: usize = 64 << 20; // decoded bytes
    try dssArrays(doc, a, dss, .{ "Certs", "CRLs", "OCSPs" }, &m, &budget);
    if (try doc.getDict(dss, "VRI")) |vri| {
        for (vri.entries.items, 0..) |e, i| {
            if (i == revocation.Material.max_items) break;
            const d = (try doc.resolveDict(e.value)) orelse continue;
            try dssArrays(doc, a, d, .{ "Cert", "CRL", "OCSP" }, &m, &budget);
        }
    }
    return m;
}

/// The catalog's /DSS dictionary.
fn dssDict(doc: *Document) !?*Dict {
    return doc.getDict(try doc.catalog(), "DSS");
}

/// Whether the DSS has a /VRI entry for the signature with these
/// /Contents: its key is the hexadecimal SHA-1 of the bytes (uppercase in
/// ETSI EN 319 142-1; lowercase is accepted too).
fn hasVri(doc: *Document, dss: *const Dict, contents: []const u8) !bool {
    const vri = (try doc.getDict(dss, "VRI")) orelse return false;
    var sha1: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(contents, &sha1, .{});
    const key = std.fmt.bytesToHex(sha1, .upper);
    for (vri.entries.items) |e| {
        if (std.ascii.eqlIgnoreCase(e.key, &key)) return true;
    }
    return false;
}

fn dssArrays(doc: *Document, a: Allocator, d: *const Dict, keys: [3][]const u8, m: *revocation.Material, budget: *usize) !void {
    for (keys, 0..) |key, kind| {
        const arr = (try doc.getArray(d, key)) orelse continue;
        for (arr.items, 0..) |item, i| {
            if (i == revocation.Material.max_items) break;
            const o = try doc.resolve(item);
            const st = o.asStream() orelse continue;
            if (st.data.len > budget.*) return;
            const data = doc.decodeStream(st) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (data.len > budget.*) return;
            budget.* -= data.len;
            switch (kind) {
                0 => try m.addCert(a, data),
                1 => try m.addCrl(a, data),
                else => try m.addOcspResponse(a, data),
            }
        }
    }
}

/// Whether any signature field of `doc` is signed.
pub fn anySigned(doc: *Document) !bool {
    var arena: std.heap.ArenaAllocator = .init(doc.gpa);
    defer arena.deinit();
    for (try collectFields(doc, arena.allocator())) |f| {
        if (f.dict.contains("V")) return true;
    }
    return false;
}

pub const Field = struct { name: []const u8, dict: *Dict, widgets: []const Ref };

/// Terminal signature fields of the AcroForm, in tree order.
pub fn collectFields(doc: *Document, a: Allocator) ![]Field {
    var out: std.ArrayList(Field) = .empty;
    const cat = try doc.catalog();
    const af = (try doc.getDict(cat, "AcroForm")) orelse return out.items;
    const fields = (try doc.getArray(af, "Fields")) orelse return out.items;
    var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
    try walk(doc, a, fields, "", null, &out, &seen, 0);
    return out.items;
}

fn walk(doc: *Document, a: Allocator, arr: *const Array, prefix: []const u8, ft_in: ?[]const u8, out: *std.ArrayList(Field), seen: *std.AutoHashMapUnmanaged(usize, void), depth: usize) !void {
    if (depth > 32) return;
    for (arr.items) |entry| {
        const d = (try doc.resolveDict(entry)) orelse continue;
        if ((try seen.getOrPut(a, @intFromPtr(d))).found_existing) continue;
        var name = prefix;
        if (try doc.getString(d, "T")) |t| {
            const part = try forms.decodeText(a, t);
            name = if (prefix.len > 0) try std.mem.concat(a, u8, &.{ prefix, ".", part }) else part;
        }
        const ft = (try doc.getName(d, "FT")) orelse ft_in;
        var kids = try doc.getArray(d, "Kids");
        // A Kids array shared with an earlier field adds nothing new (and
        // shared by thousands, it was scanned and copied for each).
        if (kids) |ks| if ((try seen.getOrPut(a, @intFromPtr(ks))).found_existing) {
            kids = null;
        };
        var child_fields = false;
        if (kids) |ks| for (ks.items) |k| {
            if (try doc.resolveDict(k)) |kd| child_fields = child_fields or kd.contains("T");
        };
        if (child_fields) {
            try walk(doc, a, kids.?, name, ft, out, seen, depth + 1);
            continue;
        }
        const is_sig = if (ft) |f| std.mem.eql(u8, f, "Sig") else false;
        if (!is_sig) continue;
        var widgets: std.ArrayList(Ref) = .empty;
        if (entry == .ref and (d.contains("Rect") or d.contains("Subtype"))) try widgets.append(a, entry.ref);
        if (kids) |ks| for (ks.items) |k| if (k == .ref) try widgets.append(a, k.ref);
        try out.append(a, .{ .name = name, .dict = d, .widgets = widgets.items });
    }
}

fn isVisible(doc: *Document, w: *const Dict) !bool {
    const r = (try doc.getRect(w, "Rect")) orelse return false;
    if (r[2] - r[0] < 1 or r[3] - r[1] < 1) return false;
    const f = (try doc.getInt(w, "F")) orelse 0;
    return f & (2 | 32) == 0; // Hidden, NoView
}

/// Signatures checked in one document; each costs a pass over the file
/// and a few public-key operations.
const max_signatures = 100;

/// What the revocation pass needs of a checked signature.
const Pending = struct {
    /// Index in the report.
    index: usize,
    cert: x509.Certificate,
    /// Certificates to build the chain from.
    pool: []const x509.Certificate,
    /// Revocation data carried by the signature itself.
    material: revocation.Material,
};

const Ctx = struct {
    doc: *Document,
    a: Allocator,
    file: []const u8,
    opts: Options,
    /// The DSS dictionary's data, for every signature.
    dss: revocation.Material = .{},
    /// The DSS dictionary itself.
    dss_dict: ?*Dict = null,
    /// Index in the report of the signature being checked, and its field.
    index: usize = 0,
    field: ?*const Dict = null,
    /// Comparisons of a signed revision with the document left.
    analyses_left: usize = 32,
    pending: std.ArrayList(Pending) = .empty,
    /// Public-key operations left for CRL and OCSP signatures, and the
    /// ones made.
    ops_left: usize = 512,
    verified: revocation.Verified = .empty,
    sections: ?[]const Section = null,
    /// What is left of the /Contents bytes to check. Genuine signatures
    /// hold distinct strings of the file; dictionaries sharing one large
    /// string would multiply the work.
    contents_left: usize,

    fn check(c: *Ctx, s: *Signature, v: *Dict) !void {
        const doc = c.doc;
        const a = c.a;
        s.document_timestamp = v.isType("DocTimeStamp");
        s.filter = try dupe(a, try doc.getName(v, "Filter"));
        s.sub_filter = try dupe(a, try doc.getName(v, "SubFilter"));
        s.name = try c.text(v, "Name");
        s.reason = try c.text(v, "Reason");
        s.location = try c.text(v, "Location");
        s.contact = try c.text(v, "ContactInfo");
        s.certification = try docMdp(doc, v);
        const m_time: ?i64 = if (try doc.getString(v, "M")) |m| parsePdfDate(m) else null;

        const contents = (try doc.getString(v, "Contents")) orelse {
            s.integrity = .{ .status = .failed, .message = "the signature dictionary has no /Contents" };
            return;
        };
        if (contents.len > c.contents_left) {
            s.integrity = .{ .status = .unknown, .message = "not checked: the signatures' /Contents add up to more than the file holds" };
            return;
        }
        c.contents_left -= contents.len;
        if (c.dss_dict) |dss| s.ltv = .{ .dss = true, .vri = hasVri(doc, dss, contents) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => false,
        } };
        const parts = try c.byteRange(s, v, contents);

        const sf = s.sub_filter orelse "";
        const Kind = enum { detached, sha1, rfc3161, unsupported };
        const kind: Kind = if (std.mem.eql(u8, sf, "adbe.pkcs7.detached") or std.mem.eql(u8, sf, "ETSI.CAdES.detached"))
            .detached
        else if (std.mem.eql(u8, sf, "adbe.pkcs7.sha1"))
            .sha1
        else if (std.mem.eql(u8, sf, "ETSI.RFC3161"))
            .rfc3161
        else
            .unsupported;
        if (kind == .unsupported) {
            s.integrity = .{ .status = .unknown, .message = try std.fmt.allocPrint(a, "unsupported SubFilter '{s}'", .{sf}) };
            s.signing_time = m_time;
            if (m_time != null) s.signing_time_source = "/M entry, claimed by the signer";
            return;
        }
        // With an invalid byte range (integrity already failed) the signer
        // is still described.
        const range_ok = parts != null;
        const ranges = parts orelse &.{};

        if (kind == .rfc3161) {
            const ts = cms.parseTimeStamp(a, contents) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    s.integrity = .{ .status = .failed, .message = "the time-stamp token is malformed" };
                    return;
                },
            };
            try c.describeSigner(s, &ts.sd, &ts.sd.signers[0], ts.result);
            s.signing_time = ts.time;
            s.signing_time_source = "time stamp";
            if (!range_ok) {
                // keep the byte range verdict
            } else if (!ts.result.ok()) {
                s.integrity = .{ .status = .failed, .message = ts.result.problem orelse "the time stamp's signature does not verify" };
            } else if (!cms.timeStampCovers(&ts, ranges)) {
                s.integrity = .{ .status = .failed, .message = "the document digest does not match the time stamp's message imprint" };
            } else {
                s.integrity = .{ .status = .ok, .message = "the document digest matches the time stamp and its signature verifies" };
            }
            var material: revocation.Material = .{};
            try c.cmsMaterial(&material, &ts.sd, &ts.sd.signers[0]);
            if (ts.result.cert) |cert| try c.certChecks(s, cert, ts.sd.certificates, ts.time, &material);
            return;
        }

        const sd = cms.parse(a, contents) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                s.integrity = .{ .status = .failed, .message = "the signature value (CMS) is malformed" };
                return;
            },
        };
        if (sd.signers.len == 0) {
            s.integrity = .{ .status = .failed, .message = "the signature value has no signer" };
            return;
        }
        const si = &sd.signers[0];
        var res: cms.Result = undefined;
        var sha1_ok = true;
        if (kind == .sha1) {
            const content = sd.content orelse {
                s.integrity = .{ .status = .failed, .message = "adbe.pkcs7.sha1 signature without encapsulated digest" };
                return;
            };
            var buf: [HashAlg.max_len]u8 = undefined;
            sha1_ok = std.mem.eql(u8, HashAlg.sha1.digest(ranges, &buf), content);
            res = try cms.verifySigner(a, &sd, si, &.{content});
        } else {
            res = try cms.verifySigner(a, &sd, si, ranges);
        }
        try c.describeSigner(s, &sd, si, res);

        if (!range_ok) {
            // keep the byte range verdict
        } else if (res.ok() and sha1_ok) {
            s.integrity = .{ .status = .ok, .message = "the document digest matches and the signature verifies" };
        } else if (!sha1_ok) {
            s.integrity = .{ .status = .failed, .message = "the document's SHA-1 digest does not match the signed one" };
        } else {
            s.integrity = .{ .status = if (res.scheme == null or res.digest_alg == null) .unknown else .failed, .message = res.problem orelse "the signature does not verify" };
            if (res.cert == null) s.integrity.status = .failed;
        }

        // Signing time: signed attribute, else /M; a verified time stamp
        // is the better time for the certificate checks.
        if (res.signing_time) |t| {
            s.signing_time = t;
            s.signing_time_source = "signingTime attribute";
        } else if (m_time) |t| {
            s.signing_time = t;
            s.signing_time_source = "/M entry, claimed by the signer";
        }
        var check_time = s.signing_time;
        if (try si.attribute(false, cms.oids.timestamp_token)) |tok| {
            s.timestamp = try c.timeStamp(tok.raw, si.signature);
            if (s.timestamp.?.check.status == .ok) check_time = s.timestamp.?.time;
        }
        var material: revocation.Material = .{};
        try c.cmsMaterial(&material, &sd, si);
        if (res.cert) |cert| try c.certChecks(s, cert, sd.certificates, check_time, &material);
    }

    /// Revocation data inside the CMS signature: the SignedData crls
    /// field, the adbe-revocationInfoArchival signed attribute, and the
    /// CAdES revocationValues and certificateValues unsigned attributes.
    fn cmsMaterial(c: *Ctx, m: *revocation.Material, sd: *const cms.SignedData, si: *const cms.SignerInfo) !void {
        const a = c.a;
        if (sd.crls) |crls| try m.addSignedDataCrls(a, crls);
        if (si.attribute(true, revocation.oids.adbe_revocation_info) catch null) |v| try m.addArchival(a, v);
        if (si.attribute(false, revocation.oids.revocation_values) catch null) |v| try m.addRevocationValues(a, v);
        if (si.attribute(false, revocation.oids.certificate_values) catch null) |v| try m.addCertificateValues(a, v);
    }

    fn text(c: *Ctx, d: *const Dict, key: []const u8) !?[]const u8 {
        const s = (try c.doc.getString(d, key)) orelse return null;
        return try c.a.dupe(u8, try textstr.toUtf8(c.a, s));
    }

    /// Validate /ByteRange against the file and return the signed parts.
    fn byteRange(c: *Ctx, s: *Signature, v: *const Dict, contents: []const u8) !?[]const []const u8 {
        const a = c.a;
        const file = c.file;
        s.coverage.file_bytes = file.len;
        const arr = (try c.doc.getArray(v, "ByteRange")) orelse {
            s.coverage.check = .{ .status = .failed, .message = "the signature has no /ByteRange" };
            s.integrity = .{ .status = .failed, .message = "nothing is signed (no /ByteRange)" };
            return null;
        };
        if (arr.items.len < 2 or arr.items.len % 2 != 0) return c.badRange(s, "malformed /ByteRange");
        var parts: std.ArrayList([]const u8) = .empty;
        var end: u64 = 0;
        var prev_end: u64 = 0;
        var i: usize = 0;
        while (i < arr.items.len) : (i += 2) {
            const start = (try c.doc.resolve(arr.items[i])).asInt() orelse return c.badRange(s, "malformed /ByteRange");
            const len = (try c.doc.resolve(arr.items[i + 1])).asInt() orelse return c.badRange(s, "malformed /ByteRange");
            if (start < 0 or len < 0 or @as(u64, @intCast(start)) < prev_end) return c.badRange(s, "malformed /ByteRange");
            const st: u64 = @intCast(start);
            const ln: u64 = @intCast(len);
            if (st + ln > file.len) return c.badRange(s, "/ByteRange reaches past the end of the file");
            try parts.append(a, file[st .. st + ln]);
            prev_end = st + ln;
            end = st + ln;
        }
        s.coverage.signed_bytes = end;
        s.coverage.whole_file = end == file.len;

        // The usual form: [0 a b c], the gap being exactly this signature's
        // /Contents string.
        const r = arr.items;
        const first_start = (try c.doc.resolve(r[0])).asInt().?;
        var problems: std.ArrayList([]const u8) = .empty;
        if (first_start != 0) try problems.append(a, "does not start at the beginning of the file");
        if (r.len == 4) {
            const gap_start: usize = @intCast(first_start + (try c.doc.resolve(r[1])).asInt().?);
            const gap_end: usize = @intCast((try c.doc.resolve(r[2])).asInt().?);
            if (!gapIsContents(file, gap_start, gap_end, contents)) {
                return c.badRange(s, "the unsigned gap in /ByteRange is not this signature's /Contents");
            }
        } else {
            try problems.append(a, "has an unusual number of ranges");
        }
        if (!endsRevision(file[0..end])) try problems.append(a, "does not end at the end of a revision");

        const later = try c.laterChanges(end);
        s.coverage.later_updates = later.updates;
        s.coverage.later_changes = later.changes;
        try c.checkModifications(s, v, end, later);
        if (problems.items.len > 0) {
            s.coverage.check = .{ .status = .warning, .message = try std.fmt.allocPrint(a, "the signed range {s}", .{try std.mem.join(a, " and ", problems.items)}) };
        } else if (s.coverage.whole_file) {
            s.coverage.check = .{ .status = .ok, .message = "the signature covers the whole file" };
        } else {
            s.coverage.check = .{ .status = .warning, .message = try std.fmt.allocPrint(a, "the signature covers its revision ({d} of {d} bytes); {d} incremental update(s) follow", .{ end, file.len, later.updates }) };
        }
        return parts.items;
    }

    fn badRange(c: *Ctx, s: *Signature, msg: []const u8) ?[]const []const u8 {
        _ = c;
        s.coverage.check = .{ .status = .failed, .message = msg };
        s.integrity = .{ .status = .failed, .message = "the signed byte range is invalid" };
        return null;
    }

    fn describeSigner(c: *Ctx, s: *Signature, sd: *const cms.SignedData, si: *const cms.SignerInfo, res: cms.Result) !void {
        const a = c.a;
        _ = sd;
        if (res.digest_alg) |h| s.digest_algorithm = h.name() else {
            s.digest_algorithm = try der.formatOid(a, (si.digest_alg.child(der.tag.oid) catch return).body);
        }
        if (res.cert) |cert| {
            s.signer = .{
                .common_name = try dupe(a, try x509.nameAttribute(a, cert.subject, x509.oids.common_name)),
                .organization = try dupe(a, try x509.nameAttribute(a, cert.subject, x509.oids.organization)),
                .subject = try x509.formatName(a, cert.subject),
                .issuer = try x509.formatName(a, cert.issuer),
                .serial = try std.fmt.allocPrint(a, "{x}", .{cert.serial}),
                .not_before = cert.not_before,
                .not_after = cert.not_after,
            };
            const key = try cert.public_key.describe(a);
            s.signature_algorithm = if (res.scheme) |sc| switch (sc) {
                .ecdsa => key,
                else => try std.fmt.allocPrint(a, "{s} {s}", .{ key, sc.describe() }), // "RSA 2048-bit PKCS#1 v1.5"
            } else key;
        }
    }

    fn certChecks(c: *Ctx, s: *Signature, cert: *const x509.Certificate, pool_in: []const x509.Certificate, at_in: ?i64, material: *const revocation.Material) !void {
        const a = c.a;
        // The signature's certificates, then validation data from the
        // signature and the DSS, then (online) issuers named by
        // authorityInfoAccess.
        var all: std.ArrayList(x509.Certificate) = .empty;
        try all.appendSlice(a, pool_in);
        try all.appendSlice(a, material.certs.items);
        try all.appendSlice(a, c.dss.certs.items);
        if (c.opts.online) |o| try c.fetchIssuers(o, cert, &all);
        const pool = all.items;
        try c.pending.append(a, .{ .index = c.index, .cert = cert.*, .pool = pool, .material = material.* });
        const at = at_in orelse {
            s.certificate = .{ .status = .unknown, .message = "no signing time to check the certificate against" };
            if (c.opts.roots) |roots| {
                const now = std.math.clamp(cert.not_before, cert.not_before, cert.not_after);
                const tr = try x509.evaluateTrust(a, cert, pool, roots, now);
                s.trust = .{ .status = if (tr.trusted) .ok else .failed, .message = tr.message };
                s.chain = tr.chain;
            } else {
                s.trust = .{ .status = .unknown, .message = c.opts.roots_unavailable };
                s.chain = try chainNames(a, cert, pool);
            }
            return;
        };
        const range = try std.fmt.allocPrint(a, "{s} to {s}", .{ try der.formatTime(a, cert.not_before), try der.formatTime(a, cert.not_after) });
        if (cert.validAt(at)) {
            s.certificate = .{ .status = .ok, .message = try std.fmt.allocPrint(a, "valid at the signing time ({s})", .{range}) };
        } else if (at < cert.not_before) {
            s.certificate = .{ .status = .failed, .message = try std.fmt.allocPrint(a, "not yet valid at the signing time ({s})", .{range}) };
        } else {
            s.certificate = .{ .status = .failed, .message = try std.fmt.allocPrint(a, "expired before the signing time ({s})", .{range}) };
        }
        if (cert.key_usage) |ku| {
            if (ku & (x509.Certificate.key_usage_digital_signature | x509.Certificate.key_usage_non_repudiation) == 0 and s.certificate.status == .ok) {
                s.certificate = .{ .status = .warning, .message = try std.fmt.allocPrint(a, "valid at the signing time ({s}), but its key usage does not include signing", .{range}) };
            }
        }
        if (c.opts.roots) |roots| {
            const tr = try x509.evaluateTrust(a, cert, pool, roots, at);
            s.trust = .{ .status = if (tr.trusted) .ok else .failed, .message = tr.message };
            s.chain = tr.chain;
        } else {
            s.trust = .{ .status = .unknown, .message = c.opts.roots_unavailable };
            s.chain = try chainNames(a, cert, pool);
        }
    }

    /// The subjects from the signer up through the signature's certificates,
    /// for the report when there are no trusted roots to check them against
    /// (a system without a root store, say).
    fn chainNames(a: Allocator, cert: *const x509.Certificate, pool: []const x509.Certificate) ![]const []const u8 {
        const chain = try x509.buildChain(a, cert, pool, null);
        const names = try a.alloc([]const u8, chain.certs.len);
        for (chain.certs, names) |*c, *n| n.* = try x509.formatName(a, c.subject);
        return names;
    }

    /// Add the certificates an incomplete chain lacks from the URLs its
    /// last certificate names (authorityInfoAccess caIssuers).
    fn fetchIssuers(c: *Ctx, o: *revocation.Online, leaf: *const x509.Certificate, pool: *std.ArrayList(x509.Certificate)) !void {
        var rounds: usize = 0;
        while (rounds < 3) : (rounds += 1) {
            const chain = try x509.buildChain(c.a, leaf, pool.items, c.opts.roots);
            if (chain.anchored) return;
            var added = false;
            for (try o.fetchIssuers(c.a, &chain.certs[chain.certs.len - 1])) |got| {
                for (pool.items) |p| {
                    if (std.mem.eql(u8, p.der, got.der)) break;
                } else {
                    try pool.append(c.a, got);
                    added = true;
                }
            }
            if (!added) return;
        }
    }

    /// The revocation status of the signer's chain at the signature's
    /// time: a verified time stamp's (its own, or a later document time
    /// stamp's), else the time the signer claims.
    fn checkRevocation(c: *Ctx, s: *Signature, p: *const Pending, sigs: []const Signature) !void {
        const a = c.a;
        var at: ?i64 = null;
        var source: []const u8 = "";
        var trusted = false;
        // A time stamp's time is trusted when it verifies and its
        // authority is trusted (a signature time stamp's check covers
        // that when there are trusted roots).
        if (s.document_timestamp) {
            if (s.integrity.status == .ok) if (s.signing_time) |t| {
                at = t;
                source = "the time stamp's own time";
                trusted = s.trust.status == .ok;
            };
        } else if (s.timestamp) |ts| if (ts.check.status == .ok and c.opts.roots != null) {
            at = ts.time;
            source = "signature time stamp";
            trusted = true;
        };
        if (at == null and !s.document_timestamp) {
            for (sigs, 0..) |o, i| {
                if (i == p.index or !o.signed or !o.document_timestamp or o.integrity.status != .ok or o.coverage.check.status == .failed or o.trust.status != .ok) continue;
                if (o.coverage.signed_bytes <= s.coverage.signed_bytes) continue;
                const t = o.signing_time orelse continue;
                if (at == null or t < at.?) {
                    at = t;
                    source = "document time stamp";
                    trusted = true;
                }
            }
        }
        // A time stamp that verifies, from an authority that is not
        // trusted, still beats the signer's claim.
        if (at == null) if (s.timestamp) |ts| if (ts.check.status == .ok or ts.check.status == .warning) {
            at = ts.time;
            source = "signature time stamp from an untrusted authority";
        };
        if (at == null) if (s.signing_time) |t| {
            at = t;
            source = s.signing_time_source orelse "claimed by the signer";
        };
        if (at == null) if (c.opts.now) |t| {
            at = t;
            source = "the current time: the signature states none";
        };
        const t = at orelse {
            s.revocation.check = .{ .status = .unknown, .message = "not checked: the signature states no signing time" };
            return;
        };
        s.revocation.time = t;
        s.revocation.time_source = source;
        s.revocation.time_trusted = trusted;

        const chain = try x509.buildChain(a, &p.cert, p.pool, c.opts.roots);
        var material = p.material;
        try material.merge(a, &c.dss);
        var checker: revocation.Checker = .{ .a = a, .material = &material, .online = c.opts.online, .ops_left = &c.ops_left, .verified = &c.verified };
        var verdicts: std.ArrayList(revocation.Verdict) = .empty;
        const n = if (chain.anchored) chain.certs.len - 1 else chain.certs.len;
        for (chain.certs[0..n], 0..) |*cert, i| {
            const issuer: ?*const x509.Certificate = if (i + 1 < chain.certs.len) &chain.certs[i + 1] else null;
            var v = try checker.check(cert, issuer, t);
            // Names may point into the document, which the caller may
            // close before using the report.
            v.subject = try a.dupe(u8, v.subject);
            v.name = try a.dupe(u8, v.name);
            try verdicts.append(a, v);
        }
        s.revocation.certificates = verdicts.items;
        s.revocation.check = try revocationSummary(a, &s.revocation, c.opts.online != null);
        s.revocation.revoked = s.revocation.check.status == .failed;
    }

    /// A signature time stamp (unsigned attribute) over `signature`.
    fn timeStamp(c: *Ctx, token: []const u8, signature: []const u8) !TimeStampInfo {
        const a = c.a;
        const ts = cms.parseTimeStamp(a, token) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .time = 0, .authority = null, .check = .{ .status = .failed, .message = "malformed time-stamp token" } },
        };
        var info: TimeStampInfo = .{ .time = ts.time, .authority = null, .check = .{} };
        if (ts.result.cert) |cert| info.authority = try a.dupe(u8, try x509.displayName(a, cert.subject));
        if (!ts.result.ok()) {
            info.check = .{ .status = .failed, .message = ts.result.problem orelse "the time stamp's signature does not verify" };
        } else if (!cms.timeStampCovers(&ts, &.{signature})) {
            info.check = .{ .status = .failed, .message = "the time stamp is for a different signature" };
        } else {
            info.check = .{ .status = .ok, .message = "the time stamp verifies" };
            if (c.opts.roots) |roots| if (ts.result.cert) |cert| {
                const tr = try x509.evaluateTrust(a, cert, ts.sd.certificates, roots, ts.time);
                if (!tr.trusted) info.check = .{ .status = .warning, .message = try std.fmt.allocPrint(a, "the time stamp verifies, but its authority is not trusted: {s}", .{tr.message}) };
            };
        }
        return info;
    }

    const Later = struct { updates: usize, changes: []const []const u8, nums: []const u32 = &.{} };

    /// Incremental updates whose cross-reference sections start at or after
    /// file offset `end`, and a summary of the objects they define.
    fn laterChanges(c: *Ctx, end: u64) !Later {
        const a = c.a;
        const doc = c.doc;
        if (c.sections == null) c.sections = try xrefSections(doc, a);
        const prefix = c.file.len -| doc.data.len;
        var nums: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        var updates: usize = 0;
        for (c.sections.?) |sec| {
            if (sec.offset + prefix < end) continue;
            updates += 1;
            for (sec.nums) |n| try nums.put(a, n, {});
        }
        if (updates == 0) return .{ .updates = 0, .changes = &.{} };
        if (nums.count() > 100_000) return .{ .updates = updates, .changes = &.{try std.fmt.allocPrint(a, "{d} objects", .{nums.count()})}, .nums = nums.keys() };

        const info: ?Ref = if (doc.trailer.get("Info")) |iv| iv.asRef() else null;
        const Group = struct { label: []const u8, count: usize = 0, names: std.ArrayList([]const u8) = .empty };
        var groups: std.ArrayList(Group) = .empty;
        for (nums.keys()) |n| {
            const o = try doc.get(.{ .num = n });
            const cls = if (info != null and info.?.num == n) Class{ .label = "document information" } else try classify(doc, a, o);
            const label = cls.label orelse continue;
            const g = for (groups.items) |*g| {
                if (std.mem.eql(u8, g.label, label)) break g;
            } else blk: {
                try groups.append(a, .{ .label = label });
                break :blk &groups.items[groups.items.len - 1];
            };
            g.count += 1;
            if (cls.name) |nm| if (g.names.items.len < 5) try g.names.append(a, nm);
        }
        var out: std.ArrayList([]const u8) = .empty;
        for (groups.items) |g| {
            if (g.names.items.len > 0) {
                try out.append(a, try std.fmt.allocPrint(a, "{d} {s} ({s})", .{ g.count, g.label, try std.mem.join(a, ", ", g.names.items) }));
            } else {
                try out.append(a, try std.fmt.allocPrint(a, "{d} {s}", .{ g.count, g.label }));
            }
        }
        return .{ .updates = updates, .changes = out.items, .nums = nums.keys() };
    }

    /// Compare the revision a signature signed (the file's first `end`
    /// bytes) with the document, and judge the changes against the
    /// signature's certification and field lock.
    fn checkModifications(c: *Ctx, s: *Signature, v: *const Dict, end: u64, later: Later) !void {
        const a = c.a;
        const m = &s.modifications;
        m.lock = mdp.lockOf(c.doc, a, c.field, v) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        const lock_p: ?i64 = if (m.lock) |l| l.p else null;
        m.permitted = if (s.certification orelse lock_p) |p| mdp.Level.permittedBy(p) else null;
        const what: []const u8 = if (s.certification != null) "the certification" else "this signature's field lock";
        if (later.updates == 0) {
            if (m.permitted != null or m.lock != null) m.check = .{ .status = .ok, .message = "no changes since signing" };
            return;
        }
        if (s.document_timestamp and m.permitted == null) return;
        if (c.analyses_left == 0) {
            m.check = .{ .status = .unknown, .message = "not analysed: the document has too many signed revisions" };
            return;
        }
        c.analyses_left -= 1;
        const result = c.compare(end, later.nums, m.lock) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                m.check = .{ .status = .unknown, .message = try std.fmt.allocPrint(a, "the signed revision cannot be compared with the document ({s})", .{@errorName(err)}) };
                return;
            },
        };
        m.changes = result.changes;
        m.level = result.level();
        m.locked_fields = result.locked;
        var all: std.ArrayList([]const u8) = .empty;
        for (result.changes) |ch| try all.append(a, try ch.describe(a));
        if (m.permitted) |p| m.not_permitted = try result.beyond(a, p);

        var problems: std.ArrayList([]const u8) = .empty;
        if (m.not_permitted.len > 0) {
            try problems.append(a, try std.fmt.allocPrint(a, "the document was modified in a way {s} does not permit (it allows {s}): {s}", .{
                what, m.permitted.?.text(), try listText(a, m.not_permitted),
            }));
        }
        if (m.locked_fields.len > 0) {
            try problems.append(a, try std.fmt.allocPrint(a, "{s} locked by this signature changed: {s}", .{
                if (m.locked_fields.len == 1) "a field" else "fields", try listText(a, m.locked_fields),
            }));
        }
        if (problems.items.len > 0) {
            m.check = .{ .status = .failed, .message = try std.mem.join(a, "; ", problems.items) };
        } else if (m.level == .none) {
            m.check = .{ .status = .ok, .message = "the later updates change nothing that is shown" };
        } else if (m.level == .lta) {
            m.check = .{ .status = .ok, .message = try std.fmt.allocPrint(a, "since signing, only validation data, time stamps or metadata were added, which every signature permits: {s}", .{try listText(a, all.items)}) };
        } else if (m.permitted) |p| {
            m.check = .{ .status = .ok, .message = try std.fmt.allocPrint(a, "changed since signing in ways {s} permits ({s}): {s}", .{ what, p.text(), try listText(a, all.items) }) };
        } else if (m.level == .other) {
            m.check = .{ .status = .warning, .message = try std.fmt.allocPrint(a, "changed since signing beyond form filling, signing and comments: {s}", .{try listText(a, try result.beyond(a, .annotations))}) };
        } else {
            m.check = .{ .status = .ok, .message = try std.fmt.allocPrint(a, "changed since signing: {s}", .{try listText(a, all.items)}) };
        }
    }

    fn compare(c: *Ctx, end: u64, nums: []const u32, lock: ?mdp.Lock) !mdp.Result {
        const prefix = c.file.len -| c.doc.data.len;
        if (end <= prefix) return error.NotAPdf;
        const old = try Document.open(c.a, c.file[0..end], .{ .borrow = true, .security = c.doc.security });
        defer old.deinit();
        return mdp.analyze(c.a, old, c.doc, nums, lock);
    }
};

/// Up to eight items, then how many more.
fn listText(a: Allocator, items: []const []const u8) ![]const u8 {
    if (items.len <= 8) return std.mem.join(a, "; ", items);
    return std.fmt.allocPrint(a, "{s}; and {d} more", .{ try std.mem.join(a, "; ", items[0..8]), items.len - 8 });
}

/// The summary verdict over the per-certificate ones.
fn revocationSummary(a: Allocator, r: *const Revocation, online: bool) !Check {
    const t = r.time.?;
    const when = try std.fmt.allocPrint(a, "{s} ({s}{s})", .{
        try der.formatTime(a, t),
        r.time_source orelse "?",
        if (r.time_trusted) "" else "; not trusted",
    });
    if (r.certificates.len == 0) return .{ .status = .ok, .message = "nothing to check: the signer's certificate is itself a trust anchor" };
    // The gravest revocation: before the time, then after a claimed
    // time, then after a time-stamped one.
    var worst: ?revocation.Verdict = null;
    var good: usize = 0;
    var unchecked: usize = 0;
    for (r.certificates) |v| switch (v.state) {
        .revoked => {
            if (worst == null or (v.revoked_at orelse t) < (worst.?.revoked_at orelse t)) worst = v;
        },
        .good => good += 1,
        .not_checked => unchecked += 1,
        .unknown => {},
    };
    if (worst) |v| {
        const rt = v.revoked_at orelse t;
        const what = try std.fmt.allocPrint(a, "'{s}' was revoked on {s} ({s})", .{ v.name, try der.formatTime(a, rt), if (v.reason) |re| re.text() else "no reason given" });
        if (rt <= t) return .{ .status = .failed, .message = try std.fmt.allocPrint(a, "{s}, before the signing time, {s}", .{ what, when }) };
        if (r.time_trusted) return .{ .status = .ok, .message = try std.fmt.allocPrint(a, "{s}, after the time-stamped signing time, {s}: the signature stays valid", .{ what, when }) };
        return .{ .status = .warning, .message = try std.fmt.allocPrint(a, "{s}, after the signing time, {s}; as that time is not trusted, the signature may have been made after the revocation", .{ what, when }) };
    }
    if (good == r.certificates.len) return .{ .status = .ok, .message = try std.fmt.allocPrint(a, "not revoked at {s}", .{when}) };
    if (unchecked == r.certificates.len) return .{ .status = .unknown, .message = if (online) "not checked (no revocation data in the document or from the CAs)" else "not checked (no revocation data; use --online)" };
    return .{ .status = .unknown, .message = try std.fmt.allocPrint(a, "no answer for {d} of {d} certificate(s) at {s}", .{ r.certificates.len - good, r.certificates.len, when }) };
}

/// One certificate's verdict, for the text report.
fn verdictText(a: Allocator, v: revocation.Verdict) ![]const u8 {
    return switch (v.state) {
        .good => std.fmt.allocPrint(a, "good ({s}, {s}, at {s}){s}{s}", .{
            v.method.?.text(),                 v.origin.?.text(),
            try der.formatTime(a, v.issued.?), if (v.note != null) "; " else "",
            v.note orelse "",
        }),
        .revoked => std.fmt.allocPrint(a, "revoked on {s} ({s}; {s}, {s})", .{
            try der.formatTime(a, v.revoked_at.?), if (v.reason) |r| r.text() else "no reason given",
            v.method.?.text(),                     v.origin.?.text(),
        }),
        .unknown => std.fmt.allocPrint(a, "unknown: {s}", .{v.note orelse "no answer"}),
        .not_checked => std.fmt.allocPrint(a, "not checked ({s})", .{v.note orelse "no revocation data"}),
    };
}

/// A copy in `a`: the report must not point into the document, which the
/// caller may close before using it.
fn dupe(a: Allocator, s: ?[]const u8) !?[]const u8 {
    return if (s) |v| try a.dupe(u8, v) else null;
}

/// Whether the hex string between `start` and `end` in `file` holds
/// exactly `contents`. Compared in place: the gap can be far larger than
/// `contents`, and is checked once per signature.
fn gapIsContents(file: []const u8, start: usize, end: usize, contents: []const u8) bool {
    if (end <= start + 1 or end > file.len or file[start] != '<' or file[end - 1] != '>') return false;
    const body = file[start + 1 .. end - 1];
    if (body.len > 0 and body[0] == '<') return false; // a dictionary
    var n: usize = 0;
    var hi: ?u8 = null;
    for (body) |ch| {
        const v: u8 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            '>' => return false, // the string ends inside the gap
            else => continue,
        };
        if (hi) |h| {
            if (n == contents.len or contents[n] != (h << 4) | v) return false;
            n += 1;
            hi = null;
        } else hi = v;
    }
    if (hi) |h| {
        if (n == contents.len or contents[n] != h << 4) return false;
        n += 1;
    }
    return n == contents.len;
}

test gapIsContents {
    const file = "ab<0A1b 2>cd<<>><1>";
    try std.testing.expect(gapIsContents(file, 2, 10, "\x0a\x1b\x20"));
    try std.testing.expect(!gapIsContents(file, 2, 10, "\x0a\x1b"));
    try std.testing.expect(!gapIsContents(file, 2, 10, "\x0a\x1b\x20\x00"));
    try std.testing.expect(!gapIsContents(file, 12, 16, ""));
    try std.testing.expect(gapIsContents(file, 16, 19, "\x10"));
    try std.testing.expect(!gapIsContents(file, 2, 19, "\x0a\x1b\x20"));
}

/// The data ends with "%%EOF" and an optional end-of-line.
fn endsRevision(data: []const u8) bool {
    const t = std.mem.trimEnd(u8, data, "\r\n");
    return std.mem.endsWith(u8, t, "%%EOF");
}

/// DocMDP /P of a certification signature.
pub fn docMdp(doc: *Document, v: *const Dict) !?i64 {
    const refs = (try doc.getArray(v, "Reference")) orelse return null;
    for (refs.items) |r| {
        const rd = (try doc.resolveDict(r)) orelse continue;
        const tm = (try doc.getName(rd, "TransformMethod")) orelse continue;
        if (!std.mem.eql(u8, tm, "DocMDP")) continue;
        const params = (try doc.getDict(rd, "TransformParams")) orelse return 2;
        return (try doc.getInt(params, "P")) orelse 2;
    }
    return null;
}

const Class = struct { label: ?[]const u8, name: ?[]const u8 = null };

/// What kind of object a later update wrote, for the coverage summary.
fn classify(doc: *Document, a: Allocator, o: Object) !Class {
    const d = o.asDict() orelse return .{ .label = "other object" };
    if (d.isType("XRef") or d.isType("ObjStm")) return .{ .label = null };
    if (d.isType("DocTimeStamp")) return .{ .label = "document time stamp" };
    if (d.isType("Sig") or d.contains("ByteRange")) return .{ .label = "signature value" };
    if (d.isType("DSS") or d.contains("VRI")) return .{ .label = "validation data (DSS)" };
    if (d.isType("Catalog")) return .{ .label = "document catalog" };
    if (d.isType("Pages")) return .{ .label = "page tree node" };
    if (d.isType("Page")) return .{ .label = "page" };
    if (d.contains("Fields")) return .{ .label = "form dictionary" };
    const sub = d.getName("Subtype");
    if (sub != null and std.mem.eql(u8, sub.?, "Widget") or d.contains("FT")) {
        var ft: ?[]const u8 = null;
        var cur: ?*const Dict = d;
        var depth: usize = 0;
        var name: std.ArrayList([]const u8) = .empty;
        while (cur) |cd| : (depth += 1) {
            if (depth > 32) break;
            if (ft == null) ft = try doc.getName(cd, "FT");
            if (try doc.getString(cd, "T")) |t| try name.insert(a, 0, try forms.decodeText(a, t));
            cur = try doc.getDict(cd, "Parent");
        }
        const full = try std.mem.join(a, ".", name.items);
        const is_sig = if (ft) |f| std.mem.eql(u8, f, "Sig") else false;
        return .{ .label = if (is_sig) "signature field" else "form field", .name = if (full.len > 0) full else null };
    }
    if (sub) |st| {
        if (d.isType("Annot") or d.contains("Rect")) return .{ .label = "annotation" };
        if (std.mem.eql(u8, st, "Form")) return .{ .label = "form XObject" };
        if (std.mem.eql(u8, st, "Image")) return .{ .label = "image" };
    }
    if (d.isType("Font") or d.isType("FontDescriptor")) return .{ .label = "font" };
    if (o == .stream) return .{ .label = if (d.contains("BBox")) "form XObject" else "stream (content or data)" };
    return .{ .label = "other object" };
}

const Section = struct { offset: usize, nums: []const u32 };

/// The cross-reference sections of the file, newest first, with the
/// objects each one marks in use.
fn xrefSections(doc: *Document, a: Allocator) ![]Section {
    var out: std.ArrayList(Section) = .empty;
    var off = doc.startXref() orelse return out.items;
    var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
    while (off < doc.data.len and out.items.len < 4096) {
        if ((try visited.getOrPut(a, off)).found_existing) break;
        var nums: std.ArrayList(u32) = .empty;
        const trailer = (readSection(doc, a, @intCast(off), &nums) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        }) orelse break;
        if (trailer.getInt("XRefStm")) |xs| if (xs > 0 and xs < doc.data.len) {
            _ = readSection(doc, a, @intCast(xs), &nums) catch |err| if (err == error.OutOfMemory) return err;
        };
        try out.append(a, .{ .offset = @intCast(off), .nums = nums.items });
        const prev = trailer.getInt("Prev") orelse break;
        if (prev < 0) break;
        off = @intCast(prev);
    }
    return out.items;
}

/// Parse one table or stream section; append in-use object numbers.
fn readSection(doc: *Document, a: Allocator, off: usize, nums: *std.ArrayList(u32)) !?*Dict {
    var p = parser_mod.Parser.initAt(a, doc.data, off);
    p.lex.skipWhitespace();
    if (std.mem.startsWith(u8, doc.data[p.lex.pos..], "xref")) {
        p.lex.pos += 4;
        while (true) {
            const t = try p.lex.next();
            switch (t) {
                .keyword => |k| {
                    if (!std.mem.eql(u8, k, "trailer")) return null;
                    return (try p.parseObject()).asDict();
                },
                .integer => |start| {
                    const ct = try p.lex.next();
                    if (ct != .integer or start < 0 or ct.integer < 0) return null;
                    var k: i64 = 0;
                    while (k < ct.integer) : (k += 1) {
                        const o = try p.lex.next();
                        _ = try p.lex.next();
                        const ty = try p.lex.next();
                        if (o != .integer or ty != .keyword) return null;
                        if (ty.keyword[0] == 'n' and start +| k <= std.math.maxInt(u32)) try nums.append(a, @intCast(start + k));
                    }
                },
                else => return null,
            }
        }
    }
    const io = try p.parseIndirect();
    const s = io.object.asStream() orelse return null;
    const d = s.dict;
    const data = try doc.decodeStream(s);
    const w_arr = d.get("W") orelse return null;
    const wa = w_arr.asArray() orelse return null;
    if (wa.items.len < 3) return null;
    var w: [3]usize = undefined;
    for (0..3) |i| w[i] = @intCast(std.math.clamp(wa.items[i].asInt() orelse 0, 0, 8));
    const row = w[0] + w[1] + w[2];
    if (row == 0) return null;
    var index: std.ArrayList(i64) = .empty;
    if (d.get("Index")) |iv| if (iv.asArray()) |ia| for (ia.items) |item| try index.append(a, item.asInt() orelse 0);
    if (index.items.len < 2) {
        index.clearRetainingCapacity();
        try index.appendSlice(a, &.{ 0, d.getInt("Size") orelse 0 });
    }
    var pos: usize = 0;
    var pair: usize = 0;
    while (pair + 1 < index.items.len) : (pair += 2) {
        var k: i64 = 0;
        while (k < index.items[pair + 1]) : (k += 1) {
            if (pos + row > data.len) return d;
            var typ: u64 = 1;
            if (w[0] > 0) {
                typ = 0;
                for (data[pos .. pos + w[0]]) |b| typ = (typ << 8) | b;
            }
            pos += row;
            const num = index.items[pair] +| k;
            if (typ != 0 and num >= 0 and num <= std.math.maxInt(u32)) try nums.append(a, @intCast(num));
        }
    }
    return d;
}

/// Unix time of a PDF date ("D:YYYYMMDDHHmmSSOHH'mm"), null if malformed.
pub fn parsePdfDate(s_in: []const u8) ?i64 {
    var s = s_in;
    if (std.mem.startsWith(u8, s, "D:")) s = s[2..];
    if (s.len < 4) return null;
    const num = struct {
        fn f(t: []const u8, i: usize, n: usize, default: i64) ?i64 {
            if (i + n > t.len) return default;
            return std.fmt.parseInt(i64, t[i .. i + n], 10) catch null;
        }
    }.f;
    const year = num(s, 0, 4, 0) orelse return null;
    const month = num(s, 4, 2, 1) orelse return null;
    const day = num(s, 6, 2, 1) orelse return null;
    const hour = num(s, 8, 2, 0) orelse return null;
    const minute = num(s, 10, 2, 0) orelse return null;
    const second = num(s, 12, 2, 0) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return null;
    var offset: i64 = 0;
    if (s.len > 14 and (s[14] == '+' or s[14] == '-')) {
        const oh = num(s, 15, 2, 0) orelse return null;
        const om = num(s, if (s.len > 17 and s[17] == '\'') 18 else 17, 2, 0) orelse 0;
        offset = (oh * 3600 + om * 60) * @as(i64, if (s[14] == '-') -1 else 1);
    }
    return der.unixTime(year, @intCast(month), @intCast(day), hour, minute, second) - offset;
}

// Output

/// Human-readable report.
pub fn writeText(w: *Writer, a: Allocator, sigs: []const Signature) !void {
    if (sigs.len == 0) {
        try w.writeAll("No signature fields.\n");
        return;
    }
    var signed: usize = 0;
    var broken: usize = 0;
    var not_permitted: usize = 0;
    var revoked: usize = 0;
    for (sigs, 0..) |s, i| {
        if (i > 0) try w.writeByte('\n');
        try w.print("Signature field: {f}", .{safe(s.field)});
        if (s.page) |p| try w.print(" (page {d}{s})", .{ p + 1, if (s.visible) "" else ", invisible" });
        try w.writeByte('\n');
        if (!s.signed) {
            try w.writeAll("  Signed:       no\n");
            continue;
        }
        signed += 1;
        if (s.broken()) broken += 1;
        if (!s.broken() and s.notPermitted()) not_permitted += 1;
        if (s.revocation.revoked) revoked += 1;
        try w.print("  Signed:       {s}\n", .{if (s.document_timestamp) "yes (document time stamp)" else "yes"});
        if (s.signer) |sg| {
            const who = sg.common_name orelse sg.subject;
            if (sg.organization) |o| try w.print("  Signer:       {f} ({f})\n", .{ safe(who), safe(o) }) else try w.print("  Signer:       {f}\n", .{safe(who)});
            try w.print("  Issuer:       {f}\n", .{safe(sg.issuer)});
        }
        if (s.signing_time) |t| try w.print("  Signing time: {s} ({s})\n", .{ try der.formatTime(a, t), s.signing_time_source orelse "?" });
        if (s.timestamp) |ts| try w.print("  Time stamp:   {s} by {f}: {f}\n", .{ try der.formatTime(a, ts.time), safe(ts.authority orelse "unknown authority"), safe(ts.check.message) });
        if (s.name) |n| try w.print("  Name:         {f}\n", .{safe(n)});
        if (s.reason) |r| try w.print("  Reason:       {f}\n", .{safe(r)});
        if (s.location) |l| try w.print("  Location:     {f}\n", .{safe(l)});
        if (s.contact) |c| try w.print("  Contact:      {f}\n", .{safe(c)});
        try w.print("  SubFilter:    {f}\n", .{safe(s.sub_filter orelse "(none)")});
        if (s.digest_algorithm != null or s.signature_algorithm != null) {
            try w.print("  Algorithms:   {f}, {f}\n", .{ safe(s.digest_algorithm orelse "?"), safe(s.signature_algorithm orelse "?") });
        }
        if (s.certification) |p| try w.print("  Certifies:    {s}\n", .{switch (p) {
            1 => "no changes allowed",
            3 => "form filling, signing and annotations allowed",
            else => "form filling and signing allowed",
        }});
        try verdict(w, "Integrity", s.integrity);
        try verdict(w, "Coverage", s.coverage.check);
        if (s.coverage.later_changes.len > 0) try w.print("                later changes: {f}\n", .{safe(try std.mem.join(a, "; ", s.coverage.later_changes))});
        if (s.modifications.lock) |l| try w.print("  Locks:        {f}\n", .{safe(try lockText(a, l))});
        if (s.modifications.check.message.len > 0) try verdict(w, "Changes", s.modifications.check);
        try verdict(w, "Certificate", s.certificate);
        try verdict(w, "Trust", s.trust);
        try w.print("  LTV data:     {s}\n", .{ltvText(s.ltv)});
        if (s.revocation.check.message.len > 0) {
            try verdict(w, "Revocation", s.revocation.check);
            // One line per certificate once there is any data.
            const any = for (s.revocation.certificates) |v| {
                if (v.state != .not_checked) break true;
            } else false;
            if (any) for (s.revocation.certificates) |v| {
                try w.print("                {f}: {f}\n", .{ safe(v.name), safe(try verdictText(a, v)) });
            };
        }
    }
    try w.print("\n{d} signature field(s), {d} signed, {d} broken", .{ sigs.len, signed, broken });
    if (not_permitted > 0) try w.print(", {d} invalidated by changes made after signing", .{not_permitted});
    if (revoked > 0) try w.print(", {d} with a certificate revoked before signing", .{revoked});
    try w.writeByte('\n');
}

fn lockText(a: Allocator, l: mdp.Lock) ![]const u8 {
    const fields = try std.mem.join(a, ", ", l.fields);
    const what = switch (l.action) {
        .all => try a.dupe(u8, "every form field"),
        .include => if (l.fields.len > 0) try std.fmt.allocPrint(a, "the fields {s}", .{fields}) else try a.dupe(u8, "no fields"),
        .exclude => if (l.fields.len > 0) try std.fmt.allocPrint(a, "every form field except {s}", .{fields}) else try a.dupe(u8, "every form field"),
    };
    if (l.p) |p| return std.fmt.allocPrint(a, "{s}; then {s} allowed", .{ what, mdp.Level.permittedBy(p).text() });
    return what;
}

fn ltvText(l: Ltv) []const u8 {
    if (!l.dss) return "none (the document has no DSS)";
    return if (l.vri) "DSS, with a VRI entry for this signature" else "DSS, without a VRI entry for this signature";
}

fn verdict(w: *Writer, label: []const u8, c: Check) !void {
    try w.print("  {s}:", .{label});
    try w.splatByteAll(' ', 13 - label.len);
    try w.print("{s} - {f}\n", .{ @tagName(c.status), safe(c.message) });
}

/// A string from the document or its certificates, for a terminal:
/// control characters (which could move the cursor or fake lines of the
/// report) and bidirectional overrides are shown as '?'.
pub fn safe(s: []const u8) Safe {
    return .{ .s = s };
}

pub const Safe = struct {
    s: []const u8,

    pub fn format(v: Safe, w: *Writer) Writer.Error!void {
        const s = v.s;
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            const n: usize = if (c < 0x20 or c == 0x7F)
                1
            else if (c == 0xC2 and i + 1 < s.len and s[i + 1] >= 0x80 and s[i + 1] <= 0x9F)
                2 // C1 controls
            else if (c == 0xE2 and i + 2 < s.len and ((s[i + 1] == 0x80 and s[i + 2] >= 0xA8 and s[i + 2] <= 0xAE) or
                (s[i + 1] == 0x81 and s[i + 2] >= 0xA6 and s[i + 2] <= 0xA9)))
                3 // line/paragraph separators, embeddings, overrides, isolates
            else
                0;
            if (n > 0) {
                try w.writeByte('?');
                i += n;
            } else {
                try w.writeByte(c);
                i += 1;
            }
        }
    }
};

test safe {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try w.print("{f}", .{safe("ok\n  Integrity:    ok\x1b[2K \u{202E}x\u{85}é")});
    try std.testing.expectEqualStrings("ok?  Integrity:    ok?[2K ?x?é", w.buffered());
}

/// The report as JSON: {"signatures": [...]}, with a "note" when one is
/// given. Times are ISO 8601 (UTC), pages zero-based.
pub fn writeJson(jw: *std.json.Stringify, a: Allocator, sigs: []const Signature, note: ?[]const u8) !void {
    try jw.beginObject();
    if (note) |n| {
        try jw.objectField("note");
        try jw.write(n);
    }
    try jw.objectField("signatures");
    try jw.beginArray();
    for (sigs) |s| {
        try jw.beginObject();
        try jw.objectField("field");
        try jw.write(s.field);
        try jw.objectField("page");
        try jw.write(s.page);
        try jw.objectField("visible");
        try jw.write(s.visible);
        try jw.objectField("signed");
        try jw.write(s.signed);
        if (s.signed) {
            try jw.objectField("broken");
            try jw.write(s.broken());
            try jw.objectField("revoked");
            try jw.write(s.revocation.revoked);
            try jw.objectField("documentTimestamp");
            try jw.write(s.document_timestamp);
            try jw.objectField("filter");
            try jw.write(s.filter);
            try jw.objectField("subFilter");
            try jw.write(s.sub_filter);
            try jw.objectField("signer");
            if (s.signer) |sg| {
                try jw.beginObject();
                try jw.objectField("commonName");
                try jw.write(sg.common_name);
                try jw.objectField("organization");
                try jw.write(sg.organization);
                try jw.objectField("subject");
                try jw.write(sg.subject);
                try jw.objectField("issuer");
                try jw.write(sg.issuer);
                try jw.objectField("serial");
                try jw.write(sg.serial);
                try jw.objectField("notBefore");
                try jw.write(try isoTime(a, sg.not_before));
                try jw.objectField("notAfter");
                try jw.write(try isoTime(a, sg.not_after));
                try jw.endObject();
            } else try jw.write(null);
            try jw.objectField("signingTime");
            try jw.write(if (s.signing_time) |t| try isoTime(a, t) else null);
            try jw.objectField("signingTimeSource");
            try jw.write(s.signing_time_source);
            try jw.objectField("timestamp");
            if (s.timestamp) |ts| {
                try jw.write(.{ .time = try isoTime(a, ts.time), .authority = ts.authority, .status = ts.check.status, .message = ts.check.message });
            } else try jw.write(null);
            inline for (.{ "name", "reason", "location", "contact" }) |k| {
                try jw.objectField(k);
                try jw.write(@field(s, k));
            }
            try jw.objectField("digestAlgorithm");
            try jw.write(s.digest_algorithm);
            try jw.objectField("signatureAlgorithm");
            try jw.write(s.signature_algorithm);
            try jw.objectField("certification");
            try jw.write(s.certification);
            try jw.objectField("integrity");
            try jw.write(s.integrity);
            try jw.objectField("coverage");
            try jw.write(.{
                .status = s.coverage.check.status,
                .message = s.coverage.check.message,
                .wholeFile = s.coverage.whole_file,
                .signedBytes = s.coverage.signed_bytes,
                .fileBytes = s.coverage.file_bytes,
                .laterUpdates = s.coverage.later_updates,
                .laterChanges = s.coverage.later_changes,
            });
            try jw.objectField("modifications");
            try writeModificationsJson(jw, &s.modifications);
            try jw.objectField("certificate");
            try jw.write(s.certificate);
            try jw.objectField("trust");
            try jw.write(.{ .status = s.trust.status, .message = s.trust.message, .chain = s.chain });
            try jw.objectField("revocation");
            try writeRevocationJson(jw, a, &s.revocation);
            try jw.objectField("ltv");
            try jw.write(s.ltv);
        }
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
}

fn writeModificationsJson(jw: *std.json.Stringify, m: *const Modifications) !void {
    try jw.beginObject();
    try jw.objectField("status");
    try jw.write(if (m.check.message.len > 0) m.check.status else Status.ok);
    try jw.objectField("message");
    try jw.write(m.check.message);
    try jw.objectField("level");
    try jw.write(m.level.name());
    try jw.objectField("permitted");
    try jw.write(if (m.permitted) |p| p.name() else null);
    try jw.objectField("changes");
    try jw.beginArray();
    for (m.changes) |c| try jw.write(.{ .level = c.level.name(), .change = c.text, .count = c.count });
    try jw.endArray();
    try jw.objectField("notPermitted");
    try jw.write(m.not_permitted);
    try jw.objectField("lockedFieldsChanged");
    try jw.write(m.locked_fields);
    try jw.objectField("lock");
    if (m.lock) |l| {
        try jw.write(.{ .action = @tagName(l.action), .fields = l.fields, .p = l.p });
    } else try jw.write(null);
    try jw.endObject();
}

fn writeRevocationJson(jw: *std.json.Stringify, a: Allocator, r: *const Revocation) !void {
    try jw.beginObject();
    try jw.objectField("status");
    try jw.write(if (r.check.message.len > 0) r.check.status else Status.unknown);
    try jw.objectField("message");
    try jw.write(if (r.check.message.len > 0) r.check.message else "not checked: no signer certificate");
    try jw.objectField("time");
    try jw.write(if (r.time) |t| try isoTime(a, t) else null);
    try jw.objectField("timeSource");
    try jw.write(r.time_source);
    try jw.objectField("timeTrusted");
    try jw.write(r.time_trusted);
    try jw.objectField("certificates");
    try jw.beginArray();
    for (r.certificates) |v| {
        try jw.beginObject();
        try jw.objectField("subject");
        try jw.write(v.subject);
        try jw.objectField("name");
        try jw.write(v.name);
        try jw.objectField("status");
        try jw.write(switch (v.state) {
            .good => "good",
            .revoked => "revoked",
            .unknown => "unknown",
            .not_checked => "notChecked",
        });
        try jw.objectField("method");
        try jw.write(if (v.method) |m| m.text() else null);
        try jw.objectField("source");
        try jw.write(if (v.origin) |o| @tagName(o) else null);
        try jw.objectField("issued");
        try jw.write(if (v.issued) |t| try isoTime(a, t) else null);
        try jw.objectField("revokedAt");
        try jw.write(if (v.revoked_at) |t| try isoTime(a, t) else null);
        try jw.objectField("reason");
        try jw.write(if (v.reason) |re| re.text() else null);
        try jw.objectField("note");
        try jw.write(v.note);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
}

fn isoTime(a: Allocator, t: i64) ![]const u8 {
    const s = try der.formatTime(a, t); // "YYYY-MM-DD HH:MM:SS UTC"
    return std.fmt.allocPrint(a, "{s}T{s}Z", .{ s[0..10], s[11..19] });
}

test "xref sections numbered near the i64 limit" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const head = "%PDF-1.5\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n2 0 obj << /Type /Pages /Kids [] /Count 0 >> endobj\n";
    const stream = head ++
        "3 0 obj << /Type /XRef /W [1 1 1] /Index [9223372036854775807 2 0 3] /Size 3 /Root 1 0 R /Length 15 >>\nstream\n" ++
        "\x01\x00\x00\x01\x00\x00\x00\x00\x00\x01\x09\x00\x01\x3a\x00\nendstream endobj\nstartxref\n110\n%%EOF\n";
    const table = head ++ "xref\n9223372036854775807 2\n0000000009 00000 n \n0000000009 00000 n \n0 3\n" ++
        "0000000000 65535 f \n0000000009 00000 n \n0000000058 00000 n \ntrailer << /Size 3 /Root 1 0 R >>\nstartxref\n110\n%%EOF\n";
    for ([_][]const u8{ stream, table }) |bytes| {
        const doc = try Document.open(gpa, bytes, .{});
        defer doc.deinit();
        const secs = try xrefSections(doc, arena.allocator());
        try std.testing.expectEqual(@as(usize, 1), secs.len);
        try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, secs[0].nums);
    }
}

test "fields sharing signature dictionaries, /Contents and kids" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "%PDF-1.7\n1 0 obj << /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [10 0 R 11 0 R 12 0 R 13 0 R 14 0 R 15 0 R " ++
        "20 0 R 21 0 R 22 0 R 23 0 R 24 0 R 25 0 R] >> >> endobj\n2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 9 9] /Annots [8 0 R] >> endobj\n" ++
        "7 0 obj [8 0 R] endobj\n8 0 obj << /Subtype /Widget /Rect [0 0 9 9] >> endobj\n4 0 obj <");
    try b.appendNTimes(a, '0', 600_000); // 300 KB of /Contents
    try b.appendSlice(a, "> endobj\n5 0 obj << /Type /Sig /SubFilter /adbe.pkcs7.detached /Contents 4 0 R /ByteRange [0 1 2 3] >> endobj\n");
    for (0..6) |i| try b.print(a, "{d} 0 obj << /FT /Sig /T (s{d}) /V 5 0 R /Kids 7 0 R >> endobj\n", .{ 10 + i, i });
    for (0..6) |i| try b.print(a, "{d} 0 obj << /FT /Sig /T (d{d}) /V << /Type /Sig /SubFilter /adbe.pkcs7.detached /Contents 4 0 R /ByteRange [0 1 2 3] >> >> endobj\n", .{ 20 + i, i });
    try b.appendSlice(a, "trailer << /Root 1 0 R >>\n%%EOF\n");
    const doc = try Document.open(t.allocator, b.items, .{});
    defer doc.deinit();
    const sigs = try verify(doc, a, b.items, .{});
    try t.expectEqual(@as(usize, 12), sigs.len);
    // The shared widget belongs to the first field only.
    try t.expectEqual(@as(?usize, 0), sigs[0].page);
    try t.expectEqual(@as(?usize, null), sigs[1].page);
    // Fields sharing a dictionary share its one check.
    for (sigs[1..6]) |s| try t.expectEqualStrings(sigs[0].integrity.message, s.integrity.message);
    try t.expect(!std.mem.startsWith(u8, sigs[6].integrity.message, "not checked"));
    // Distinct dictionaries sharing one large /Contents are checked until
    // a file's worth of /Contents is used up.
    try t.expect(std.mem.startsWith(u8, sigs[11].integrity.message, "not checked"));
}

test parsePdfDate {
    const t = std.testing;
    try t.expectEqual(@as(?i64, 1709208000), parsePdfDate("D:20240229120000Z"));
    try t.expectEqual(@as(?i64, 1709208000), parsePdfDate("D:20240229140000+02'00'"));
    try t.expectEqual(@as(?i64, 1709208000), parsePdfDate("D:20240229070000-05'00"));
    try t.expectEqual(@as(?i64, 1704067200), parsePdfDate("D:2024"));
    try t.expectEqual(@as(?i64, null), parsePdfDate("D:2024AB"));
}

/// Verify fixture `name` of tests/fixtures/sign (or `bytes_in`) with the
/// test CA trusted.
fn verifyFixture(a: Allocator, name: []const u8, password: []const u8, bytes_in: ?[]const u8) ![]Signature {
    const t = std.testing;
    const bytes = bytes_in orelse (@import("keys.zig").readFixture(a, name) orelse return error.SkipZigTest);
    const doc = try Document.open(t.allocator, bytes, .{ .borrow = true, .password = password });
    defer doc.deinit();
    var failed: []const u8 = "";
    var roots = Roots.load(t.allocator, t.io, false, &.{"tests/fixtures/sign/ca.pem"}, &failed) catch return error.SkipZigTest;
    defer roots.deinit(t.allocator);
    return verify(doc, a, bytes, roots.options());
}

test "the chain is reported without trusted roots" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A system with no root store (Termux, FreeBSD 14 without ca_root_nss)
    // leaves trust unknown, but the signature's certificates still name
    // the signer's issuers: here up to the root CA, which this file's
    // validation data includes.
    const bytes = @import("keys.zig").readFixture(a, "revocation-chain.pdf") orelse return error.SkipZigTest;
    const doc = try Document.open(t.allocator, bytes, .{ .borrow = true });
    defer doc.deinit();
    const s = (try verify(doc, a, bytes, .{}))[0];
    try t.expectEqual(Status.unknown, s.trust.status);
    try t.expectEqual(@as(usize, 3), s.chain.len);
    try t.expectEqualStrings("O=pdftools tests, CN=Grace Hopper", s.chain[0]);
    try t.expectEqualStrings("O=pdftools tests, CN=pdftools Test Intermediate", s.chain[1]);
    try t.expectEqualStrings("O=pdftools tests, CN=pdftools Test CA", s.chain[2]);
}

test "verify signatures made by other implementations" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Expect = struct { field: []const u8, sub_filter: []const u8, signer: []const u8, coverage: Status = .ok, certificate: Status = .ok, trust: Status = .ok };
    const cases = [_]struct { []const u8, []const Expect }{
        .{ "openssl-sha1.pdf", &.{.{ .field = "Approval", .sub_filter = "adbe.pkcs7.sha1", .signer = "Ada Lovelace" }} },
        .{ "pyhanko-rsa.pdf", &.{.{ .field = "Approval", .sub_filter = "adbe.pkcs7.detached", .signer = "Ada Lovelace" }} },
        .{ "pyhanko-pades-ec.pdf", &.{.{ .field = "Hopper", .sub_filter = "ETSI.CAdES.detached", .signer = "Grace Hopper" }} },
        .{ "pyhanko-two.pdf", &.{
            .{ .field = "Approval", .sub_filter = "adbe.pkcs7.detached", .signer = "Ada Lovelace", .coverage = .warning },
            .{ .field = "Second", .sub_filter = "ETSI.CAdES.detached", .signer = "Katherine Johnson" },
        } },
        .{ "pyhanko-modified.pdf", &.{.{ .field = "Approval", .sub_filter = "adbe.pkcs7.detached", .signer = "Ada Lovelace", .coverage = .warning }} },
        .{ "pyhanko-self.pdf", &.{.{ .field = "Approval", .sub_filter = "adbe.pkcs7.detached", .signer = "Self Signer", .trust = .failed }} },
        .{ "pyhanko-expired.pdf", &.{.{ .field = "Approval", .sub_filter = "adbe.pkcs7.detached", .signer = "Expired Signer", .certificate = .failed }} },
        .{ "pyhanko-doctimestamp.pdf", &.{
            .{ .field = "Approval", .sub_filter = "ETSI.CAdES.detached", .signer = "Grace Hopper", .coverage = .warning },
            .{ .field = "", .sub_filter = "ETSI.RFC3161", .signer = "pdftools Test TSA" },
        } },
    };
    for (cases) |case| {
        const sigs = try verifyFixture(a, case[0], "", null);
        var signed: usize = 0;
        for (sigs) |s| {
            if (!s.signed) continue;
            errdefer std.debug.print("{s}: {s}\n", .{ case[0], s.field });
            const e = case[1][signed];
            signed += 1;
            if (e.field.len > 0) try t.expectEqualStrings(e.field, s.field);
            try t.expectEqualStrings(e.sub_filter, s.sub_filter.?);
            try t.expectEqualStrings(e.signer, s.signer.?.common_name.?);
            try t.expectEqual(Status.ok, s.integrity.status);
            try t.expectEqual(e.coverage, s.coverage.check.status);
            try t.expectEqual(e.certificate, s.certificate.status);
            try t.expectEqual(e.trust, s.trust.status);
            try t.expect(!s.broken());
            try t.expect(s.signing_time != null);
        }
        try t.expectEqual(case[1].len, signed);
    }

    const two = try verifyFixture(a, "pyhanko-two.pdf", "", null);
    try t.expectEqual(@as(?i64, 2), two[0].certification);
    try t.expectEqual(@as(usize, 1), two[0].coverage.later_updates);
    var saw_field = false;
    for (two[0].coverage.later_changes) |c| saw_field = saw_field or std.mem.eql(u8, c, "1 signature field (Second)");
    try t.expect(saw_field);

    const ts = try verifyFixture(a, "pyhanko-pades-ec.pdf", "", null);
    try t.expectEqual(Status.ok, ts[1].timestamp.?.check.status);
    try t.expectEqualStrings("pdftools Test TSA", ts[1].timestamp.?.authority.?);

    const enc = try verifyFixture(a, "pyhanko-encrypted.pdf", "secret", null);
    try t.expectEqual(Status.ok, enc[0].integrity.status);
    try t.expectEqualStrings("Encrypted document", enc[0].reason.?);

    const unsigned = try verifyFixture(a, "unsigned.pdf", "", null);
    try t.expectEqual(@as(usize, 1), unsigned.len);
    try t.expect(!unsigned[0].signed and unsigned[0].visible and unsigned[0].page.? == 0);
}

test "changes after a certification or a field lock" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, Status, mdp.Level, []const u8 };
    // The fixture, the verdict on the first signature, the strongest
    // change, and a change named in the message.
    const cases = [_]Case{
        .{ "mdp-p1-timestamp.pdf", .ok, .lta, "document time stamp added" },
        .{ "mdp-p1-fill.pdf", .failed, .form_filling, "form field Name filled in" },
        .{ "mdp-p2-fill.pdf", .ok, .form_filling, "form field Name filled in" },
        .{ "mdp-p2-annot.pdf", .failed, .annotations, "page 1: a comment added" },
        .{ "mdp-p2-rotate.pdf", .failed, .other, "page 1 rotated" },
        .{ "mdp-p3-annot.pdf", .ok, .annotations, "page 1: a comment added" },
        .{ "mdp-lock.pdf", .failed, .form_filling, "a field locked by this signature changed: Name" },
        .{ "mdp-lock-other.pdf", .ok, .form_filling, "form field Other filled in" },
        .{ "mdp-xfa-fill.pdf", .ok, .form_filling, "XFA form data" },
        .{ "pyhanko-two.pdf", .ok, .form_filling, "signature field Second added and signed" },
        .{ "pyhanko-doctimestamp.pdf", .ok, .lta, "document time stamp added" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const sigs = try verifyFixture(a, case[0], "", null);
        var first: ?Signature = null;
        for (sigs) |s| if (s.signed) {
            first = s;
            break;
        };
        const s = first orelse return error.TestUnexpectedResult;
        errdefer std.debug.print("{s}: {s}\n", .{ @tagName(s.modifications.check.status), s.modifications.check.message });
        try t.expectEqual(Status.ok, s.integrity.status);
        try t.expectEqual(case[1], s.modifications.check.status);
        try t.expectEqual(case[2], s.modifications.level);
        try t.expect(std.mem.indexOf(u8, s.modifications.check.message, case[3]) != null);
        try t.expectEqual(case[1] == .failed, s.invalid() and s.notPermitted() and !s.broken());
    }
    // The lock: FieldMDP Include [Name].
    const lock = (try verifyFixture(a, "mdp-lock.pdf", "", null))[1];
    try t.expectEqualStrings("Locked", lock.field);
    try t.expectEqual(mdp.Lock.Action.include, lock.modifications.lock.?.action);
    try t.expectEqualStrings("Name", lock.modifications.lock.?.fields[0]);
    try t.expectEqualStrings("Name", lock.modifications.locked_fields[0]);
    // A certification without later updates.
    const p2 = (try verifyFixture(a, "pyhanko-two.pdf", "", null))[1];
    try t.expectEqual(Status.unknown, p2.modifications.check.status);
    try t.expectEqualStrings("", p2.modifications.check.message);
}

test "tampering breaks the signature" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const orig = @import("keys.zig").readFixture(a, "pyhanko-rsa.pdf") orelse return error.SkipZigTest;
    const contents = std.mem.indexOf(u8, orig, "/Contents <").? + "/Contents <".len;

    // A changed byte in the signed range, then in the signature value.
    for ([_]usize{ 300, contents + 1000 }) |pos| {
        const bytes = try a.dupe(u8, orig);
        bytes[pos] = if (bytes[pos] == '1') '2' else '1';
        const sigs = try verifyFixture(a, "", "", bytes);
        try t.expect(sigs[0].broken());
        try t.expectEqual(Status.failed, sigs[0].integrity.status);
        try t.expectEqualStrings("Ada Lovelace", sigs[0].signer.?.common_name.?);
    }

    // Bytes appended without an update, and a shifted byte range.
    const appended = try std.mem.concat(a, u8, &.{ orig, "junk" });
    const sa = try verifyFixture(a, "", "", appended);
    try t.expect(!sa[0].broken());
    try t.expectEqual(Status.warning, sa[0].coverage.check.status);
    const shifted = try a.dupe(u8, orig);
    const br = std.mem.indexOf(u8, shifted, "/ByteRange [0 ").? + "/ByteRange [0 ".len;
    shifted[br] += 1;
    const ss = try verifyFixture(a, "", "", shifted);
    try t.expect(ss[0].broken());
    try t.expectEqual(Status.failed, ss[0].coverage.check.status);
}

test "revocation data in the document" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const june = der.unixTime(2026, 6, 1, 0, 0, 0);

    // adbe-revocationInfoArchival, a signature time stamp.
    const arch = (try verifyFixture(a, "revocation-archival.pdf", "", null))[0];
    try t.expectEqual(Status.ok, arch.revocation.check.status);
    try t.expect(arch.revocation.time_trusted);
    try t.expectEqualStrings("signature time stamp", arch.revocation.time_source.?);
    try t.expectEqual(der.unixTime(2026, 11, 1, 10, 0, 0), arch.revocation.time.?);
    try t.expectEqual(@as(usize, 1), arch.revocation.certificates.len);
    try t.expectEqual(revocation.State.good, arch.revocation.certificates[0].state);
    try t.expectEqual(revocation.Method.ocsp, arch.revocation.certificates[0].method.?);
    try t.expectEqual(revocation.Origin.document, arch.revocation.certificates[0].origin.?);

    // Time-stamped after the revocation: invalid, though intact.
    const late = (try verifyFixture(a, "revocation-revoked.pdf", "", null))[0];
    try t.expectEqual(Status.failed, late.revocation.check.status);
    try t.expect(late.revocation.revoked and late.invalid() and !late.broken());
    try t.expectEqual(june, late.revocation.certificates[0].revoked_at.?);

    // Time-stamped before the revocation, the data in a later DSS: valid.
    const early = (try verifyFixture(a, "revocation-dss.pdf", "", null))[0];
    try t.expectEqual(Status.ok, early.revocation.check.status);
    try t.expect(!early.invalid());
    try t.expectEqual(revocation.State.revoked, early.revocation.certificates[0].state);
    try t.expect(std.mem.indexOf(u8, early.revocation.check.message, "the signature stays valid") != null);
    try t.expect(early.ltv.dss and early.ltv.vri);
    // Without the DSS, there is no data.
    const bytes = @import("keys.zig").readFixture(a, "revocation-dss.pdf").?;
    const first = std.mem.indexOf(u8, bytes, "%%EOF").? + "%%EOF\n".len;
    const bare = (try verifyFixture(a, "", "", bytes[0..first]))[0];
    try t.expectEqual(revocation.State.not_checked, bare.revocation.certificates[0].state);
    try t.expect(!bare.ltv.dss and !bare.ltv.vri);
    try t.expect(!late.ltv.dss);

    // A claimed time before the revocation: only a warning, since the
    // time cannot be trusted. The data is in the SignedData crls field.
    const claimed = (try verifyFixture(a, "revocation-claimed.pdf", "", null))[0];
    try t.expectEqual(Status.warning, claimed.revocation.check.status);
    try t.expect(!claimed.revocation.time_trusted and !claimed.invalid());

    // A chain: CRLs of the intermediate and of the root CA.
    const chain = (try verifyFixture(a, "revocation-chain.pdf", "", null))[0];
    try t.expectEqual(Status.ok, chain.revocation.check.status);
    try t.expectEqual(@as(usize, 2), chain.revocation.certificates.len);
    for (chain.revocation.certificates) |v| {
        try t.expectEqual(revocation.State.good, v.state);
        try t.expectEqual(revocation.Method.crl, v.method.?);
    }

    // A document time stamp vouches for the signature it covers.
    const dts = try verifyFixture(a, "pyhanko-doctimestamp.pdf", "", null);
    try t.expect(dts[0].revocation.time_trusted);
    try t.expectEqualStrings("document time stamp", dts[0].revocation.time_source.?);
    try t.expectEqual(dts[1].signing_time.?, dts[0].revocation.time.?);
    // A time stamp from an untrusted authority gives an untrusted time.
    {
        const tb = @import("keys.zig").readFixture(a, "revocation-dss.pdf").?;
        const doc = try Document.open(t.allocator, tb, .{ .borrow = true });
        defer doc.deinit();
        const r = (try verify(doc, a, tb, .{}))[0].revocation;
        try t.expectEqualStrings("signature time stamp from an untrusted authority", r.time_source.?);
        try t.expect(!r.time_trusted);
        try t.expectEqual(der.unixTime(2026, 3, 1, 12, 0, 0), r.time.?);
        try t.expectEqual(Status.warning, r.check.status);
    }
    // Not when its authority is not trusted.
    {
        const dts_bytes = @import("keys.zig").readFixture(a, "pyhanko-doctimestamp.pdf").?;
        const doc = try Document.open(t.allocator, dts_bytes, .{ .borrow = true });
        defer doc.deinit();
        const untrusted = try verify(doc, a, dts_bytes, .{});
        try t.expect(!untrusted[0].revocation.time_trusted);
        try t.expect(!untrusted[1].revocation.time_trusted);
    }

    // The JSON report.
    var out: std.Io.Writer.Allocating = .init(a);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try writeJson(&jw, a, &.{late}, null);
    const json = out.written();
    for ([_][]const u8{ "\"ltv\":{\"dss\":false,\"vri\":false}", "\"revoked\":true", "\"revocation\":{\"status\":\"failed\"", "\"timeTrusted\":true", "\"status\":\"revoked\",\"method\":\"OCSP\",\"source\":\"document\"", "\"revokedAt\":\"2026-06-01T00:00:00Z\",\"reason\":\"key compromise\"" }) |part| {
        errdefer std.debug.print("{s}\n", .{json});
        try t.expect(std.mem.indexOf(u8, json, part) != null);
    }
}
