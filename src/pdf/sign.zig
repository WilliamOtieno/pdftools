//! Signing: a PAdES baseline-B signature (SubFilter ETSI.CAdES.detached,
//! SHA-256, RSA PKCS#1 v1.5 or ECDSA), or baseline T with a signature
//! time stamp from a time-stamping authority, added in an incremental
//! update, so the original bytes and any earlier signatures stay valid;
//! document time stamps (ETSI.RFC3161); and validation data in the DSS
//! (baseline LT).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const obj = @import("object.zig");
const document = @import("document.zig");
const writer = @import("writer.zig");
const forms = @import("forms.zig");
const formedit = @import("formedit.zig");
const textstr = @import("textstr.zig");
const std14 = @import("std14.zig");
const image = @import("image.zig");
const meta = @import("meta.zig");
const der = @import("der.zig");
const x509 = @import("x509.zig");
const keys = @import("keys.zig");
const cms = @import("cms.zig");
const signature = @import("signature.zig");
const tsp = @import("tsp.zig");
const revocation = @import("revocation.zig");
const Document = document.Document;
const Object = obj.Object;
const Dict = obj.Dict;
const Ref = obj.Ref;

pub const Options = struct {
    /// Signer certificate (DER).
    cert: []const u8,
    /// Further certificates to embed (DER), e.g. intermediates.
    chain: []const []const u8 = &.{},
    key: *const keys.PrivateKey,
    /// Unix seconds, for /M and the visible appearance.
    time: i64,
    /// An empty signature field to sign, or the name of a new field. When
    /// null, and `page` and `rect` are too, the document's only empty
    /// signature field is signed; a new field is made when it has none.
    field: ?[]const u8 = null,
    /// Zero-based page of a new field (the first page when null).
    page: ?usize = null,
    /// [x, y, width, height] of a new visible field (default user space
    /// of the page); null makes the new field invisible.
    rect: ?[4]f64 = null,
    /// PNG or JPEG shown in a visible field instead of the default text.
    image: ?[]const u8 = null,
    /// Signer name shown in the appearance and stored as /Name (the
    /// certificate's common name when null).
    name: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    location: ?[]const u8 = null,
    contact: ?[]const u8 = null,
    /// A time-stamping authority: the signature gets a signature
    /// time-stamp token (PAdES baseline T).
    tsa: ?*tsp.Client = null,
};

pub const Error = error{
    InvalidCertificate,
    KeyDoesNotMatchCertificate,
    FieldAlreadySigned,
    NotASignatureField,
    /// --page/--rect given for a field that exists.
    FieldExists,
    /// No field was named and the document has several empty signature
    /// fields (see `emptyFields`).
    SeveralEmptyFields,
    /// A certification signature allows no changes (DocMDP P=1); another
    /// signature would invalidate it.
    CertifiedNoChanges,
    InvalidFieldName,
    DuplicateFieldName,
    InvalidRect,
    PageOutOfRange,
    /// The document's cross-reference data is damaged (see
    /// writer.saveIncremental).
    DamagedDocument,
    SigningFailed,
    /// The signature to add validation data for cannot be read.
    InvalidSignature,
    /// The time-stamping authority failed or its answer failed a check
    /// (tsp.Client.problem() says why).
    TimeStampFailed,
    /// The time-stamp token is larger than the space measured for it.
    TimeStampTooLarge,
};

pub const Signed = struct {
    /// The signed file (owned by the caller's allocator).
    bytes: []u8,
    /// Full name of the signed field.
    field: []const u8,
};

/// Full names of the unsigned signature fields of `doc`.
pub fn emptyFields(doc: *Document, a: Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (try signature.collectFields(doc, a)) |f| {
        if (!f.dict.contains("V")) try out.append(a, f.name);
    }
    return out.items;
}

/// Sign `doc` (opened from the file it holds) and return the file with the
/// signature appended. `doc` is modified, except on the errors that refuse
/// the request.
pub fn sign(doc: *Document, gpa: Allocator, io: std.Io, opts: Options) !Signed {
    const a = doc.allocator();
    const cert = x509.Certificate.parse(opts.cert) catch return error.InvalidCertificate;
    if (!opts.key.matches(cert.public_key)) return error.KeyDoesNotMatchCertificate;
    if (doc.repaired) return error.DamagedDocument;

    var result: Signed = .{ .bytes = &.{}, .field = "" };
    const existing = try signature.collectFields(doc, a);
    // As Acrobat does, a document certified with no changes allowed is not
    // signed again.
    for (existing) |f| if (try doc.getDict(f.dict, "V")) |v| {
        if ((try signature.docMdp(doc, v)) == 1) return error.CertifiedNoChanges;
    };

    // The field: the one named, else the only empty one, else a new one.
    var field: *Dict = undefined;
    var widget: ?*Dict = null;
    var target: ?signature.Field = null;
    if (opts.field) |n| {
        for (existing) |f| if (std.mem.eql(u8, f.name, n)) {
            target = f;
            break;
        };
    } else if (opts.page == null and opts.rect == null) {
        for (existing) |f| if (!f.dict.contains("V")) {
            if (target != null) return error.SeveralEmptyFields;
            target = f;
        };
    }
    if (target) |f| {
        if (f.dict.contains("V")) return error.FieldAlreadySigned;
        if (opts.rect != null or opts.page != null) return error.FieldExists;
        field = f.dict;
        result.field = f.name;
        if (f.widgets.len > 0) widget = (try doc.resolveDict(.{ .ref = f.widgets[0] }));
    } else {
        if (opts.field) |n| if (try nameTaken(doc, n)) return error.NotASignatureField;
        const name = opts.field orelse try formedit.defaultName(doc, "Signature");
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '.') != null or !std.unicode.utf8ValidateSlice(name)) return error.InvalidFieldName;
        const page = opts.page orelse 0;
        if (page >= try doc.pageCount()) return error.PageOutOfRange;
        if (opts.rect) |r| {
            if (!(r[2] >= 2 and r[3] >= 2)) return error.InvalidRect;
            const placed = formedit.addField(doc, .{
                .type = .signature,
                .page = page,
                .rect = .{ r[0], r[1], r[0] + r[2], r[1] + r[3] },
                .props = .{ .name = name },
            }) catch |err| return switch (err) {
                error.DuplicateFieldName => error.DuplicateFieldName,
                error.InvalidFieldName => error.InvalidFieldName,
                error.InvalidRect => error.InvalidRect,
                else => err,
            };
            const annots = (try doc.getArray(try doc.pageDict(placed.page), "Annots")).?;
            field = (try doc.resolveDict(annots.items[placed.index])).?;
            result.field = placed.name;
        } else {
            field = try invisibleField(doc, name, page);
            result.field = name;
        }
        widget = field;
    }

    // The appearance (an empty form for an invisible widget).
    const signer_name = opts.name orelse (try x509.nameAttribute(a, cert.subject, x509.oids.common_name)) orelse try x509.displayName(a, cert.subject);
    if (widget) |w| {
        try w.put(a, "F", Object.int(4 | 128)); // Print, Locked
        try appearance(doc, w, opts, signer_name);
    }

    // The signature dictionary, with placeholders for /ByteRange and
    // /Contents.
    var digest_buf: [x509.HashAlg.max_len]u8 = @splat(0);
    const max_cms = try cms.maxLen(a, .{ .cert = opts.cert, .chain = opts.chain, .key = opts.key, .digest = digest_buf[0..32] });
    var reserved = max_cms + 32;
    if (opts.tsa) |tsa| reserved += tokenSpace(try measureToken(a, tsa)) + 32;
    const sig = try placeholderDict(a, "Sig", "ETSI.CAdES.detached", reserved);
    try sig.put(a, "M", Object.str(try meta.pdfDate(a, opts.time)));
    try sig.put(a, "Name", Object.str(try textstr.fromUtf8(a, signer_name)));
    if (opts.reason) |r| try sig.put(a, "Reason", Object.str(try textstr.fromUtf8(a, r)));
    if (opts.location) |l| try sig.put(a, "Location", Object.str(try textstr.fromUtf8(a, l)));
    if (opts.contact) |c| try sig.put(a, "ContactInfo", Object.str(try textstr.fromUtf8(a, c)));
    try field.put(a, "V", .{ .ref = try doc.add(.{ .dict = sig }) });
    const af = (try doc.getDict(try doc.catalog(), "AcroForm")).?;
    try af.put(a, "SigFlags", Object.int(3)); // SignaturesExist, AppendOnly

    const prep = try prepare(doc, gpa, reserved);
    errdefer gpa.free(prep.bytes);
    const cms_opts: cms.SignOptions = .{ .cert = opts.cert, .chain = opts.chain, .key = opts.key, .digest = &prep.digest };
    const signed = try cms.sign(a, io, cms_opts);
    var unsigned: []const []const u8 = &.{};
    if (opts.tsa) |tsa| {
        // The signature time stamp covers the signature value.
        var d: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(signed.value, &d, .{});
        const token = try tsa.stamp(a, &d);
        unsigned = try a.dupe([]const u8, &.{try cms.attribute(a, cms.oids.timestamp_token, token)});
    }
    const value = try cms.assemble(a, cms_opts, signed, unsigned);
    if (value.len > reserved) return if (opts.tsa != null) error.TimeStampTooLarge else error.SigningFailed;
    fill(prep, value);
    result.bytes = prep.bytes;
    return result;
}

pub const TimestampOptions = struct {
    tsa: *tsp.Client,
    /// Name of the new, invisible field (TimestampN when null).
    field: ?[]const u8 = null,
};

/// Add a document time stamp (/Type /DocTimeStamp, SubFilter
/// ETSI.RFC3161) over the whole file in an incremental update: a
/// time-stamp token from `opts.tsa` over the SHA-256 digest of the signed
/// byte ranges, in a new invisible signature field.
pub fn timestamp(doc: *Document, gpa: Allocator, opts: TimestampOptions) !Signed {
    const a = doc.allocator();
    if (doc.repaired) return error.DamagedDocument;
    const existing = try signature.collectFields(doc, a);
    for (existing) |f| if (try doc.getDict(f.dict, "V")) |v| {
        if ((try signature.docMdp(doc, v)) == 1) return error.CertifiedNoChanges;
    };
    const name = opts.field orelse try formedit.defaultName(doc, "Timestamp");
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '.') != null or !std.unicode.utf8ValidateSlice(name)) return error.InvalidFieldName;
    for (existing) |f| if (std.mem.eql(u8, f.name, name)) return error.DuplicateFieldName;
    if (try nameTaken(doc, name)) return error.DuplicateFieldName;
    if (try doc.pageCount() == 0) return error.PageOutOfRange;

    const reserved = tokenSpace(try measureToken(a, opts.tsa));
    const field = try invisibleField(doc, name, 0);
    try field.put(a, "F", Object.int(4 | 128)); // Print, Locked
    try emptyAppearance(doc, field);
    const sig = try placeholderDict(a, "DocTimeStamp", "ETSI.RFC3161", reserved);
    try field.put(a, "V", .{ .ref = try doc.add(.{ .dict = sig }) });
    const af = (try doc.getDict(try doc.catalog(), "AcroForm")).?;
    try af.put(a, "SigFlags", Object.int(3));

    const prep = try prepare(doc, gpa, reserved);
    errdefer gpa.free(prep.bytes);
    const token = try opts.tsa.stamp(a, &prep.digest);
    if (token.len > reserved) return error.TimeStampTooLarge;
    fill(prep, token);
    return .{ .bytes = prep.bytes, .field = name };
}

/// The certificates of the signer of field `field_name` and of its
/// signature time stamp's authority, with their revocation data fetched
/// by `online` at time `at` (PAdES baseline LT).
pub fn validationData(doc: *Document, a: Allocator, field_name: []const u8, online: *revocation.Online, at: i64) !revocation.Collected {
    var out: revocation.Collected = .{};
    const contents = try signatureContents(doc, a, field_name);
    const sd = try cms.parse(a, contents);
    if (sd.signers.len == 0) return error.InvalidSignature;
    const si = &sd.signers[0];
    const cert = sd.signerCert(si) orelse return error.InvalidSignature;
    try revocation.collect(a, online, cert, sd.certificates, at, &out);
    if (si.attribute(false, cms.oids.timestamp_token) catch null) |token| {
        const ts = cms.parseTimeStamp(a, token.raw) catch return out;
        if (ts.result.cert) |tsa| try revocation.collect(a, online, tsa, ts.sd.certificates, at, &out);
    }
    return out;
}

/// The decoded /Contents of signature field `field_name`.
fn signatureContents(doc: *Document, a: Allocator, field_name: []const u8) ![]const u8 {
    for (try signature.collectFields(doc, a)) |f| {
        if (!std.mem.eql(u8, f.name, field_name)) continue;
        const v = (try doc.getDict(f.dict, "V")) orelse break;
        return (try doc.getString(v, "Contents")) orelse break;
    }
    return error.InvalidSignature;
}

/// Add `data` to the document's DSS (ETSI EN 319 142-1), made when
/// absent, in an incremental update, with a VRI entry for the signature
/// of field `field_name`.
pub fn addValidationData(doc: *Document, gpa: Allocator, field_name: []const u8, data: *const revocation.Collected) !Signed {
    const a = doc.allocator();
    if (doc.repaired) return error.DamagedDocument;
    const contents = try signatureContents(doc, a, field_name);
    const cat = try doc.catalog();
    const dss = (try doc.getDict(cat, "DSS")) orelse blk: {
        const d = try Dict.create(a);
        try d.put(a, "Type", .{ .name = "DSS" });
        try cat.put(a, "DSS", .{ .ref = try doc.add(.{ .dict = d }) });
        break :blk d;
    };
    const vri_entry = try Dict.create(a);
    try vri_entry.put(a, "Type", .{ .name = "VRI" });
    const kinds = [_]struct { []const u8, []const u8, []const []const u8 }{
        .{ "Certs", "Cert", data.certs.items },
        .{ "OCSPs", "OCSP", data.ocsps.items },
        .{ "CRLs", "CRL", data.crls.items },
    };
    for (kinds) |k| {
        if (k[2].len == 0) continue;
        var refs: std.ArrayList(Object) = .empty;
        for (k[2]) |bytes| try refs.append(a, .{ .ref = try doc.addStream(null, bytes) });
        const arr = (try doc.getArray(dss, k[0])) orelse blk: {
            try dss.put(a, k[0], try Object.newArray(a, &.{}));
            break :blk (try doc.getArray(dss, k[0])).?;
        };
        try arr.appendSlice(a, refs.items);
        try vri_entry.put(a, k[1], try Object.newArray(a, refs.items));
    }
    // VRI keys: the uppercase hex SHA-1 of the signature's /Contents.
    var sha1: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(contents, &sha1, .{});
    const key = try std.fmt.allocPrint(a, "{X}", .{&sha1});
    const vri = (try doc.getDict(dss, "VRI")) orelse blk: {
        const d = try Dict.create(a);
        try dss.put(a, "VRI", .{ .dict = d });
        break :blk d;
    };
    try vri.put(a, key, .{ .dict = vri_entry });
    const out = writer.saveIncremental(doc, gpa) catch |err| return switch (err) {
        error.DamagedDocument => error.DamagedDocument,
        else => |e| e,
    };
    return .{ .bytes = out, .field = field_name };
}

/// The length of a token for a random digest: the TSA learns nothing of
/// the document, and the real token will be about as long.
fn measureToken(a: Allocator, tsa: *tsp.Client) !usize {
    var probe: [32]u8 = undefined;
    tsa.io.random(&probe);
    return (try tsa.stamp(a, &probe)).len;
}

/// Room for a token measured at `len` bytes: serial numbers, times and
/// signatures vary in length from one token to the next, and a TSA
/// behind a load balancer may sign with another certificate.
fn tokenSpace(len: usize) usize {
    return len + len / 8 + 2048;
}

/// A signature dictionary with /ByteRange and /Contents placeholders.
fn placeholderDict(a: Allocator, typ: []const u8, sub_filter: []const u8, reserved: usize) !*Dict {
    const sig = try Dict.create(a);
    try sig.put(a, "Type", .{ .name = typ });
    try sig.put(a, "Filter", .{ .name = "Adobe.PPKLite" });
    try sig.put(a, "SubFilter", .{ .name = sub_filter });
    try sig.put(a, "ByteRange", try Object.newArray(a, &.{ Object.int(0), Object.int(placeholder_offset), Object.int(placeholder_offset), Object.int(placeholder_offset) }));
    const zeros = try a.alloc(u8, reserved);
    @memset(zeros, 0);
    try sig.put(a, "Contents", .{ .string = .{ .bytes = zeros, .hex = true } });
    try sig.put(a, "Prop_Build", try appInfo(a));
    return sig;
}

/// The updated file with its byte range set, and the SHA-256 digest of
/// the signed bytes.
const Prepared = struct { bytes: []u8, start: usize, reserved: usize, digest: [32]u8 };

/// Write the incremental update and fill in /ByteRange: everything but
/// the /Contents string, which holds `reserved` bytes.
fn prepare(doc: *Document, gpa: Allocator, reserved: usize) !Prepared {
    const out = writer.saveIncremental(doc, gpa) catch |err| return switch (err) {
        error.DamagedDocument => error.DamagedDocument,
        else => |e| e,
    };
    errdefer gpa.free(out);
    const update = doc.data.len;
    const br_text = "[0 9999999999 9999999999 9999999999]";
    const br = (std.mem.indexOfPos(u8, out, update, br_text)) orelse return error.SigningFailed;
    const contents_key = std.mem.indexOfPos(u8, out, br, "/Contents<") orelse return error.SigningFailed;
    const start = contents_key + "/Contents".len;
    const end = start + 2 + 2 * reserved;
    if (end > out.len or out[end - 1] != '>') return error.SigningFailed;
    var ranges: [br_text.len]u8 = @splat(' ');
    const written = std.fmt.bufPrint(&ranges, "[0 {d} {d} {d}", .{ start, end, out.len - end }) catch return error.SigningFailed;
    if (written.len >= ranges.len) return error.SigningFailed;
    ranges[ranges.len - 1] = ']';
    @memcpy(out[br .. br + ranges.len], &ranges);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(out[0..start]);
    hasher.update(out[end..]);
    return .{ .bytes = out, .start = start, .reserved = reserved, .digest = hasher.finalResult() };
}

/// Write `value` (at most `p.reserved` bytes) into the /Contents string.
fn fill(p: Prepared, value: []const u8) void {
    std.debug.assert(value.len <= p.reserved);
    const digits = "0123456789ABCDEF";
    for (value, 0..) |b, i| {
        p.bytes[p.start + 1 + 2 * i] = digits[b >> 4];
        p.bytes[p.start + 2 + 2 * i] = digits[b & 15];
    }
}

/// An empty normal appearance, as invisible widgets have.
fn emptyAppearance(doc: *Document, w: *Dict) !void {
    const a = doc.allocator();
    const sd = try Dict.create(a);
    try sd.put(a, "Type", .{ .name = "XObject" });
    try sd.put(a, "Subtype", .{ .name = "Form" });
    try sd.put(a, "BBox", try Object.rect(a, .{ 0, 0, 0, 0 }));
    const ap = try Dict.create(a);
    try ap.put(a, "N", .{ .ref = try doc.addStream(sd, "") });
    try w.put(a, "AP", .{ .dict = ap });
}

/// Byte range values written before the real ones are known; ten digits
/// leave room for any offset below 10 GB.
const placeholder_offset: i64 = 9999999999;

/// /Prop_Build: the application that made the signature.
fn appInfo(a: Allocator) !Object {
    const app = try Dict.create(a);
    try app.put(a, "Name", .{ .name = "pdftools" });
    const pb = try Dict.create(a);
    try pb.put(a, "App", .{ .dict = app });
    return .{ .dict = pb };
}

/// Whether a form field other than a signature field has this name, or a
/// non-terminal node does.
fn nameTaken(doc: *Document, name: []const u8) !bool {
    const fields = forms.listFields(doc, doc.gpa) catch return false;
    for (fields) |f| {
        if (std.mem.eql(u8, f.name, name)) return true;
        if (std.mem.startsWith(u8, f.name, name) and f.name.len > name.len and f.name[name.len] == '.') return true;
    }
    return false;
}

/// A new invisible signature field (merged with its widget) on `page`.
fn invisibleField(doc: *Document, name: []const u8, page_index: usize) !*Dict {
    const a = doc.allocator();
    const cat = try doc.catalog();
    const af = (try doc.getDict(cat, "AcroForm")) orelse blk: {
        const d = try Dict.create(a);
        try cat.put(a, "AcroForm", .{ .ref = try doc.add(.{ .dict = d }) });
        break :blk d;
    };
    const fields = (try doc.getArray(af, "Fields")) orelse blk: {
        try af.put(a, "Fields", try Object.newArray(a, &.{}));
        break :blk (try doc.getArray(af, "Fields")).?;
    };
    const w = try Dict.create(a);
    try w.put(a, "Type", .{ .name = "Annot" });
    try w.put(a, "Subtype", .{ .name = "Widget" });
    try w.put(a, "FT", .{ .name = "Sig" });
    try w.put(a, "T", Object.str(try textstr.fromUtf8(a, name)));
    try w.put(a, "Rect", try Object.rect(a, .{ 0, 0, 0, 0 }));
    const page_ref = try doc.pageRef(page_index);
    try w.put(a, "P", .{ .ref = page_ref });
    const ref = try doc.add(.{ .dict = w });
    const page = try doc.pageDict(page_index);
    if (try doc.getArray(page, "Annots")) |arr| {
        try arr.append(a, .{ .ref = ref });
    } else {
        try page.put(a, "Annots", try Object.newArray(a, &.{.{ .ref = ref }}));
    }
    try fields.append(a, .{ .ref = ref });
    return w;
}

/// The widget's normal appearance: the image, or "Digitally signed by"
/// with the name, date, reason and location. An empty form for
/// invisible widgets.
fn appearance(doc: *Document, w: *Dict, opts: Options, signer_name: []const u8) !void {
    const a = doc.allocator();
    const rect = (try doc.getRect(w, "Rect")) orelse .{ 0, 0, 0, 0 };
    var rotation: i64 = 0;
    if (try doc.getDict(w, "MK")) |mk| if (try doc.getInt(mk, "R")) |r| {
        rotation = @mod(@divTrunc(r, 90) * 90, 360);
    };
    var dw = @abs(rect[2] - rect[0]);
    var dh = @abs(rect[3] - rect[1]);
    if (rotation == 90 or rotation == 270) std.mem.swap(f64, &dw, &dh);

    const resources = try Dict.create(a);
    var content: Writer.Allocating = .init(a);
    const cw = &content.writer;
    if (dw >= 1 and dh >= 1) {
        if (opts.image) |bytes| {
            const img = try image.embedImage(doc, bytes, .{});
            const iw: f64 = @floatFromInt(img.width);
            const ih: f64 = @floatFromInt(img.height);
            const s = @min(dw / iw, dh / ih);
            const xo = try Dict.create(a);
            try xo.put(a, "Im1", .{ .ref = img.ref });
            try resources.put(a, "XObject", .{ .dict = xo });
            try cw.writeAll("q ");
            for ([_]f64{ iw * s, 0, 0, ih * s, (dw - iw * s) / 2, (dh - ih * s) / 2 }) |v| {
                try obj.writeReal(cw, v);
                try cw.writeByte(' ');
            }
            try cw.writeAll("cm /Im1 Do Q\n");
        } else {
            try textAppearance(doc, cw, resources, dw, dh, opts, signer_name);
        }
    }

    const sd = try Dict.create(a);
    try sd.put(a, "Type", .{ .name = "XObject" });
    try sd.put(a, "Subtype", .{ .name = "Form" });
    try sd.put(a, "BBox", try Object.rect(a, .{ 0, 0, dw, dh }));
    const m: ?[6]f64 = switch (rotation) {
        90 => .{ 0, 1, -1, 0, dh, 0 },
        180 => .{ -1, 0, 0, -1, dw, dh },
        270 => .{ 0, -1, 1, 0, 0, dw },
        else => null,
    };
    if (m) |mm| try sd.put(a, "Matrix", try Object.newArray(a, &.{
        Object.num(mm[0]), Object.num(mm[1]), Object.num(mm[2]), Object.num(mm[3]), Object.num(mm[4]), Object.num(mm[5]),
    }));
    try sd.put(a, "Resources", .{ .dict = resources });
    const ap = try Dict.create(a);
    try ap.put(a, "N", .{ .ref = try doc.addStream(sd, content.written()) });
    try w.put(a, "AP", .{ .dict = ap });
}

fn textAppearance(doc: *Document, cw: *Writer, resources: *Dict, dw: f64, dh: f64, opts: Options, signer_name: []const u8) !void {
    const a = doc.allocator();
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(a, "Digitally signed by");
    try lines.append(a, signer_name);
    try lines.append(a, try std.fmt.allocPrint(a, "Date: {s}", .{try der.formatTime(a, opts.time)}));
    if (opts.reason) |r| try lines.append(a, try std.fmt.allocPrint(a, "Reason: {s}", .{r}));
    if (opts.location) |l| try lines.append(a, try std.fmt.allocPrint(a, "Location: {s}", .{l}));

    // Largest size (up to 12 pt) at which every line fits.
    const pad: f64 = 3;
    const metrics = &std14.helvetica;
    var encoded: std.ArrayList([]const u8) = .empty;
    var widest: f64 = 1;
    for (lines.items) |l| {
        const e = try std14.encodeWinAnsiLossy(a, l, '?');
        try encoded.append(a, e);
        widest = @max(widest, @as(f64, @floatFromInt(metrics.textWidth(e))) / 1000);
    }
    const n: f64 = @floatFromInt(lines.items.len);
    const size = @max(1, @min(12, @min((dw - 2 * pad) / widest, (dh - 2 * pad) / (n * 1.2))));
    const leading = size * 1.2;

    const font = try Dict.create(a);
    try font.put(a, "Type", .{ .name = "Font" });
    try font.put(a, "Subtype", .{ .name = "Type1" });
    try font.put(a, "BaseFont", .{ .name = "Helvetica" });
    try font.put(a, "Encoding", .{ .name = "WinAnsiEncoding" });
    const fonts = try Dict.create(a);
    try fonts.put(a, "Helv", .{ .ref = try doc.add(.{ .dict = font }) });
    try resources.put(a, "Font", .{ .dict = fonts });

    // Vertically centred block, left-aligned.
    const top = dh / 2 + n * leading / 2 - size;
    try cw.writeAll("BT /Helv ");
    try obj.writeReal(cw, size);
    try cw.writeAll(" Tf 0 g ");
    try obj.writeReal(cw, pad);
    try cw.writeByte(' ');
    try obj.writeReal(cw, top);
    try cw.writeAll(" Td ");
    try obj.writeReal(cw, leading);
    try cw.writeAll(" TL\n");
    for (encoded.items, 0..) |e, i| {
        if (i > 0) try cw.writeAll("T* ");
        try obj.serialize(cw, .{ .string = .{ .bytes = e, .hex = false } }, .{});
        try cw.writeAll(" Tj\n");
    }
    try cw.writeAll("ET\n");
}

const testing_time: i64 = 1796731200; // 2026-12-07 12:00:00 UTC

fn fixture(a: Allocator, name: []const u8) ![]u8 {
    return keys.readFixture(a, name) orelse error.SkipZigTest;
}

/// Sign `input` with fixture key and certificate, then verify the result
/// with the test CA trusted.
fn signAndVerify(a: Allocator, input: []const u8, password: []const u8, key_name: []const u8, cert_name: []const u8, opts_in: Options) !struct { bytes: []u8, sigs: []signature.Signature } {
    const t = std.testing;
    const key = try keys.parse(a, try fixture(a, key_name));
    const blocks = try der.pemBlocks(a, try fixture(a, cert_name));
    var chain: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "intermediate.pem", "ca.pem" }) |c| try chain.append(a, (try der.pemBlocks(a, try fixture(a, c)))[0].der);
    var opts = opts_in;
    opts.cert = blocks[0].der;
    opts.chain = chain.items;
    opts.key = &key;
    opts.time = testing_time;

    const doc = try Document.open(t.allocator, input, .{ .borrow = true, .password = password });
    defer doc.deinit();
    const signed = try sign(doc, t.allocator, t.io, opts);
    defer t.allocator.free(signed.bytes);
    const bytes = try a.dupe(u8, signed.bytes);
    try t.expect(std.mem.startsWith(u8, bytes, input));

    const again = try Document.open(t.allocator, bytes, .{ .borrow = true, .password = password });
    defer again.deinit();
    try t.expect(!again.repaired);
    var failed: []const u8 = "";
    var roots = try signature.Roots.load(t.allocator, t.io, false, &.{"tests/fixtures/sign/ca.pem"}, &failed);
    defer roots.deinit(t.allocator);
    return .{ .bytes = bytes, .sigs = try signature.verify(again, a, bytes, roots.options()) };
}

fn expectGood(s: signature.Signature, field: []const u8, whole_file: bool) !void {
    const t = std.testing;
    errdefer std.debug.print("{s}: {s} / {s} / {s} / {s}\n", .{ s.field, s.integrity.message, s.coverage.check.message, s.certificate.message, s.trust.message });
    try t.expectEqualStrings(field, s.field);
    try t.expect(s.signed);
    try t.expectEqual(signature.Status.ok, s.integrity.status);
    try t.expectEqual(if (whole_file) signature.Status.ok else signature.Status.warning, s.coverage.check.status);
    try t.expectEqual(signature.Status.ok, s.certificate.status);
    try t.expectEqual(signature.Status.ok, s.trust.status);
    try t.expectEqualStrings("ETSI.CAdES.detached", s.sub_filter.?);
    try t.expectEqual(@as(?i64, testing_time), s.signing_time);
}

test "sign fields and verify the signatures" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unsigned = try fixture(a, "unsigned.pdf");

    // The existing empty field, RSA.
    const r1 = try signAndVerify(a, unsigned, "", "signer-rsa.key", "signer-rsa.pem", .{ .cert = "", .key = undefined, .time = 0, .field = "Approval", .reason = "Approved", .location = "Nairobi" });
    try t.expectEqual(@as(usize, 1), r1.sigs.len);
    try expectGood(r1.sigs[0], "Approval", true);
    try t.expectEqualStrings("Approved", r1.sigs[0].reason.?);
    try t.expectEqualStrings("Ada Lovelace", r1.sigs[0].name.?);

    // A second, visible signature (ECDSA P-256 through the intermediate)
    // keeps the first one valid.
    const r2 = try signAndVerify(a, r1.bytes, "", "signer-ec.key", "signer-ec.pem", .{ .cert = "", .key = undefined, .time = 0, .field = "Second", .rect = .{ 300, 50, 200, 60 } });
    try t.expectEqual(@as(usize, 2), r2.sigs.len);
    try expectGood(r2.sigs[0], "Approval", false);
    try expectGood(r2.sigs[1], "Second", true);
    try t.expect(r2.sigs[1].visible);
    try t.expectEqualStrings("ECDSA P-256", r2.sigs[1].signature_algorithm.?);

    // A new invisible field (--page given) on a document with an xref
    // stream, P-384.
    const doc = try Document.open(t.allocator, unsigned, .{});
    const packed_bytes = try writer.saveToBytes(doc, a, .{ .object_streams = true });
    doc.deinit();
    const r3 = try signAndVerify(a, packed_bytes, "", "signer-p384.key", "signer-p384.pem", .{ .cert = "", .key = undefined, .time = 0, .page = 0 });
    try t.expectEqual(@as(usize, 2), r3.sigs.len);
    try expectGood(r3.sigs[1], "Signature1", true);
    try t.expect(!r3.sigs[1].visible);
    try t.expect(std.mem.indexOf(u8, r3.bytes[packed_bytes.len..], "/Type/XRef") != null);

    // Errors.
    const key = try keys.parse(a, try fixture(a, "signer-rsa.key"));
    const ec_cert = (try der.pemBlocks(a, try fixture(a, "signer-ec.pem")))[0].der;
    const rsa_cert = (try der.pemBlocks(a, try fixture(a, "signer-rsa.pem")))[0].der;
    const d2 = try Document.open(t.allocator, r1.bytes, .{ .borrow = true });
    defer d2.deinit();
    try t.expectError(error.KeyDoesNotMatchCertificate, sign(d2, t.allocator, t.io, .{ .cert = ec_cert, .key = &key, .time = 0 }));
    try t.expectError(error.FieldAlreadySigned, sign(d2, t.allocator, t.io, .{ .cert = rsa_cert, .key = &key, .time = 0, .field = "Approval" }));
    const d3 = try Document.open(t.allocator, unsigned, .{ .borrow = true });
    defer d3.deinit();
    try t.expectError(error.FieldExists, sign(d3, t.allocator, t.io, .{ .cert = rsa_cert, .key = &key, .time = 0, .field = "Approval", .rect = .{ 0, 0, 10, 10 } }));
    try t.expectError(error.FieldExists, sign(d3, t.allocator, t.io, .{ .cert = rsa_cert, .key = &key, .time = 0, .field = "Approval", .page = 0 }));
    try t.expectError(error.InvalidFieldName, sign(d2, t.allocator, t.io, .{ .cert = rsa_cert, .key = &key, .time = 0, .field = "a.b" }));
}

test "choose the field when none is named" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unsigned = try fixture(a, "unsigned.pdf");
    const none: Options = .{ .cert = "", .key = undefined, .time = 0 };

    // The only empty field is signed.
    const r1 = try signAndVerify(a, unsigned, "", "signer-rsa.key", "signer-rsa.pem", none);
    try t.expectEqual(@as(usize, 1), r1.sigs.len);
    try expectGood(r1.sigs[0], "Approval", true);

    // No empty field left: a new invisible one.
    const r2 = try signAndVerify(a, r1.bytes, "", "signer-ec.key", "signer-ec.pem", none);
    try t.expectEqual(@as(usize, 2), r2.sigs.len);
    try expectGood(r2.sigs[1], "Signature1", true);
    try t.expect(!r2.sigs[1].visible);

    // Several empty fields: refused, naming them.
    const doc = try Document.open(t.allocator, unsigned, .{});
    _ = try formedit.addField(doc, .{ .type = .signature, .page = 0, .rect = .{ 300, 50, 500, 110 }, .props = .{ .name = "Other" } });
    const two = try writer.saveToBytes(doc, a, .{});
    doc.deinit();
    const key = try keys.parse(a, try fixture(a, "signer-rsa.key"));
    const cert = (try der.pemBlocks(a, try fixture(a, "signer-rsa.pem")))[0].der;
    const d2 = try Document.open(t.allocator, two, .{ .borrow = true });
    defer d2.deinit();
    try t.expectError(error.SeveralEmptyFields, sign(d2, t.allocator, t.io, .{ .cert = cert, .key = &key, .time = 0 }));
    const empty = try emptyFields(d2, a);
    try t.expectEqual(@as(usize, 2), empty.len);
    try t.expectEqualStrings("Approval", empty[0]);
    try t.expectEqualStrings("Other", empty[1]);
    // A new field when --page or --rect asks for one.
    const r3 = try signAndVerify(a, two, "", "signer-rsa.key", "signer-rsa.pem", .{ .cert = "", .key = undefined, .time = 0, .rect = .{ 72, 72, 100, 40 } });
    try t.expectEqual(@as(usize, 3), r3.sigs.len);
    try expectGood(r3.sigs[2], "Signature1", true);
}

test "a document certified with no changes allowed is not signed" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unsigned = try fixture(a, "unsigned.pdf");
    const key = try keys.parse(a, try fixture(a, "signer-rsa.key"));
    const cert = (try der.pemBlocks(a, try fixture(a, "signer-rsa.pem")))[0].der;
    for ([_]i64{ 1, 2, 3 }) |p| {
        // A certification signature value on the Approval field (only its
        // structure matters here).
        const doc = try Document.open(t.allocator, unsigned, .{ .borrow = true });
        defer doc.deinit();
        const da = doc.allocator();
        const params = try Dict.create(da);
        try params.put(da, "Type", .{ .name = "TransformParams" });
        try params.put(da, "P", Object.int(p));
        const ref = try Dict.create(da);
        try ref.put(da, "TransformMethod", .{ .name = "DocMDP" });
        try ref.put(da, "TransformParams", .{ .dict = params });
        const v = try Dict.create(da);
        try v.put(da, "Type", .{ .name = "Sig" });
        try v.put(da, "Reference", try Object.newArray(da, &.{.{ .dict = ref }}));
        const fields = try signature.collectFields(doc, a);
        try fields[0].dict.put(da, "V", .{ .ref = try doc.add(.{ .dict = v }) });

        const res = sign(doc, t.allocator, t.io, .{ .cert = cert, .key = &key, .time = 0 });
        if (p == 1) {
            try t.expectError(error.CertifiedNoChanges, res);
        } else {
            const signed = try res;
            t.allocator.free(signed.bytes);
            try t.expectEqualStrings("Signature1", signed.field);
        }
    }
}

test "sign encrypted documents" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unsigned = try fixture(a, "unsigned.pdf");
    for ([_]@import("crypt.zig").Method{ .rc4_128, .aes_128, .aes_256 }) |method| {
        const doc = try Document.open(t.allocator, unsigned, .{});
        const enc = try writer.saveToBytes(doc, a, .{ .encrypt = .{ .method = method, .user_password = "user", .owner_password = "owner", .io = t.io } });
        doc.deinit();
        const r = try signAndVerify(a, enc, "user", "signer-rsa.key", "signer-rsa.pem", .{ .cert = "", .key = undefined, .time = 0, .field = "Approval", .reason = "Encrypted" });
        try expectGood(r.sigs[0], "Approval", true);
        try t.expectEqualStrings("Encrypted", r.sigs[0].reason.?);
        // The reason is stored encrypted, /Contents in the clear.
        try t.expect(std.mem.indexOf(u8, r.bytes, "(Encrypted)") == null);
        try t.expectError(error.IncorrectPassword, Document.open(t.allocator, r.bytes, .{ .borrow = true }));
    }
}

test "a signed document detects changes" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try signAndVerify(a, try fixture(a, "unsigned.pdf"), "", "self.key", "self.pem", .{ .cert = "", .key = undefined, .time = 0, .field = "Approval" });
    try t.expectEqual(signature.Status.failed, r.sigs[0].trust.status); // self-signed
    try t.expectEqual(signature.Status.ok, r.sigs[0].integrity.status);
    const pos = std.mem.indexOf(u8, r.bytes, "Signature test document").?;
    r.bytes[pos] = 's';
    const doc = try Document.open(t.allocator, r.bytes, .{ .borrow = true });
    defer doc.deinit();
    const sigs = try signature.verify(doc, a, r.bytes, .{});
    try t.expect(sigs[0].broken());
}
