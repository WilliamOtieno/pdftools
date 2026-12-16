//! AcroForm fields: listing, pdftk-style dumps, filling from FDF/XFDF/JSON,
//! appearance generation and flattening.
//!
//! Fields and fill reports live in the document arena; `gpa` is only used
//! for temporaries. generateFdf/generateXfdf return gpa-owned bytes.
//!
//! Dumps and generated FDF follow pdftk-java 3.3.3, quirks included. Filling
//! follows iText's AcroFields.setField and TextField layout so flattened
//! output renders like pdftk's. Unlike pdftk, check boxes also accept
//! "Yes"/"On"/true/1 whatever their on-state is called, choice fields accept
//! display texts, and raw UTF-8 in FDF strings is read as UTF-8. Text is
//! encoded in the encoding of the field's font, as pdftk does; where that
//! encoding lacks characters WinAnsi has (é in a /Helv without /Encoding,
//! which is StandardEncoding), pdftk draws nothing for them, while here the
//! appearance uses the font's standard 14 counterpart in WinAnsiEncoding.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const obj = @import("object.zig");
const lexer = @import("lexer.zig");
const textstr = @import("textstr.zig");
const document = @import("document.zig");
const Document = document.Document;
const Object = obj.Object;
const Dict = obj.Dict;
const Array = obj.Array;
const Ref = obj.Ref;
const Stream = obj.Stream;

pub const fdf = @import("fdf.zig");
pub const std14 = @import("std14.zig");
const encodings = @import("encodings.zig");
const encnames = @import("render/encnames.zig");
const xfa = @import("xfa.zig");
const acrojs = @import("acrojs.zig");

pub const FieldValue = fdf.FieldValue;

pub const FillOptions = struct {
    /// Set /NeedAppearances true instead of relying only on generated appearances.
    need_appearances: bool = false,
    /// Flatten the form after filling (which removes an XFA form too).
    flatten: bool = false,
    /// Remove an XFA form (if any) once values were set, as pdftk's
    /// `drop_xfa` keyword and `pdftools fill --drop-xfa` do.
    drop_xfa: bool = false,
    /// Also write the values into the data of an XFA form, so viewers that
    /// show the XFA agree with the AcroForm. Names that match no AcroForm
    /// field fill XFA fields by SOM name (the only fields of an XFA-only
    /// form). Ignored with `drop_xfa` or `flatten`.
    update_xfa: bool = true,
    /// Run the form's scripts: the AcroForm's JavaScript (keystroke and
    /// validate scripts of the fields given, calculations, formats; see
    /// acrojs.zig), then those of an XFA form (calculations, validations;
    /// see xfascript.zig) once the values are in its data. In a hybrid
    /// form a widget's validate action gives way to its XFA field's
    /// validation.
    scripts: bool = true,
    /// Run an XFA form's scripts (pdftk's fill_form does not).
    xfa_scripts: bool = true,
    /// The time those scripts see, in milliseconds since 1970 (UTC).
    now: i64 = 0,
    /// An XFA field (a button) to click once the values are entered, by
    /// SOM path: its click event runs as when it is clicked in a viewer.
    click: ?[]const u8 = null,
    /// The AcroForm's script context, when it outlives the fill (the
    /// editor keeps one for each document); else the fill makes one.
    session: ?*acrojs.Session = null,
    /// The document's file name, as scripts see it (doc.documentFileName).
    file_name: []const u8 = "document.pdf",
    /// A user is there to answer the scripts' dialogs (the editor):
    /// see acrojs.Request.
    interactive: bool = false,
    answers: []const acrojs.Answer = &.{},
};

pub const FillReport = struct {
    /// Number of fields that received a value.
    filled: usize = 0,
    /// Names in the data that match no field.
    unknown: []const []const u8 = &.{},
    /// Fields that exist but cannot be filled (push buttons, signatures).
    skipped: []const []const u8 = &.{},
    /// An XFA form was removed.
    xfa_dropped: bool = false,
    /// The XFA form data was rewritten.
    xfa_updated: bool = false,
    /// The XFA form data could not be updated (it is left as it was).
    xfa_error: ?anyerror = null,
    /// Fields the form's scripts changed.
    calculated: usize = 0,
    /// Values the AcroForm's keystroke or validate scripts rejected (the
    /// fields keep their values).
    rejected: usize = 0,
    /// What the form's scripts reported (errors, failed validations,
    /// rejected values, messages).
    notes: []const xfa.Note = &.{},
    /// The XFA field given as `click` was found and clicked.
    clicked: bool = false,
    /// What the XFA form's scripts asked the viewer to do (import or
    /// export the data, print).
    requests: []const xfa.Request = &.{},
    /// The AcroForm scripts' dialogs and timers (interactive). With
    /// `script.ask` the document is to be dropped: see acrojs.Result.
    script: acrojs.Result = .{},
};

pub const Kind = enum {
    text,
    checkbox,
    radio,
    pushbutton,
    combo,
    list,
    signature,
    unknown,

    pub fn jsonName(k: Kind) []const u8 {
        return @tagName(k);
    }
};

pub const Justification = enum(u8) { left = 0, center = 1, right = 2 };

pub const Option = struct {
    /// Export value (what goes into /V).
    export_value: []const u8,
    /// Text shown to the user.
    display: []const u8,
};

pub const Widget = struct {
    ref: ?Ref = null,
    /// Zero-based page index, null when the widget is on no page.
    page: ?usize = null,
    /// Normalized [llx lly urx ury] in default user space.
    rect: [4]f64 = .{ 0, 0, 0, 0 },
    flags: u32 = 0,
    /// Button widgets: the on-state appearance name.
    on_state: ?[]const u8 = null,
    /// Current appearance state (/AS).
    appearance_state: ?[]const u8 = null,
    /// MK /R rotation (0, 90, 180, 270).
    rotation: u16 = 0,

    pub fn hidden(w: Widget) bool {
        return w.flags & 2 != 0;
    }
};

pub const Field = struct {
    /// Fully qualified name ("person.name.first"), UTF-8.
    name: []const u8,
    /// /TU (tooltip / alternate name).
    alt_name: ?[]const u8 = null,
    /// /TM (export mapping name).
    mapping_name: ?[]const u8 = null,
    kind: Kind = .unknown,
    /// pdftk FieldType: "Text", "Button", "Choice", "Signature" or "".
    type_name: []const u8 = "",
    flags: u32 = 0,
    /// First value (UTF-8 text, or the state/export name for buttons).
    value: ?[]const u8 = null,
    /// All values (several for multi-select list boxes).
    values: []const []const u8 = &.{},
    default_value: ?[]const u8 = null,
    /// Choice options / button export values (/Opt).
    options: []const Option = &.{},
    /// Button on-states (appearance names other than Off), widget order.
    states: []const []const u8 = &.{},
    justification: Justification = .left,
    max_len: ?u32 = null,
    /// /DA and its parsed font, size (0 = auto) and colour.
    da: ?[]const u8 = null,
    font_name: ?[]const u8 = null,
    font_size: f64 = 0,
    /// Text color as RGB 0..1.
    text_color: [3]f64 = .{ 0, 0, 0 },
    widgets: []const Widget = &.{},
    ref: ?Ref = null,

    pub fn readOnly(f: Field) bool {
        return f.flags & ff_read_only != 0;
    }
    pub fn required(f: Field) bool {
        return f.flags & ff_required != 0;
    }
    pub fn multiline(f: Field) bool {
        return f.kind == .text and f.flags & ff_multiline != 0;
    }
    pub fn password(f: Field) bool {
        return f.kind == .text and f.flags & ff_password != 0;
    }
    pub fn comb(f: Field) bool {
        return f.kind == .text and f.flags & ff_comb != 0;
    }
    pub fn multiSelect(f: Field) bool {
        return f.kind == .list and f.flags & ff_multi_select != 0;
    }
    pub fn editable(f: Field) bool {
        return f.kind == .combo and f.flags & ff_edit != 0;
    }
};

// Field flags (ISO 32000 12.7.3.1, 12.7.4).
pub const ff_read_only: u32 = 1 << 0;
pub const ff_required: u32 = 1 << 1;
pub const ff_no_export: u32 = 1 << 2;
pub const ff_multiline: u32 = 1 << 12;
pub const ff_password: u32 = 1 << 13;
pub const ff_no_toggle_to_off: u32 = 1 << 14;
pub const ff_radio: u32 = 1 << 15;
pub const ff_pushbutton: u32 = 1 << 16;
pub const ff_combo: u32 = 1 << 17;
pub const ff_edit: u32 = 1 << 18;
pub const ff_sort: u32 = 1 << 19;
pub const ff_file_select: u32 = 1 << 20;
pub const ff_multi_select: u32 = 1 << 21;
pub const ff_do_not_spell_check: u32 = 1 << 22;
pub const ff_do_not_scroll: u32 = 1 << 23;
pub const ff_comb: u32 = 1 << 24;
pub const ff_radios_in_unison: u32 = 1 << 25;

// Annotation flags.
const af_hidden: i64 = 2;
const af_print: i64 = 4;

const Error = document.Error || Writer.Error;

fn oom(err: anytype) error{OutOfMemory} {
    _ = err catch {};
    return error.OutOfMemory;
}

/// Decode a PDF text string the way iText's PdfString.toUnicodeString does
/// (UTF-16BE with BOM, else PDFDocEncoding where 0x18..0x1F stay control
/// characters), plus PDF 2.0 UTF-8 strings with a BOM.
pub fn decodeText(alloc: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (textstr.isUtf16(bytes)) return textstr.toUtf8(alloc, bytes);
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) return bytes[3..];
    var plain = true;
    for (bytes) |b| if (b >= 0x80) {
        plain = false;
        break;
    };
    if (plain) return bytes;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(alloc, bytes.len + 8);
    for (bytes) |b| {
        var cp: u21 = b;
        if (b >= 0x80 and b <= 0xA0) cp = if (b == 0x9F) 0xFFFD else textstr.pdfDocToCodepoint(b);
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch 0;
        try out.appendSlice(alloc, buf[0..n]);
    }
    return out.toOwnedSlice(alloc);
}

/// Bytes of a PDF name as text: UTF-8 if valid, else Latin-1.
fn nameText(alloc: Allocator, n: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(n)) return n;
    return latin1ToUtf8(alloc, n);
}

fn latin1ToUtf8(alloc: Allocator, n: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (n) |b| {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(b, &buf) catch unreachable;
        try out.appendSlice(alloc, buf[0..len]);
    }
    return out.toOwnedSlice(alloc);
}

/// Java's (int) cast of a double: truncation, saturating.
fn javaInt(v: f64) i32 {
    if (std.math.isNan(v)) return 0;
    if (v >= 2147483647.0) return std.math.maxInt(i32);
    if (v <= -2147483648.0) return std.math.minInt(i32);
    return @intFromFloat(@trunc(v));
}

/// Java Integer.parseInt.
fn javaParseInt(s: []const u8) ?i32 {
    if (s.len == 0) return null;
    var i: usize = 0;
    if (s[0] == '+' or s[0] == '-') {
        if (s.len == 1) return null;
        i = 1;
    }
    for (s[i..]) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i32, s, 10) catch null;
}

/// Java String.hashCode of UTF-8 text (over UTF-16 code units).
fn javaStringHash(utf8: []const u8) i32 {
    var h: i32 = 0;
    const view = std.unicode.Utf8View.init(utf8) catch {
        for (utf8) |b| h = h *% 31 +% @as(i32, b);
        return h;
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            h = h *% 31 +% @as(i32, @intCast(0xD800 + (v >> 10)));
            h = h *% 31 +% @as(i32, @intCast(0xDC00 + (v & 0x3FF)));
        } else h = h *% 31 +% @as(i32, @intCast(cp));
    }
    return h;
}

/// iText PdfName.hashCode for a name with raw bytes `raw` (hashes the
/// encoded form including the leading slash).
fn pdfNameHash(raw: []const u8) i32 {
    var h: i32 = '/';
    const hex = "0123456789abcdef";
    for (raw) |c| {
        const special = switch (c) {
            ' ', '%', '(', ')', '<', '>', '[', ']', '{', '}', '/', '#' => true,
            else => c < 32 or c > 126,
        };
        if (special) {
            h = h *% 31 +% '#';
            h = h *% 31 +% @as(i32, hex[c >> 4]);
            h = h *% 31 +% @as(i32, hex[c & 15]);
        } else h = h *% 31 +% @as(i32, c);
    }
    return h;
}

/// Iteration order of a java.util.HashMap after inserting keys with the
/// given hashes (distinct keys, insertion order). Returns indices.
fn javaHashOrder(gpa: Allocator, hashes: []const i32) ![]usize {
    var cap: usize = 16;
    var counts: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    defer counts.deinit(gpa);
    for (hashes, 0..) |h, n| {
        const b = spreadIndex(h, cap);
        const gop = try counts.getOrPut(gpa, b);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
        var grow = false;
        if (gop.value_ptr.* > 8 and cap < 64) grow = true; // treeifyBin resizes small tables
        if (grow) cap *= 2;
        if (n + 1 > cap * 3 / 4) cap *= 2;
        if (grow or n + 1 > cap * 3 / 8) {
            // Recount buckets for the (possibly) new capacity.
            counts.clearRetainingCapacity();
            for (hashes[0 .. n + 1]) |h2| {
                const g2 = try counts.getOrPut(gpa, spreadIndex(h2, cap));
                if (!g2.found_existing) g2.value_ptr.* = 0;
                g2.value_ptr.* += 1;
            }
        }
    }
    const idx = try gpa.alloc(usize, hashes.len);
    for (idx, 0..) |*p, i| p.* = i;
    const Ctx = struct {
        hashes: []const i32,
        cap: usize,
        fn lt(c: @This(), a: usize, b: usize) bool {
            const ba = spreadIndex(c.hashes[a], c.cap);
            const bb = spreadIndex(c.hashes[b], c.cap);
            if (ba != bb) return ba < bb;
            return a < b;
        }
    };
    std.mem.sort(usize, idx, Ctx{ .hashes = hashes, .cap = cap }, Ctx.lt);
    return idx;
}

fn spreadIndex(h: i32, cap: usize) usize {
    const u: u32 = @bitCast(h);
    const spread = u ^ (u >> 16);
    return @as(usize, spread) & (cap - 1);
}

// pdftk dump_data_fields

const DumpField = struct {
    ft: []const u8 = "",
    tt: []const u8 = "",
    tu: []const u8 = "",
    ff: i32 = 0,
    vv: std.ArrayList([]const u8) = .empty,
    dv: []const u8 = "",
    qq: i32 = 0,
    ds: []const u8 = "",
    rv: []const u8 = "",
    maxlen: i32 = 0,
    have_option_list: bool = false,
    states: std.ArrayList([]const u8) = .empty,
    svd: std.ArrayList([2][]const u8) = .empty,

    fn clone(f: *const DumpField, a: Allocator) !DumpField {
        var c = f.*;
        c.vv = .empty;
        try c.vv.appendSlice(a, f.vv.items);
        c.states = .empty;
        try c.states.appendSlice(a, f.states.items);
        c.svd = .empty;
        try c.svd.appendSlice(a, f.svd.items);
        return c;
    }

    fn addUnique(list: *std.ArrayList([]const u8), a: Allocator, s: []const u8) !void {
        for (list.items) |e| if (std.mem.eql(u8, e, s)) return;
        try list.append(a, s);
    }

    fn interpretValue(f: *const DumpField, v: []const u8) []const u8 {
        if (std.mem.eql(u8, f.ft, "Button") and f.have_option_list) {
            if (javaParseInt(v)) |i| {
                if (i >= 0 and @as(usize, @intCast(i)) < f.states.items.len) return f.states.items[@intCast(i)];
            }
        }
        return v;
    }
};

const DumpCtx = struct {
    doc: *Document,
    a: Allocator,
    gpa: Allocator,
    w: *Writer,
    utf8: bool,
    /// Work done so far (see `dump_budget`).
    spent: usize = 0,

    /// Cap on kid visits (weighted by their allocations) plus field-name
    /// bytes built: a hierarchy that lists the same kids many times at every
    /// level would otherwise take exponential time and memory.
    const dump_budget: usize = 64 << 20;

    /// Escape text for output: pdftk writes UTF-8 as-is in utf8 mode, else
    /// XML 1.0 escapes with numeric entities for everything >= U+007F.
    fn esc(c: *DumpCtx, text: []const u8) ![]const u8 {
        if (c.utf8) return text;
        var out: std.ArrayList(u8) = .empty;
        const view = std.unicode.Utf8View.init(text) catch return latin1Escape(c, text);
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| try escCodepoint(c.a, &out, cp);
        return out.toOwnedSlice(c.a);
    }

    fn latin1Escape(c: *DumpCtx, text: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (text) |b| try escCodepoint(c.a, &out, b);
        return out.toOwnedSlice(c.a);
    }

    fn escCodepoint(a: Allocator, out: *std.ArrayList(u8), cp: u21) !void {
        switch (cp) {
            '&' => try out.appendSlice(a, "&amp;"),
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            '"' => try out.appendSlice(a, "&quot;"),
            '\'' => try out.appendSlice(a, "&apos;"),
            0...8, 0x0B, 0x0C, 0x0E...0x1F, 0xFFFE, 0xFFFF, 0xD800...0xDFFF => {},
            else => if (cp >= 0x7F) {
                var buf: [16]u8 = undefined;
                try out.appendSlice(a, std.fmt.bufPrint(&buf, "&#{d};", .{cp}) catch unreachable);
            } else try out.append(a, @intCast(cp)),
        }
    }

    fn pdfString(c: *DumpCtx, bytes: []const u8) ![]const u8 {
        return c.esc(try decodeText(c.a, bytes));
    }

    /// PdfName.decodeName gives one char per byte (Latin-1).
    fn pdfName(c: *DumpCtx, raw: []const u8) ![]const u8 {
        if (c.utf8) return latin1ToUtf8(c.a, raw);
        return c.latin1Escape(raw);
    }

    fn stringOrName(c: *DumpCtx, o: Object) !?[]const u8 {
        return switch (o) {
            .string => |s| try c.pdfString(s.bytes),
            .name => |n| try c.pdfName(n),
            else => null,
        };
    }

    fn number(c: *DumpCtx, d: *const Dict, key: []const u8) !?i32 {
        const v = (try c.doc.getObj(d, key)) orelse return null;
        const f = v.asNumber() orelse return null;
        return javaInt(f);
    }

    fn addApStates(c: *DumpCtx, acc: *DumpField, ap: *const Dict, key: []const u8) !void {
        const v = (try c.doc.getObj(ap, key)) orelse return;
        const d = switch (v) {
            .dict => |d| d,
            else => return,
        };
        const hashes = try c.gpa.alloc(i32, d.entries.items.len);
        defer c.gpa.free(hashes);
        for (d.entries.items, 0..) |e, i| hashes[i] = pdfNameHash(e.key);
        const order = try javaHashOrder(c.gpa, hashes);
        defer c.gpa.free(order);
        for (order) |i| {
            const k = d.entries.items[i].key;
            if (!acc.have_option_list or std.mem.eql(u8, k, "Off")) {
                try DumpField.addUnique(&acc.states, c.a, try c.pdfName(k));
            }
        }
    }

    fn addOptions(c: *DumpCtx, acc: *DumpField, opts: *const Array) !void {
        for (opts.items) |item| {
            const r = try c.doc.resolve(item);
            switch (r) {
                .null => continue,
                .string => |s| try DumpField.addUnique(&acc.states, c.a, try c.pdfString(s.bytes)),
                .array => |arr| {
                    var pair: [2][]const u8 = undefined;
                    var n: usize = 0;
                    for (arr.items) |e| switch (e) {
                        .string => |s| {
                            if (n < 2) pair[n] = try c.pdfString(s.bytes);
                            n += 1;
                        },
                        else => {},
                    };
                    if (n != 2) continue;
                    var dup = false;
                    for (acc.svd.items) |p| {
                        if (std.mem.eql(u8, p[0], pair[0]) and std.mem.eql(u8, p[1], pair[1])) dup = true;
                    }
                    if (!dup) try acc.svd.append(c.a, pair);
                },
                else => {},
            }
        }
    }

    fn output(c: *DumpCtx, f: *const DumpField) !void {
        const w = c.w;
        try w.writeAll("---\n");
        try w.print("FieldType: {s}\nFieldName: {s}\n", .{ f.ft, f.tt });
        if (f.tu.len > 0) try w.print("FieldNameAlt: {s}\n", .{f.tu});
        try w.print("FieldFlags: {d}\n", .{f.ff});
        for (f.vv.items) |v| try w.print("FieldValue: {s}\n", .{f.interpretValue(v)});
        if (f.dv.len > 0) try w.print("FieldValueDefault: {s}\n", .{f.interpretValue(f.dv)});
        switch (f.qq) {
            0 => try w.writeAll("FieldJustification: Left\n"),
            1 => try w.writeAll("FieldJustification: Center\n"),
            2 => try w.writeAll("FieldJustification: Right\n"),
            else => try w.print("FieldJustification: {d}\n", .{f.qq}),
        }
        if (f.ds.len > 0) try w.print("FieldStyleDefault: {s}\n", .{f.ds});
        if (f.rv.len > 0) {
            try w.writeAll("FieldValueRichText: ");
            try w.writeAll(f.rv);
            try w.writeByte('\n');
        }
        if (f.maxlen > 0) try w.print("FieldMaxLength: {d}\n", .{f.maxlen});
        for (f.states.items) |s| try w.print("FieldStateOption: {s}\n", .{s});
        for (f.svd.items) |p| try w.print("FieldStateOption: {s}\nFieldStateOptionDisplay: {s}\n", .{ p[0], p[1] });
    }

    /// pdftk-java's report.ReportAcroFormFields.
    fn walk(c: *DumpCtx, kids: *const Array, acc: *DumpField, depth: usize) Error!bool {
        if (depth > 64) return false;
        const prev = try acc.clone(c.a);
        var ret = false;
        for (kids.items) |item| {
            c.spent += 256;
            if (c.spent > dump_budget) return ret;
            const kid = switch (try c.doc.resolve(item)) {
                .dict => |d| d,
                else => continue,
            };
            if (kid.get("FT") != null) {
                if (try c.doc.getObj(kid, "FT")) |ftv| if (ftv.asName()) |ft| {
                    if (std.mem.eql(u8, ft, "Btn")) {
                        acc.ft = "Button";
                    } else if (std.mem.eql(u8, ft, "Tx")) {
                        acc.ft = "Text";
                    } else if (std.mem.eql(u8, ft, "Ch")) {
                        acc.ft = "Choice";
                    } else if (std.mem.eql(u8, ft, "Sig")) {
                        acc.ft = "Signature";
                    }
                };
            }
            if (kid.get("T") != null) {
                if (try c.doc.getObj(kid, "T")) |tv| if (tv.asString()) |t| {
                    const part = try c.pdfString(t);
                    c.spent += acc.tt.len + part.len;
                    if (c.spent > dump_budget) return ret;
                    acc.tt = if (acc.tt.len > 0) try std.mem.concat(c.a, u8, &.{ acc.tt, ".", part }) else part;
                };
            }
            if (kid.get("TU") != null) {
                if (try c.doc.getObj(kid, "TU")) |tv| if (tv.asString()) |t| {
                    acc.tu = try c.pdfString(t);
                };
            } else acc.tu = "";
            if (kid.get("Ff") != null) {
                if (try c.number(kid, "Ff")) |n| acc.ff = n;
            }
            if (kid.get("V")) |vraw| {
                const v = try c.doc.resolve(vraw);
                if (v == .null) continue; // pdftk quirk: skips the rest of this kid
                if (try c.stringOrName(v)) |s| {
                    try DumpField.addUnique(&acc.vv, c.a, s);
                } else if (v.asArray()) |arr| {
                    for (arr.items) |e| {
                        if (try c.stringOrName(try c.doc.resolve(e))) |s| try DumpField.addUnique(&acc.vv, c.a, s);
                    }
                }
            }
            if (kid.get("DV")) |dvraw| {
                if (try c.stringOrName(try c.doc.resolve(dvraw))) |s| acc.dv = s;
            }
            if (kid.get("Q") != null) {
                if (try c.number(kid, "Q")) |n| acc.qq = n;
            }
            if (kid.get("DS") != null) {
                if (try c.doc.getObj(kid, "DS")) |v| if (v.asString()) |s| {
                    acc.ds = try c.pdfString(s);
                };
            } else acc.ds = "";
            if (kid.get("RV") != null) {
                if (try c.doc.getObj(kid, "RV")) |v| switch (v) {
                    .string => |s| acc.rv = try c.pdfString(s.bytes),
                    .stream => |s| acc.rv = s.data,
                    else => {},
                };
            } else acc.rv = "";
            if (kid.get("MaxLen") != null) {
                if (try c.number(kid, "MaxLen")) |n| acc.maxlen = n;
            }
            if (kid.get("Opt") != null) {
                if (try c.doc.getArray(kid, "Opt")) |opts| {
                    acc.have_option_list = true;
                    try c.addOptions(acc, opts);
                }
            }
            if (kid.get("AP") != null) {
                if (try c.doc.getObj(kid, "AP")) |apv| if (apv == .dict) {
                    try c.addApStates(acc, apv.dict, "N");
                    try c.addApStates(acc, apv.dict, "D");
                    try c.addApStates(acc, apv.dict, "R");
                };
            }
            if (kid.get("Kids") != null) {
                if (try c.doc.getArray(kid, "Kids")) |kk| {
                    const kids_ret = try c.walk(kk, acc, depth + 1);
                    if (!kids_ret and kid.contains("T")) try c.output(acc);
                    acc.* = try prev.clone(c.a);
                    ret = ret or kids_ret;
                }
            } else if (kid.contains("T")) {
                try c.output(acc);
                acc.* = try prev.clone(c.a);
                ret = true;
            }
        }
        return ret;
    }
};

/// Write the form fields in pdftk's `dump_data_fields` format
/// (`dump_data_fields_utf8` when `utf8` is true).
pub fn dumpDataFields(doc: *Document, gpa: Allocator, w: *Writer, utf8: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var c: DumpCtx = .{ .doc = doc, .a = arena.allocator(), .gpa = gpa, .w = w, .utf8 = utf8 };
    const cat = try doc.catalog();
    const af = (try doc.getDict(cat, "AcroForm")) orelse return;
    const fields = (try doc.getArray(af, "Fields")) orelse return;
    var acc: DumpField = .{};
    _ = try c.walk(fields, &acc, 0);
}

/// Write `fields` (e.g. those of an XFA-only form, see xfa.listFields) in
/// the `dump_data_fields` layout. Buttons list their on-states and Off,
/// choices their export values (and display texts where they differ).
pub fn writeDumpFields(gpa: Allocator, w: *Writer, fields: []const Field, utf8: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var c: DumpCtx = .{ .doc = undefined, .a = arena.allocator(), .gpa = gpa, .w = w, .utf8 = utf8 };
    for (fields) |f| {
        try w.print("---\nFieldType: {s}\nFieldName: {s}\n", .{ f.type_name, try c.esc(f.name) });
        if (f.alt_name) |t| try w.print("FieldNameAlt: {s}\n", .{try c.esc(t)});
        try w.print("FieldFlags: {d}\n", .{f.flags});
        for (f.values) |v| try w.print("FieldValue: {s}\n", .{try c.esc(v)});
        if (f.default_value) |d| try w.print("FieldValueDefault: {s}\n", .{try c.esc(d)});
        try w.print("FieldJustification: {s}\n", .{switch (f.justification) {
            .left => "Left",
            .center => "Center",
            .right => "Right",
        }});
        if (f.max_len) |n| try w.print("FieldMaxLength: {d}\n", .{n});
        for (f.states) |s| try w.print("FieldStateOption: {s}\n", .{try c.esc(s)});
        if (f.kind == .checkbox or f.kind == .radio) try w.writeAll("FieldStateOption: Off\n");
        for (f.options) |o| {
            try w.print("FieldStateOption: {s}\n", .{try c.esc(o.export_value)});
            if (!std.mem.eql(u8, o.display, o.export_value)) try w.print("FieldStateOptionDisplay: {s}\n", .{try c.esc(o.display)});
        }
    }
}

// Field model: widgets found on pages, grouped by fully qualified name
// (as iText's AcroFields does), plus widget-less fields from /Fields.

const WidgetInfo = struct {
    dict: *Dict,
    ref: ?Ref,
    page: ?usize,
};

const Item = struct {
    name: []const u8,
    /// Nearest ancestor-or-self of the first widget that has a /T.
    value_dict: *Dict,
    value_ref: ?Ref,
    widgets: std.ArrayList(WidgetInfo) = .empty,
    tree_index: usize = std.math.maxInt(usize),
    insert_index: usize = 0,
    /// Index in Model.items.
    position: usize = 0,
};

const Model = struct {
    doc: *Document,
    a: Allocator,
    acroform: ?*Dict,
    items: std.ArrayList(*Item) = .empty,
    by_name: std.StringHashMapUnmanaged(*Item) = .empty,

    /// Inheritable attribute lookup: widget/field chain, then AcroForm.
    fn inherit(m: *const Model, start: *const Dict, key: []const u8) !?Object {
        var cur: ?*const Dict = start;
        var depth: usize = 0;
        while (cur) |d| : (depth += 1) {
            if (depth > 64) break;
            if (try m.doc.getObj(d, key)) |v| return v;
            cur = try m.doc.getDict(d, "Parent");
        }
        if (m.acroform) |af| return m.doc.getObj(af, key);
        return null;
    }

    /// Lookup up the field chain only (no AcroForm defaults).
    fn inheritField(m: *const Model, start: *const Dict, key: []const u8) !?Object {
        var cur: ?*const Dict = start;
        var depth: usize = 0;
        while (cur) |d| : (depth += 1) {
            if (depth > 64) break;
            if (try m.doc.getObj(d, key)) |v| return v;
            cur = try m.doc.getDict(d, "Parent");
        }
        return null;
    }

    fn base(it: *const Item) *const Dict {
        return if (it.widgets.items.len > 0) it.widgets.items[0].dict else it.value_dict;
    }

    fn fieldType(m: *const Model, it: *const Item) !?[]const u8 {
        const v = (try m.inheritField(base(it), "FT")) orelse return null;
        return v.asName();
    }

    fn fieldFlags(m: *const Model, it: *const Item) !u32 {
        const v = (try m.inheritField(base(it), "Ff")) orelse return 0;
        const n = v.asNumber() orelse return 0;
        return @bitCast(javaInt(n));
    }

    fn kind(m: *const Model, it: *const Item) !Kind {
        const ft = (try m.fieldType(it)) orelse return .unknown;
        const ff = try m.fieldFlags(it);
        if (std.mem.eql(u8, ft, "Tx")) return .text;
        if (std.mem.eql(u8, ft, "Btn")) {
            if (ff & ff_pushbutton != 0) return .pushbutton;
            if (ff & ff_radio != 0) return .radio;
            return .checkbox;
        }
        if (std.mem.eql(u8, ft, "Ch")) return if (ff & ff_combo != 0) .combo else .list;
        if (std.mem.eql(u8, ft, "Sig")) return .signature;
        return .unknown;
    }

    fn addItem(m: *Model, name: []const u8, value_dict: *Dict, value_ref: ?Ref) !*Item {
        if (m.by_name.get(name)) |it| return it;
        const it = try m.a.create(Item);
        it.* = .{ .name = name, .value_dict = value_dict, .value_ref = value_ref, .insert_index = m.items.items.len };
        try m.items.append(m.a, it);
        try m.by_name.put(m.a, name, it);
        return it;
    }
};

fn isWidgetDict(d: *const Dict) bool {
    if (d.getName("Subtype")) |st| return std.mem.eql(u8, st, "Widget");
    return false;
}

fn buildModel(doc: *Document, a: Allocator) !Model {
    var m: Model = .{ .doc = doc, .a = a, .acroform = null };
    const cat = try doc.catalog();
    m.acroform = try doc.getDict(cat, "AcroForm");
    const af = m.acroform orelse return m;

    // 1. Widgets on pages, in page / annotation order (iText's order).
    const n_pages = try doc.pageCount();
    for (0..n_pages) |pi| {
        const page = try doc.pageDict(pi);
        const annots = (try doc.getArray(page, "Annots")) orelse continue;
        for (annots.items) |entry| {
            const d = switch (try doc.resolve(entry)) {
                .dict => |d| d,
                else => continue,
            };
            if (!isWidgetDict(d)) continue;
            var parts: std.ArrayList([]const u8) = .empty;
            var value: ?*Dict = null;
            var value_ref: ?Ref = null;
            var cur: ?*Dict = d;
            var cur_ref: ?Ref = entry.asRef();
            var depth: usize = 0;
            while (cur) |cd| : (depth += 1) {
                if (depth > 64) break;
                if (try doc.getObj(cd, "T")) |tv| if (tv.asString()) |t| {
                    try parts.append(a, try decodeText(a, t));
                    if (value == null) {
                        value = cd;
                        value_ref = cur_ref;
                    }
                };
                const pv = cd.get("Parent") orelse break;
                cur_ref = pv.asRef();
                cur = (try doc.resolve(pv)).asDict();
            }
            if (parts.items.len == 0) continue;
            std.mem.reverse([]const u8, parts.items);
            const name = try std.mem.join(a, ".", parts.items);
            const it = try m.addItem(name, value orelse d, if (value != null) value_ref else entry.asRef());
            try it.widgets.append(a, .{ .dict = d, .ref = entry.asRef(), .page = pi });
        }
    }

    // 2. The /Fields tree: natural order, and fields without page widgets.
    const fields = (try doc.getArray(af, "Fields")) orelse return m;
    var visited: std.AutoHashMapUnmanaged(usize, void) = .empty;
    var counter: usize = 0;
    try walkTree(&m, fields, "", &visited, &counter, 0);

    std.mem.sort(*Item, m.items.items, {}, struct {
        fn lt(_: void, x: *Item, y: *Item) bool {
            if (x.tree_index != y.tree_index) return x.tree_index < y.tree_index;
            return x.insert_index < y.insert_index;
        }
    }.lt);
    for (m.items.items, 0..) |it, i| it.position = i;
    return m;
}

fn walkTree(m: *Model, kids: *const Array, prefix: []const u8, visited: *std.AutoHashMapUnmanaged(usize, void), counter: *usize, depth: usize) !void {
    if (depth > 64) return;
    const doc = m.doc;
    for (kids.items) |entry| {
        const d = switch (try doc.resolve(entry)) {
            .dict => |d| d,
            else => continue,
        };
        const gop = try visited.getOrPut(m.a, @intFromPtr(d));
        if (gop.found_existing) continue;
        var name = prefix;
        var has_t = false;
        if (try doc.getObj(d, "T")) |tv| if (tv.asString()) |t| {
            const part = try decodeText(m.a, t);
            name = if (prefix.len > 0) try std.mem.concat(m.a, u8, &.{ prefix, ".", part }) else part;
            has_t = true;
        };
        var sub = try doc.getArray(d, "Kids");
        // A Kids array shared with an earlier node adds nothing new; shared
        // by thousands of fields it was scanned and copied for each.
        if (sub) |sk| if ((try visited.getOrPut(m.a, @intFromPtr(sk))).found_existing) {
            sub = null;
        };
        var child_fields = false;
        if (sub) |sk| for (sk.items) |k| {
            if ((try doc.resolve(k)).asDict()) |kd| {
                if (kd.contains("T") or kd.contains("Kids") or !isWidgetDict(kd) and !kd.contains("Rect")) child_fields = true;
            }
        };
        if (child_fields) {
            try walkTree(m, sub.?, name, visited, counter, depth + 1);
            continue;
        }
        if (!has_t) continue;
        // Terminal field.
        const it = if (m.by_name.get(name)) |existing| existing else blk: {
            const it = try m.addItem(name, d, entry.asRef());
            if (isWidgetDict(d) or d.contains("Rect")) try it.widgets.append(m.a, .{ .dict = d, .ref = entry.asRef(), .page = null });
            if (sub) |sk| for (sk.items) |k| {
                if ((try doc.resolve(k)).asDict()) |kd| try it.widgets.append(m.a, .{ .dict = kd, .ref = k.asRef(), .page = null });
            };
            break :blk it;
        };
        if (it.tree_index == std.math.maxInt(usize)) {
            it.tree_index = counter.*;
            counter.* += 1;
        }
    }
}

/// Appearance states of a widget's /AP /N (or /D) dictionary.
fn apStateDict(doc: *Document, w: *const Dict) !?*Dict {
    const ap = (try doc.getDict(w, "AP")) orelse return null;
    if (try doc.getObj(ap, "N")) |n| if (n == .dict) return n.dict;
    if (try doc.getObj(ap, "D")) |n| if (n == .dict) return n.dict;
    return null;
}

fn widgetOnState(doc: *Document, w: *const Dict) !?[]const u8 {
    const states = (try apStateDict(doc, w)) orelse return null;
    for (states.entries.items) |e| {
        if (!std.mem.eql(u8, e.key, "Off")) return e.key;
    }
    return null;
}

fn widgetHasState(doc: *Document, w: *const Dict, state: []const u8) !bool {
    const ap = (try doc.getDict(w, "AP")) orelse return false;
    const n = (try doc.getObj(ap, "N")) orelse return false;
    return switch (n) {
        .dict => |d| d.contains(state),
        else => false,
    };
}

// listFields

fn optionsOf(doc: *Document, a: Allocator, arr: *const Array) ![]const Option {
    var out: std.ArrayList(Option) = .empty;
    for (arr.items) |item| switch (try doc.resolve(item)) {
        .string => |s| {
            const t = try decodeText(a, s.bytes);
            try out.append(a, .{ .export_value = t, .display = t });
        },
        .array => |pair| {
            if (pair.items.len == 0) continue;
            const e = (try doc.resolve(pair.items[0])).asString() orelse continue;
            const ev = try decodeText(a, e);
            var dv = ev;
            if (pair.items.len > 1) if ((try doc.resolve(pair.items[1])).asString()) |s| {
                dv = try decodeText(a, s);
            };
            try out.append(a, .{ .export_value = ev, .display = dv });
        },
        else => {},
    };
    return out.toOwnedSlice(a);
}

fn valueStrings(doc: *Document, a: Allocator, v: Object) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    switch (v) {
        .string => |s| try out.append(a, try decodeText(a, s.bytes)),
        .name => |n| try out.append(a, try nameText(a, n)),
        .array => |arr| for (arr.items) |e| switch (try doc.resolve(e)) {
            .string => |s| try out.append(a, try decodeText(a, s.bytes)),
            .name => |n| try out.append(a, try nameText(a, n)),
            else => {},
        },
        .stream => |s| try out.append(a, doc.decodeStream(s) catch s.data),
        else => {},
    }
    return out.toOwnedSlice(a);
}

/// List the terminal form fields, in /Fields order, with their widgets.
/// All memory belongs to the document arena.
pub fn listFields(doc: *Document, gpa: Allocator) ![]Field {
    _ = gpa;
    const a = doc.allocator();
    var m = try buildModel(doc, a);
    var out: std.ArrayList(Field) = .empty;
    for (m.items.items) |it| {
        const b = Model.base(it);
        var f: Field = .{ .name = it.name, .ref = it.value_ref };
        f.kind = try m.kind(it);
        f.type_name = if (try m.fieldType(it)) |ft| blk: {
            if (std.mem.eql(u8, ft, "Tx")) break :blk "Text";
            if (std.mem.eql(u8, ft, "Btn")) break :blk "Button";
            if (std.mem.eql(u8, ft, "Ch")) break :blk "Choice";
            if (std.mem.eql(u8, ft, "Sig")) break :blk "Signature";
            break :blk "";
        } else "";
        f.flags = try m.fieldFlags(it);
        if (try doc.getString(it.value_dict, "TU")) |s| f.alt_name = try decodeText(a, s);
        if (try doc.getString(it.value_dict, "TM")) |s| f.mapping_name = try decodeText(a, s);
        if (try m.inheritField(b, "V")) |v| {
            f.values = try valueStrings(doc, a, v);
            if (f.values.len > 0) f.value = f.values[0];
        }
        if (try m.inheritField(b, "DV")) |v| {
            const dv = try valueStrings(doc, a, v);
            if (dv.len > 0) f.default_value = dv[0];
        }
        if (try m.inheritField(b, "Opt")) |v| if (v.asArray()) |arr| {
            f.options = try optionsOf(doc, a, arr);
        };
        if (try m.inherit(b, "Q")) |v| if (v.asInt()) |q| {
            f.justification = switch (q) {
                1 => .center,
                2 => .right,
                else => .left,
            };
        };
        if (try m.inheritField(b, "MaxLen")) |v| if (v.asInt()) |n| {
            if (n >= 0) f.max_len = @intCast(@min(n, std.math.maxInt(u32)));
        };
        if (try m.inherit(b, "DA")) |v| if (v.asString()) |da| {
            f.da = da;
            const info = parseDa(a, da);
            f.font_name = info.font;
            f.font_size = info.size;
            f.text_color = info.rgb;
        };
        var widgets: std.ArrayList(Widget) = .empty;
        var states: std.ArrayList([]const u8) = .empty;
        for (it.widgets.items) |wi| {
            var w: Widget = .{ .ref = wi.ref, .page = wi.page };
            if (try doc.getRect(wi.dict, "Rect")) |r| w.rect = r;
            if (try doc.getInt(wi.dict, "F")) |fl| w.flags = @truncate(@as(u64, @bitCast(fl)));
            if (try doc.getName(wi.dict, "AS")) |as| w.appearance_state = try nameText(a, as);
            if (try doc.getDict(wi.dict, "MK")) |mk| if (try doc.getInt(mk, "R")) |r| {
                w.rotation = @intCast(@mod(@divTrunc(r, 90) * 90, 360));
            };
            if (f.kind == .checkbox or f.kind == .radio) {
                if (try widgetOnState(doc, wi.dict)) |s| {
                    const st = try nameText(a, s);
                    w.on_state = st;
                    var seen = false;
                    for (states.items) |e| if (std.mem.eql(u8, e, st)) {
                        seen = true;
                    };
                    if (!seen) try states.append(a, st);
                }
            }
            try widgets.append(a, w);
        }
        f.widgets = try widgets.toOwnedSlice(a);
        f.states = try states.toOwnedSlice(a);
        try out.append(a, f);
    }
    return out.toOwnedSlice(a);
}

fn writeJsonString(w: *Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => if (c < 0x20) try w.print("\\u{x:0>4}", .{c}) else try w.writeByte(c),
    };
    try w.writeByte('"');
}

fn writeJsonOptString(w: *Writer, s: ?[]const u8) !void {
    if (s) |v| try writeJsonString(w, v) else try w.writeAll("null");
}

fn writeJsonNumber(w: *Writer, f: f64) !void {
    try obj.writeReal(w, f);
}

/// JSON array describing `fields` (for the web UI and `fields --json`).
pub fn writeFieldsJson(w: *Writer, fields: []const Field) !void {
    try w.writeAll("[");
    for (fields, 0..) |f, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("\n  {\"name\": ");
        try writeJsonString(w, f.name);
        try w.writeAll(", \"alt_name\": ");
        try writeJsonOptString(w, f.alt_name);
        try w.writeAll(", \"type\": ");
        try writeJsonString(w, f.type_name);
        try w.writeAll(", \"kind\": ");
        try writeJsonString(w, f.kind.jsonName());
        try w.print(", \"flags\": {d}, \"read_only\": {}, \"required\": {}", .{ f.flags, f.readOnly(), f.required() });
        try w.print(", \"multiline\": {}, \"password\": {}, \"comb\": {}, \"multi_select\": {}, \"editable\": {}", .{ f.multiline(), f.password(), f.comb(), f.multiSelect(), f.editable() });
        try w.writeAll(", \"value\": ");
        try writeJsonOptString(w, f.value);
        try w.writeAll(", \"values\": [");
        for (f.values, 0..) |v, k| {
            if (k > 0) try w.writeAll(", ");
            try writeJsonString(w, v);
        }
        try w.writeAll("], \"default_value\": ");
        try writeJsonOptString(w, f.default_value);
        try w.writeAll(", \"options\": [");
        for (f.options, 0..) |o, k| {
            if (k > 0) try w.writeAll(", ");
            try w.writeAll("{\"export\": ");
            try writeJsonString(w, o.export_value);
            try w.writeAll(", \"display\": ");
            try writeJsonString(w, o.display);
            try w.writeAll("}");
        }
        try w.writeAll("], \"states\": [");
        for (f.states, 0..) |s, k| {
            if (k > 0) try w.writeAll(", ");
            try writeJsonString(w, s);
        }
        try w.print("], \"justification\": \"{s}\", \"max_len\": ", .{@tagName(f.justification)});
        if (f.max_len) |n| try w.print("{d}", .{n}) else try w.writeAll("null");
        try w.writeAll(", \"font\": ");
        try writeJsonOptString(w, f.font_name);
        try w.writeAll(", \"font_size\": ");
        try writeJsonNumber(w, f.font_size);
        try w.writeAll(", \"text_color\": [");
        for (f.text_color, 0..) |c, k| {
            if (k > 0) try w.writeAll(", ");
            try writeJsonNumber(w, c);
        }
        try w.writeAll("], \"widgets\": [");
        for (f.widgets, 0..) |wd, k| {
            if (k > 0) try w.writeAll(", ");
            try w.writeAll("{\"page\": ");
            if (wd.page) |p| try w.print("{d}", .{p}) else try w.writeAll("null");
            try w.writeAll(", \"rect\": [");
            for (wd.rect, 0..) |r, ri| {
                if (ri > 0) try w.writeAll(", ");
                try writeJsonNumber(w, r);
            }
            try w.print("], \"flags\": {d}, \"hidden\": {}, \"rotation\": {d}, \"on_state\": ", .{ wd.flags, wd.hidden(), wd.rotation });
            try writeJsonOptString(w, wd.on_state);
            try w.writeAll(", \"state\": ");
            try writeJsonOptString(w, wd.appearance_state);
            try w.writeAll(", \"ref\": ");
            if (wd.ref) |r| try w.print("\"{d} {d} R\"", .{ r.num, r.gen }) else try w.writeAll("null");
            try w.writeAll("}");
        }
        try w.writeAll("]}");
    }
    try w.writeAll(if (fields.len > 0) "\n]\n" else "]\n");
}

// FDF / XFDF export

const ItextValue = struct { text: []const u8, is_string: bool };

/// iText AcroFields.getField (pdftk-java flavour) for generate_fdf.
fn itextGetField(m: *Model, it: *const Item) !ItextValue {
    const doc = m.doc;
    const a = m.a;
    const b = Model.base(it);
    const v = (try m.inherit(b, "V")) orelse Object.null;
    if (v == .stream) return .{ .text = doc.decodeStream(v.stream) catch v.stream.data, .is_string = true };
    const ft = (try m.inherit(b, "FT")) orelse Object.null;
    if (ft.isName("Btn")) {
        const ff = if ((try m.inherit(b, "Ff"))) |f| javaInt(f.asNumber() orelse 0) else 0;
        if (@as(u32, @bitCast(ff)) & ff_pushbutton != 0) return .{ .text = "", .is_string = false };
        var value: []const u8 = switch (v) {
            .name => |n| n,
            .string => |s| try decodeText(a, s.bytes),
            else => "",
        };
        var is_string = false;
        if (try doc.getArray(it.value_dict, "Opt")) |opts| {
            if (javaParseInt(value)) |idx| {
                if (idx >= 0 and @as(usize, @intCast(idx)) < opts.items.len) {
                    if ((try doc.resolve(opts.items[@intCast(idx)])).asString()) |s| {
                        value = try decodeText(a, s);
                        is_string = true;
                    }
                }
            }
        }
        return .{ .text = value, .is_string = is_string };
    }
    return switch (v) {
        .string => |s| .{ .text = try decodeText(a, s.bytes), .is_string = true },
        .name => |n| .{ .text = n, .is_string = false },
        else => .{ .text = "", .is_string = true },
    };
}

const TreeNode = struct {
    name: []const u8,
    leaf: ?fdf.Node.Value = null,
    kids: std.ArrayList(*TreeNode) = .empty,

    fn child(n: *TreeNode, a: Allocator, name: []const u8) !*TreeNode {
        for (n.kids.items) |k| if (std.mem.eql(u8, k.name, name)) return k;
        const k = try a.create(TreeNode);
        k.* = .{ .name = name };
        try n.kids.append(a, k);
        return k;
    }

    fn find(n: *TreeNode, name: []const u8) ?*TreeNode {
        for (n.kids.items) |k| if (std.mem.eql(u8, k.name, name)) return k;
        return null;
    }

    /// FdfWriter.setField: dotted names nest; conflicts are dropped.
    fn set(root: *TreeNode, a: Allocator, full: []const u8, value: fdf.Node.Value) !void {
        var parts: std.ArrayList([]const u8) = .empty;
        var tok = std.mem.tokenizeScalar(u8, full, '.');
        while (tok.next()) |p| {
            // The FDF writers recurse per level: past 64 levels, keep the
            // rest of a (hostile) name as one part.
            if (parts.items.len == 63) {
                try parts.append(a, full[tok.index - p.len ..]);
                break;
            }
            try parts.append(a, p);
        }
        if (parts.items.len == 0) return;
        var cur = root;
        for (parts.items, 0..) |p, i| {
            const last = i + 1 == parts.items.len;
            if (cur.find(p)) |existing| {
                if (last) {
                    if (existing.leaf == null and existing.kids.items.len > 0) return;
                    existing.leaf = value;
                    return;
                }
                if (existing.leaf != null) return;
                cur = existing;
            } else {
                const k = try cur.child(a, p);
                if (last) {
                    k.leaf = value;
                    return;
                }
                cur = k;
            }
        }
    }

    fn toNodes(n: *const TreeNode, a: Allocator, gpa: Allocator, hash_order: bool) ![]const fdf.Node {
        var order: []usize = undefined;
        if (hash_order) {
            const hashes = try gpa.alloc(i32, n.kids.items.len);
            defer gpa.free(hashes);
            for (n.kids.items, 0..) |k, i| hashes[i] = javaStringHash(k.name);
            order = try javaHashOrder(gpa, hashes);
        } else {
            order = try gpa.alloc(usize, n.kids.items.len);
            for (order, 0..) |*o, i| o.* = i;
        }
        defer gpa.free(order);
        const out = try a.alloc(fdf.Node, n.kids.items.len);
        for (order, 0..) |idx, i| {
            const k = n.kids.items[idx];
            out[i] = .{
                .name = k.name,
                .value = if (k.leaf) |l| l else .{ .kids = try k.toNodes(a, gpa, hash_order) },
            };
        }
        return out;
    }
};

/// pdftk `generate_fdf`: the form's current values as FDF (gpa-owned).
pub fn generateFdf(doc: *Document, gpa: Allocator) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try buildModel(doc, a);
    // iText's AcroFields map is filled in page order; restore that order.
    const items = try a.dupe(*Item, m.items.items);
    std.mem.sort(*Item, items, {}, struct {
        fn lt(_: void, x: *Item, y: *Item) bool {
            return x.insert_index < y.insert_index;
        }
    }.lt);
    const hashes = try gpa.alloc(i32, items.len);
    defer gpa.free(hashes);
    for (items, 0..) |it, i| hashes[i] = javaStringHash(it.name);
    const order = try javaHashOrder(gpa, hashes);
    defer gpa.free(order);

    var root: TreeNode = .{ .name = "" };
    for (order) |idx| {
        const it = items[idx];
        const v = try itextGetField(&m, it);
        try root.set(a, it.name, if (v.is_string) .{ .string = v.text } else .{ .name = v.text });
    }
    const nodes = try root.toNodes(a, gpa, true);
    var aw: Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    fdf.writeFdf(&aw.writer, nodes, a) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// The form's current values as XFDF (gpa-owned), in /Fields order.
pub fn generateXfdf(doc: *Document, gpa: Allocator) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try buildModel(doc, a);
    var root: TreeNode = .{ .name = "" };
    for (m.items.items) |it| {
        const k = try m.kind(it);
        if (k == .pushbutton or k == .signature) continue;
        const b = Model.base(it);
        if (k == .list or k == .combo) {
            // pdftk stores even single choices as arrays ([(Uganda)]).
            if (try m.inheritField(b, "V")) |v| if (v == .array) {
                const vals = try valueStrings(doc, a, v);
                if (vals.len == 1) {
                    try root.set(a, it.name, .{ .string = vals[0] });
                } else try root.set(a, it.name, .{ .strings = vals });
                continue;
            };
        }
        const v = try itextGetField(&m, it);
        try root.set(a, it.name, .{ .string = if (v.is_string) v.text else try nameText(a, v.text) });
    }
    const nodes = try root.toNodes(a, gpa, false);
    var aw: Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    fdf.writeXfdf(&aw.writer, nodes) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

// Default appearance strings and fonts

pub const DaInfo = struct {
    font: []const u8 = "Helv",
    has_font: bool = false,
    size: f64 = 0,
    /// Fill color operator text, e.g. "0 g" or "0 0 1 rg".
    color: []const u8 = "0 g",
    rgb: [3]f64 = .{ 0, 0, 0 },
};

pub fn parseDa(a: Allocator, da: []const u8) DaInfo {
    var info: DaInfo = .{};
    var lx = lexer.Lexer.init(a, da);
    var ops: [8]lexer.Token = undefined;
    var n: usize = 0;
    while (true) {
        const t = lx.next() catch break;
        switch (t) {
            .eof => break,
            .keyword => |k| {
                if (std.mem.eql(u8, k, "Tf") and n >= 2) {
                    if (ops[n - 2] == .name) {
                        info.font = ops[n - 2].name;
                        info.has_font = true;
                    }
                    info.size = @abs(tokNum(ops[n - 1]) orelse 0);
                } else if (std.mem.eql(u8, k, "g") and n >= 1) {
                    const g = tokNum(ops[n - 1]) orelse 0;
                    info.color = colorOp(a, &.{g}, "g");
                    info.rgb = .{ g, g, g };
                } else if (std.mem.eql(u8, k, "rg") and n >= 3) {
                    const c = [3]f64{ tokNum(ops[n - 3]) orelse 0, tokNum(ops[n - 2]) orelse 0, tokNum(ops[n - 1]) orelse 0 };
                    info.color = colorOp(a, &c, "rg");
                    info.rgb = c;
                } else if (std.mem.eql(u8, k, "k") and n >= 4) {
                    const c = [4]f64{ tokNum(ops[n - 4]) orelse 0, tokNum(ops[n - 3]) orelse 0, tokNum(ops[n - 2]) orelse 0, tokNum(ops[n - 1]) orelse 0 };
                    info.color = colorOp(a, &c, "k");
                    info.rgb = .{ (1 - c[0]) * (1 - c[3]), (1 - c[1]) * (1 - c[3]), (1 - c[2]) * (1 - c[3]) };
                }
                n = 0;
            },
            else => {
                if (n == ops.len) {
                    std.mem.copyForwards(lexer.Token, ops[0 .. ops.len - 1], ops[1..]);
                    n -= 1;
                }
                ops[n] = t;
                n += 1;
            },
        }
    }
    return info;
}

fn tokNum(t: lexer.Token) ?f64 {
    return switch (t) {
        .integer => |i| @floatFromInt(i),
        .real => |r| r,
        else => null,
    };
}

fn colorOp(a: Allocator, comps: []const f64, op: []const u8) []const u8 {
    var aw: Writer.Allocating = .init(a);
    for (comps) |c| {
        obj.writeReal(&aw.writer, c) catch return "0 g";
        aw.writer.writeByte(' ') catch return "0 g";
    }
    aw.writer.writeAll(op) catch return "0 g";
    return aw.toOwnedSlice() catch "0 g";
}

/// The encoding of a simple text font that is not plain WinAnsiEncoding:
/// the character each code shows, by glyph name (the base encoding, then
/// /Differences), and back from characters to codes.
const FontEncoding = struct {
    /// Code -> Unicode; 0 where the code shows no known character.
    unicode: [256]u21 = @splat(0),
    /// Unicode -> code; the lowest code wins.
    codes: std.AutoHashMapUnmanaged(u21, u8) = .empty,

    /// The encoding of font dictionary `fd`, or null when its text is
    /// encoded as WinAnsi: /WinAnsiEncoding without /Differences and, as
    /// before, Type 3 fonts, unknown encoding names, and TrueType fonts
    /// and embedded font programs with neither a base encoding nor
    /// /Differences (their built-in encoding is not read here; with
    /// /Differences WinAnsi stays their base). A Type 1 font that is not
    /// embedded (the standard 14 among them) and names no base encoding
    /// is in StandardEncoding, as viewers draw it.
    fn of(doc: *Document, a: Allocator, fd: *Dict) !?*const FontEncoding {
        const subtype = (try doc.getName(fd, "Subtype")) orelse "Type1";
        const truetype = std.mem.eql(u8, subtype, "TrueType");
        if (!truetype and !std.mem.eql(u8, subtype, "Type1") and !std.mem.eql(u8, subtype, "MMType1")) return null;
        const embedded = if (try doc.getDict(fd, "FontDescriptor")) |desc|
            desc.contains("FontFile") or desc.contains("FontFile2") or desc.contains("FontFile3")
        else
            false;
        var base: ?*const encnames.Table = if (truetype or embedded) null else &encnames.standard;
        var diffs: ?*Array = null;
        if (try doc.getObj(fd, "Encoding")) |enc| switch (enc) {
            .name => |n| base = encnames.fromName(n) orelse return null,
            .dict => |d| {
                if (try doc.getName(d, "BaseEncoding")) |n| base = encnames.fromName(n) orelse base;
                diffs = try doc.getArray(d, "Differences");
                if (diffs) |arr| if (arr.items.len == 0) {
                    diffs = null;
                };
            },
            else => {},
        };
        if (diffs == null and (base == null or base.? == &encnames.win_ansi)) return null;
        const e = try a.create(FontEncoding);
        e.* = .{};
        for (base orelse &encnames.win_ansi, 0..) |name, code| {
            if (name) |n| e.unicode[code] = encodings.glyphToUnicode(n) orelse 0;
        }
        if (diffs) |arr| {
            var code: i64 = 0;
            for (arr.items) |item| switch (try doc.resolve(item)) {
                .integer => |v| code = v,
                .real => |v| code = (Object{ .real = @trunc(v) }).asInt() orelse -1,
                .name => |n| {
                    if (code >= 0 and code <= 255) e.unicode[@intCast(code)] = encodings.glyphToUnicode(n) orelse 0;
                    code +|= 1;
                },
                else => {},
            };
        }
        for (e.unicode, 0..) |u, code| if (u != 0) {
            const gop = try e.codes.getOrPut(a, u);
            if (!gop.found_existing) gop.value_ptr.* = @intCast(code);
        };
        // The no-break space and the soft hyphen look like the space and the
        // hyphen, as in WinAnsi (which has both twice).
        for ([_][2]u21{ .{ 0xA0, ' ' }, .{ 0xAD, '-' } }) |p| if (!e.codes.contains(p[0])) {
            if (e.codes.get(p[1])) |c| try e.codes.put(a, p[0], c);
        };
        return e;
    }

    /// The code that shows `cp`, null when none does. Control characters
    /// pass through, as in WinAnsi text.
    fn codeFor(e: *const FontEncoding, cp: u21) ?u8 {
        if (cp < 0x20 or cp == 0x7F) return @intCast(cp);
        return e.codes.get(cp);
    }

    /// `std14.encodeWinAnsiItext` in this encoding: characters it lacks
    /// become a 0 byte per UTF-16 unit; invalid UTF-8 is copied as is.
    fn encode(e: *const FontEncoding, a: Allocator, utf8: []const u8) ![]const u8 {
        const view = std.unicode.Utf8View.init(utf8) catch return a.dupe(u8, utf8);
        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(a, utf8.len);
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            if (e.codeFor(cp)) |b| {
                try out.append(a, b);
            } else try out.appendNTimes(a, 0, if (cp > 0xFFFF) 2 else 1);
        }
        return out.toOwnedSlice(a);
    }
};

const FontInfo = struct {
    /// Resource name used inside the appearance stream.
    res_name: []const u8,
    /// Value for the appearance's /Font entry (reference or dict).
    font_obj: Object,
    widths: [256]u16,
    ascent: f64,
    descent: f64,
    bbox: [4]f64,
    symbolic: bool,
    /// Text fonts not in WinAnsiEncoding: their encoding (null: WinAnsi).
    encoding: ?*const FontEncoding = null,
    /// The standard 14 font standing in for this one (its metrics are the
    /// default widths, and it is the font of the WinAnsi variant).
    metrics: *const std14.Metrics = &std14.helvetica,
    /// The WinAnsi variant (`ApCtx.winAnsiVariant`), once made.
    winansi: ?*FontInfo = null,

    fn width(f: *const FontInfo, bytes: []const u8, size: f64) f64 {
        var total: f64 = 0;
        for (bytes) |b| total += @floatFromInt(f.widths[b]);
        return total * size / 1000.0;
    }

    fn encode(f: *const FontInfo, a: Allocator, utf8: []const u8) ![]const u8 {
        if (!f.symbolic) {
            if (f.encoding) |e| return e.encode(a, utf8);
            return std14.encodeWinAnsiItext(a, utf8);
        }
        var out: std.ArrayList(u8) = .empty;
        const view = std.unicode.Utf8View.init(utf8) catch return utf8;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| if (cp < 256) try out.append(a, @intCast(cp));
        return out.toOwnedSlice(a);
    }
};

const ApCtx = struct {
    doc: *Document,
    a: Allocator,
    model: *Model,
    fonts: std.AutoHashMapUnmanaged(usize, *FontInfo) = .empty,
    helv: ?*FontInfo = null,
    /// WinAnsi variants' font dictionaries, by standard 14 font name.
    winansi_fonts: std.StringHashMapUnmanaged(Ref) = .empty,

    fn fontFromDict(c: *ApCtx, res_name: []const u8, font_obj: Object, fd: *Dict) !?*FontInfo {
        const doc = c.doc;
        const key = @intFromPtr(fd);
        if (c.fonts.get(key)) |fi| {
            if (std.mem.eql(u8, fi.res_name, res_name)) return fi;
        }
        const subtype = (try doc.getName(fd, "Subtype")) orelse "Type1";
        if (std.mem.eql(u8, subtype, "Type0")) return null;
        const base_name = (try doc.getName(fd, "BaseFont")) orelse "";
        const std_m = std14.lookup(base_name);
        const m = std_m orelse &std14.helvetica;
        const fi = try c.a.create(FontInfo);
        fi.* = .{
            .res_name = res_name,
            .font_obj = font_obj,
            .widths = m.widths,
            .ascent = @floatFromInt(m.ascent),
            .descent = @floatFromInt(m.descent),
            .bbox = .{ @floatFromInt(m.bbox[0]), @floatFromInt(m.bbox[1]), @floatFromInt(m.bbox[2]), @floatFromInt(m.bbox[3]) },
            .symbolic = m.isSymbolic(),
            .metrics = m,
        };
        if (std_m == null and (try doc.getDict(fd, "FontDescriptor")) == null and (try doc.getArray(fd, "Widths")) != null) {
            // iText defaults for fonts without a descriptor.
            fi.ascent = 800;
            fi.descent = -200;
            fi.bbox = .{ -50, -200, 100, 900 };
        }
        if (try doc.getDict(fd, "FontDescriptor")) |desc| {
            if (try doc.getNumber(desc, "Ascent")) |v| fi.ascent = v;
            if (try doc.getNumber(desc, "Descent")) |v| fi.descent = v;
            if (try doc.getRect(desc, "FontBBox")) |r| fi.bbox = r;
            if (std_m == null) if (try doc.getInt(desc, "Flags")) |fl| {
                fi.symbolic = fl & 4 != 0 and fl & 32 == 0;
            };
        }
        if (!fi.symbolic) if (try FontEncoding.of(doc, c.a, fd)) |e| {
            fi.encoding = e;
            // The standard 14 widths are by WinAnsi code: take each code's
            // from its character, or from a look-alike (Ł as L), as iText
            // takes them by glyph name. /Widths still win.
            for (&fi.widths, e.unicode) |*w, u| {
                w.* = if (u == 0) 0 else m.widths[std14.unicodeToWinAnsi(u) orelse std14.fallbackChar(u) orelse '?'];
            }
        };
        if (try doc.getArray(fd, "Widths")) |ws| {
            const first = (try doc.getInt(fd, "FirstChar")) orelse 0;
            for (ws.items, 0..) |wv, i| {
                const code = first + @as(i64, @intCast(i));
                if (code < 0 or code > 255) continue;
                const n = (try doc.resolve(wv)).asNumber() orelse continue;
                fi.widths[@intCast(code)] = @intFromFloat(std.math.clamp(@round(n), 0, 65535));
            }
        }
        try c.fonts.put(c.a, key, fi);
        return fi;
    }

    /// The font to show `texts` in: `f`, or its WinAnsi variant when the
    /// encoding of `f` lacks more of their characters than WinAnsi does
    /// (accented letters in a StandardEncoding /Helv, say).
    fn fontFor(c: *ApCtx, f: *FontInfo, texts: []const []const u8) !*FontInfo {
        const e = f.encoding orelse return f;
        var own: usize = 0;
        var win: usize = 0;
        for (texts) |t| {
            const view = std.unicode.Utf8View.init(t) catch continue;
            var it = view.iterator();
            while (it.nextCodepoint()) |cp| {
                own += @intFromBool(e.codeFor(cp) == null);
                win += @intFromBool(std14.itextWinAnsiCode(cp) == null);
            }
        }
        return if (win < own) c.winAnsiVariant(f) else f;
    }

    /// `f` as the standard 14 font standing in for it, in WinAnsiEncoding,
    /// under the same resource name. Its font dictionary goes only in the
    /// appearance streams that use it (the /DR keeps the field's font), one
    /// per standard 14 font.
    fn winAnsiVariant(c: *ApCtx, f: *FontInfo) !*FontInfo {
        if (f.winansi) |v| return v;
        const m = if (f.metrics.isSymbolic()) &std14.helvetica else f.metrics;
        const gop = try c.winansi_fonts.getOrPut(c.a, m.name);
        if (!gop.found_existing) {
            const fd = try Dict.create(c.a);
            try fd.put(c.a, "Type", .{ .name = "Font" });
            try fd.put(c.a, "Subtype", .{ .name = "Type1" });
            try fd.put(c.a, "BaseFont", .{ .name = m.name });
            try fd.put(c.a, "Encoding", .{ .name = "WinAnsiEncoding" });
            gop.value_ptr.* = try c.doc.add(.{ .dict = fd });
        }
        const v = try c.a.create(FontInfo);
        v.* = f.*;
        v.font_obj = .{ .ref = gop.value_ptr.* };
        v.widths = m.widths;
        v.encoding = null;
        v.winansi = null;
        f.winansi = v;
        return v;
    }

    /// Helvetica (WinAnsi) registered as /Helv in the AcroForm /DR.
    fn helvetica(c: *ApCtx) !*FontInfo {
        if (c.helv) |h| return h;
        const fi = try c.stdFont("Helv", "Helvetica");
        c.helv = fi;
        return fi;
    }

    /// A standard-14 font registered under `res_name` in the AcroForm /DR
    /// (reusing an existing entry of that name).
    fn stdFont(c: *ApCtx, res_name: []const u8, base_font: []const u8) !*FontInfo {
        const doc = c.doc;
        const a = c.a;
        const af = try c.ensureAcroForm();
        const dr = (try doc.getDict(af, "DR")) orelse blk: {
            const d = try Dict.create(a);
            try af.put(a, "DR", .{ .dict = d });
            break :blk d;
        };
        const fonts = (try doc.getDict(dr, "Font")) orelse blk: {
            const d = try Dict.create(a);
            try dr.put(a, "Font", .{ .dict = d });
            break :blk d;
        };
        if (fonts.get(res_name)) |existing| {
            if ((try doc.resolve(existing)).asDict()) |fd| {
                if (try c.fontFromDict(res_name, existing, fd)) |fi| return fi;
            }
        }
        const fd = try Dict.create(a);
        try fd.put(a, "Type", .{ .name = "Font" });
        try fd.put(a, "Subtype", .{ .name = "Type1" });
        try fd.put(a, "BaseFont", .{ .name = base_font });
        const symbolic = std.mem.eql(u8, base_font, "Symbol") or std.mem.eql(u8, base_font, "ZapfDingbats");
        if (!symbolic) try fd.put(a, "Encoding", .{ .name = "WinAnsiEncoding" });
        const ref = try doc.add(.{ .dict = fd });
        try fonts.put(a, res_name, .{ .ref = ref });
        return (try c.fontFromDict(res_name, .{ .ref = ref }, fd)).?;
    }

    fn ensureAcroForm(c: *ApCtx) !*Dict {
        if (c.model.acroform) |af| return af;
        const cat = try c.doc.catalog();
        const d = try Dict.create(c.a);
        try d.put(c.a, "Fields", try Object.newArray(c.a, &.{}));
        const ref = try c.doc.add(.{ .dict = d });
        try cat.put(c.a, "AcroForm", .{ .ref = ref });
        c.model.acroform = d;
        return d;
    }

    fn fontInDr(c: *ApCtx, drv: ?Object, name: []const u8) !?*FontInfo {
        const doc = c.doc;
        const dr = (drv orelse return null).asDict() orelse return null;
        const fonts = (try doc.getDict(dr, "Font")) orelse return null;
        const fv = fonts.get(name) orelse return null;
        const fd = (try doc.resolve(fv)).asDict() orelse return null;
        return c.fontFromDict(name, fv, fd);
    }

    /// The DA font: the nearest /DR (widget chain, else AcroForm), then
    /// the AcroForm /DR, then Acrobat's standard names (Helv, Cour, TiRo,
    /// ... as iText does), else Helvetica.
    fn resolveFont(c: *ApCtx, widget: *const Dict, name: []const u8) !*FontInfo {
        if (try c.fontInDr(try c.model.inherit(widget, "DR"), name)) |fi| return fi;
        if (c.model.acroform) |af| if (try c.fontInDr(af.get("DR"), name)) |fi| return fi;
        for (std_field_fonts) |e| if (std.mem.eql(u8, e[0], name)) return c.stdFont(name, e[1]);
        return c.helvetica();
    }
};

/// Acrobat's standard AcroForm font resource names.
const std_field_fonts = [_][2][]const u8{
    .{ "Helv", "Helvetica" },             .{ "HeBo", "Helvetica-Bold" },      .{ "HeOb", "Helvetica-Oblique" },
    .{ "HeBO", "Helvetica-BoldOblique" }, .{ "Cour", "Courier" },             .{ "CoBo", "Courier-Bold" },
    .{ "CoOb", "Courier-Oblique" },       .{ "CoBO", "Courier-BoldOblique" }, .{ "TiRo", "Times-Roman" },
    .{ "TiBo", "Times-Bold" },            .{ "TiIt", "Times-Italic" },        .{ "TiBI", "Times-BoldItalic" },
    .{ "Symb", "Symbol" },                .{ "ZaDb", "ZapfDingbats" },
};

// Appearance generation (iText TextField layout)

const Color = struct {
    comps: [4]f64 = .{ 0, 0, 0, 0 },
    n: u8 = 0,

    fn fromArray(doc: *Document, arr: ?*Array) !?Color {
        const a = arr orelse return null;
        if (a.items.len != 1 and a.items.len != 3 and a.items.len != 4) return null;
        var c: Color = .{ .n = @intCast(a.items.len) };
        for (a.items, 0..) |it, i| {
            var v = std.math.clamp((try doc.resolve(it)).asNumber() orelse 0, 0, 1);
            // iText goes through java.awt.Color: RGB is quantized to 8 bits.
            if (c.n == 3) v = @floor(v * 255 + 0.5) / 255;
            c.comps[i] = v;
        }
        return c;
    }

    fn write(c: Color, w: *Writer, stroke: bool) !void {
        for (c.comps[0..c.n]) |v| {
            try num(w, v);
            try w.writeByte(' ');
        }
        const op: []const u8 = switch (c.n) {
            1 => if (stroke) "G" else "g",
            3 => if (stroke) "RG" else "rg",
            else => if (stroke) "K" else "k",
        };
        try w.writeAll(op);
        try w.writeByte('\n');
    }

    fn darker(c: Color) Color {
        var d = c;
        if (c.n == 4) {
            // Darken in CMYK by adding black.
            d.comps[3] = 1 - (1 - c.comps[3]) * 0.7;
        } else for (d.comps[0..c.n]) |*v| {
            v.* *= 0.7;
        }
        return d;
    }
};

const BorderStyle = enum { solid, dashed, beveled, inset, underline };

const Box = struct {
    w: f64,
    h: f64,
    /// Width and height as iText computes them (Java floats), used where
    /// float rounding visibly moves text.
    wf: f32 = 0,
    hf: f32 = 0,
    rotation: i64,
    border_width: f64,
    style: BorderStyle,
    border: ?Color,
    background: ?Color,
};

/// Format a number like iText's ByteBuffer.formatDouble: 5 decimals below
/// 1, 2 decimals up to 32767, integers above.
fn num(w: *Writer, v: f64) !void {
    var d = v;
    if (@abs(d) < 0.000015 or std.math.isNan(d)) return w.writeByte('0');
    const negative = d < 0;
    if (negative) d = -d;
    if (d < 1.0) {
        d += 0.000005;
        if (d >= 1) return w.writeAll(if (negative) "-1" else "1");
        var frac: u32 = @intFromFloat(d * 100000);
        if (negative) try w.writeByte('-');
        try w.writeAll("0.");
        var digits: [5]u8 = undefined;
        var i: usize = 5;
        while (i > 0) {
            i -= 1;
            digits[i] = '0' + @as(u8, @intCast(frac % 10));
            frac /= 10;
        }
        var end: usize = 5;
        while (end > 1 and digits[end - 1] == '0') end -= 1;
        return w.writeAll(digits[0..end]);
    }
    if (d <= 32767) {
        d += 0.005;
        const v100: u32 = @intFromFloat(d * 100);
        if (negative) try w.writeByte('-');
        try w.print("{d}", .{v100 / 100});
        const frac = v100 % 100;
        if (frac != 0) {
            if (frac % 10 == 0) try w.print(".{d}", .{frac / 10}) else try w.print(".{d:0>2}", .{frac});
        }
        return;
    }
    const iv: i64 = @intFromFloat(@min(d + 0.5, 9.2e18));
    if (negative) try w.writeByte('-');
    try w.print("{d}", .{iv});
}

/// `v` as `num` writes it.
fn itextRounded(v: f64) f64 {
    var buf: [48]u8 = undefined;
    var w: Writer = .fixed(&buf);
    num(&w, v) catch return v;
    return std.fmt.parseFloat(f64, w.buffered()) catch v;
}

fn nums(w: *Writer, vs: []const f64) !void {
    for (vs) |v| {
        try num(w, v);
        try w.writeByte(' ');
    }
}

fn writePdfText(w: *Writer, bytes: []const u8) !void {
    try w.writeByte('(');
    for (bytes) |b| switch (b) {
        '(', ')', '\\' => {
            try w.writeByte('\\');
            try w.writeByte(b);
        },
        else => if (b < 0x20 or b >= 0x7F) try w.print("\\{o:0>3}", .{b}) else try w.writeByte(b),
    };
    try w.writeByte(')');
}

fn boxFor(c: *ApCtx, widget: *const Dict, rect: [4]f64) !Box {
    const doc = c.doc;
    const m = c.model;
    var b: Box = .{ .w = rect[2] - rect[0], .h = rect[3] - rect[1], .rotation = 0, .border_width = 0, .style = .solid, .border = null, .background = null };
    b.wf = @as(f32, @floatCast(rect[2])) - @as(f32, @floatCast(rect[0]));
    b.hf = @as(f32, @floatCast(rect[3])) - @as(f32, @floatCast(rect[1]));
    if (try m.inheritField(widget, "MK")) |mkv| if (mkv.asDict()) |mk| {
        b.border = try Color.fromArray(doc, try doc.getArray(mk, "BC"));
        b.background = try Color.fromArray(doc, try doc.getArray(mk, "BG"));
        if (try doc.getInt(mk, "R")) |r| b.rotation = @mod(@divTrunc(r, 90) * 90, 360);
    };
    // A border colour without /BS /W or /Border is 1 point wide (their
    // default, 12.5.2 and 12.5.4), as in iText: AcroFields.getAppearance
    // starts at width 0 and decodeGenericDictionary sets 1 for an /MK /BC
    // colour. With no colour the width stays 0, which keeps the text inset.
    if (b.border != null) b.border_width = 1;
    if (b.rotation == 90 or b.rotation == 270) {
        std.mem.swap(f64, &b.w, &b.h);
        std.mem.swap(f32, &b.wf, &b.hf);
    }
    if (try m.inheritField(widget, "BS")) |bsv| {
        if (bsv.asDict()) |bs| {
            if (try doc.getNumber(bs, "W")) |wv| b.border_width = wv;
            if (try doc.getName(bs, "S")) |s| {
                if (std.mem.eql(u8, s, "D")) b.style = .dashed;
                if (std.mem.eql(u8, s, "B")) b.style = .beveled;
                if (std.mem.eql(u8, s, "I")) b.style = .inset;
                if (std.mem.eql(u8, s, "U")) b.style = .underline;
            }
        }
    } else if (try m.inheritField(widget, "Border")) |bdv| if (bdv.asArray()) |bd| {
        if (bd.items.len >= 3) b.border_width = (try doc.resolve(bd.items[2])).asNumber() orelse 0;
        if (bd.items.len >= 4) b.style = .dashed;
    };
    return b;
}

/// iText BaseField.getBorderAppearance (without the rotation matrix, which
/// goes into the stream dictionary).
fn writeBorder(w: *Writer, b: Box, comb_cells: u32) !void {
    try w.writeAll("q\n");
    if (b.background) |bg| {
        try bg.write(w, false);
        try nums(w, &.{ 0, 0, b.w, b.h });
        try w.writeAll("re f\n");
    }
    const bw = b.border_width;
    switch (b.style) {
        .underline => if (bw != 0) if (b.border) |bc| {
            try bc.write(w, true);
            try num(w, bw);
            try w.writeAll(" w\n");
            try nums(w, &.{ 0, bw / 2 });
            try w.writeAll("m ");
            try nums(w, &.{ b.w, bw / 2 });
            try w.writeAll("l S\n");
        },
        .beveled, .inset => {
            if (bw != 0) if (b.border) |bc| {
                try bc.write(w, true);
                try num(w, bw);
                try w.writeAll(" w\n");
                try nums(w, &.{ bw / 2, bw / 2, b.w - bw, b.h - bw });
                try w.writeAll("re S\n");
            };
            if (b.style == .beveled) {
                try w.writeAll("1 g\n");
                try frame(w, b, true);
                const bg = b.background orelse Color{ .comps = .{ 1, 0, 0, 0 }, .n = 1 };
                try bg.darker().write(w, false);
                try frame(w, b, false);
            } else {
                try w.writeAll("0.5 g\n");
                try frame(w, b, true);
                try w.writeAll("0.75 g\n");
                try frame(w, b, false);
            }
        },
        .solid, .dashed => if (bw != 0) if (b.border) |bc| {
            if (b.style == .dashed) try w.writeAll("[3] 0 d\n");
            try bc.write(w, true);
            try num(w, bw);
            try w.writeAll(" w\n");
            try nums(w, &.{ bw / 2, bw / 2, b.w - bw, b.h - bw });
            try w.writeAll("re S\n");
            if (comb_cells > 1) {
                const step = b.w / @as(f64, @floatFromInt(comb_cells));
                var k: u32 = 1;
                while (k < comb_cells) : (k += 1) {
                    const x = step * @as(f64, @floatFromInt(k));
                    try nums(w, &.{ x, bw / 2 });
                    try w.writeAll("m ");
                    try nums(w, &.{ x, b.h - bw / 2 });
                    try w.writeAll("l\n");
                }
                try w.writeAll("S\n");
            }
        },
    }
    try w.writeAll("Q\n");
}

fn frame(w: *Writer, b: Box, top: bool) !void {
    const bw = b.border_width;
    try nums(w, &.{ bw, bw });
    try w.writeAll("m ");
    if (top) {
        try nums(w, &.{ bw, b.h - bw });
        try w.writeAll("l ");
        try nums(w, &.{ b.w - bw, b.h - bw });
        try w.writeAll("l ");
        try nums(w, &.{ b.w - 2 * bw, b.h - 2 * bw });
        try w.writeAll("l ");
        try nums(w, &.{ 2 * bw, b.h - 2 * bw });
        try w.writeAll("l ");
        try nums(w, &.{ 2 * bw, 2 * bw });
        try w.writeAll("l ");
    } else {
        try nums(w, &.{ b.w - bw, bw });
        try w.writeAll("l ");
        try nums(w, &.{ b.w - bw, b.h - bw });
        try w.writeAll("l ");
        try nums(w, &.{ b.w - 2 * bw, b.h - 2 * bw });
        try w.writeAll("l ");
        try nums(w, &.{ b.w - 2 * bw, 2 * bw });
        try w.writeAll("l ");
        try nums(w, &.{ 2 * bw, 2 * bw });
        try w.writeAll("l ");
    }
    try nums(w, &.{ bw, bw });
    try w.writeAll("l f\n");
}

/// CR, LF and CRLF each end a line, as in iText; all become LF.
fn normalizeBreaks(a: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\r') == null) return text;
    var out = try a.alloc(u8, text.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\r') {
            out[n] = '\n';
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
        } else out[n] = text[i];
        n += 1;
    }
    return out[0..n];
}

test normalizeBreaks {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "A\rB", "A\nB" },     .{ "A\r\nB", "A\nB" }, .{ "A\n\rB", "A\n\nB" },
        .{ "A\r\rB", "A\n\nB" }, .{ "A\nB", "A\nB" },
    };
    for (cases) |c| {
        const got = try normalizeBreaks(a, c[0]);
        defer if (got.ptr != c[0].ptr) a.free(got.ptr[0..c[0].len]);
        try std.testing.expectEqualStrings(c[1], got);
    }
}

/// Split text into lines that fit `width` (greedy, at spaces; long words
/// are broken by character). Returns encoded byte lines.
fn wrapLines(a: Allocator, font: *const FontInfo, text: []const u8, size: f64, width: f64) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var paras = std.mem.splitScalar(u8, try normalizeBreaks(a, text), '\n');
    while (paras.next()) |para_raw| {
        const para = try font.encode(a, para_raw);
        if (para.len == 0) {
            try lines.append(a, "");
            continue;
        }
        var line_start: usize = 0;
        var i: usize = 0;
        while (line_start < para.len) {
            // Find the longest prefix (ending before a space) that fits.
            var last_break: ?usize = null;
            var wsum: f64 = 0;
            i = line_start;
            var overflow = false;
            while (i < para.len) : (i += 1) {
                const cw = @as(f64, @floatFromInt(font.widths[para[i]])) * size / 1000.0;
                if (para[i] == ' ') last_break = i;
                if (wsum + cw > width and para[i] != ' ' and i > line_start) {
                    overflow = true;
                    break;
                }
                wsum += cw;
            }
            if (!overflow) {
                try lines.append(a, std.mem.trimEnd(u8, para[line_start..], " "));
                break;
            }
            if (last_break) |br| if (br > line_start) {
                try lines.append(a, std.mem.trimEnd(u8, para[line_start..br], " "));
                line_start = br + 1;
                while (line_start < para.len and para[line_start] == ' ') line_start += 1;
                continue;
            };
            // Hyphen break, else hard break at i.
            var cut = i;
            var k = i;
            while (k > line_start + 1) : (k -= 1) {
                if (para[k - 1] == '-') {
                    cut = k;
                    break;
                }
            }
            try lines.append(a, para[line_start..cut]);
            line_start = cut;
        }
    }
    return lines.toOwnedSlice(a);
}

const TextLayout = struct {
    text: []const u8,
    da: DaInfo,
    font: *FontInfo,
    q: i64,
    ff: u32,
    max_len: u32,
};

/// iText TextField.getAppearance for text and combo fields.
fn writeTextContent(a: Allocator, w: *Writer, b: Box, lay: TextLayout) !void {
    const font = lay.font;
    var bw = b.border_width;
    const extra = b.style == .beveled or b.style == .inset;
    var h = b.h - bw * 2;
    if (extra) {
        h -= bw * 2;
        bw *= 2;
    }
    const offset_x = @max(bw, 1);
    const off_x = @min(bw, offset_x);
    try w.writeAll("q\n");
    try nums(w, &.{ off_x, off_x, b.w - 2 * off_x, b.h - 2 * off_x });
    try w.writeAll("re W n\n");

    var text = lay.text;
    if (lay.ff & ff_password != 0) {
        const n = std.unicode.utf8CountCodepoints(text) catch text.len;
        const stars = try a.alloc(u8, n);
        @memset(stars, '*');
        text = stars;
    } else if (lay.ff & ff_multiline == 0) {
        // Single-line fields drop line breaks (iText removeCRLF).
        var out = try a.alloc(u8, text.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            if (ch == '\r') {
                out[n] = ' ';
                n += 1;
                if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            } else {
                out[n] = if (ch == '\n') ' ' else ch;
                n += 1;
            }
        }
        text = out[0..n];
    }

    var size = lay.da.size;
    const align_ = lay.q;
    if (lay.ff & ff_multiline != 0 and lay.ff & ff_password == 0) {
        const width = b.w - 4 * offset_x;
        const factor = (font.bbox[3] - font.bbox[1]) / 1000.0;
        if (size == 0) {
            size = h / factor;
            if (size > 4) {
                if (size > 12) size = 12;
                const step = @max((size - 4) / 10, 0.2);
                while (size > 4) : (size -= step) {
                    const ls = try wrapLines(a, font, text, size, width);
                    if (@as(f64, @floatFromInt(ls.len)) * factor * size <= h) break;
                }
            }
            if (size < 4) size = 4;
        }
        const leading = size * factor;
        const lines = try wrapLines(a, font, text, size, width);
        var y = offset_x + h - font.bbox[3] * size / 1000.0;
        try w.writeAll("BT\n");
        try writeFontSel(w, font, size);
        try w.writeAll(lay.da.color);
        try w.writeByte('\n');
        var last_x: f64 = 0;
        var last_y: f64 = 0;
        for (lines) |line| {
            const lw = font.width(line, size);
            const x = switch (align_) {
                1 => 2 * offset_x + (width - lw) / 2,
                2 => 2 * offset_x + width - lw,
                else => 2 * offset_x,
            };
            if (line.len > 0) {
                try nums(w, &.{ x - last_x, y - last_y });
                try w.writeAll("Td ");
                try writePdfText(w, line);
                try w.writeAll(" Tj\n");
                last_x = x;
                last_y = y;
            }
            y -= leading;
        }
        try w.writeAll("ET\n");
    } else {
        const enc = try font.encode(a, text);
        if (size == 0) {
            // iText, in floats: min(h / (bbox urx - lly), usable width /
            // ColumnText.getWidth(text at size 1)). urx (not ury) is iText's.
            const hf: f32 = @floatCast(h);
            const urx: f32 = @floatCast(font.bbox[2]);
            const lly: f32 = @floatCast(font.bbox[1]);
            const max_calc: f32 = hf / (urx / 1000 - lly / 1000);
            const wd = itextLineWidth(font, enc, 1);
            var us: f32 = if (wd == 0) max_calc else @min(max_calc, (b.wf - 4 * @as(f32, @floatCast(offset_x))) / wd);
            if (us < 4) us = 4;
            size = us;
        }
        const ascent = font.ascent * size / 1000.0;
        const descent = font.descent * size / 1000.0;
        var offset_y = off_x + ((b.h - 2 * off_x) - ascent) / 2;
        if (offset_y < off_x) offset_y = off_x;
        if (offset_y - off_x < -descent) {
            const ny = -descent + off_x;
            const dy = b.h - off_x - ascent;
            offset_y = @min(ny, @max(offset_y, dy));
        }
        if (lay.ff & ff_comb != 0 and lay.max_len > 0) {
            const chars = try codepoints(a, text);
            const text_len = @min(lay.max_len, chars.len);
            var position: usize = 0;
            if (align_ == 2) position = lay.max_len - text_len else if (align_ == 1) position = (lay.max_len - text_len) / 2;
            const step = b.w / @as(f64, @floatFromInt(lay.max_len));
            var start = step / 2 + @as(f64, @floatFromInt(position)) * step;
            try w.writeAll("BT\n");
            try writeFontSel(w, font, size);
            try w.writeAll(lay.da.color);
            try w.writeByte('\n');
            for (chars[0..text_len]) |ch| {
                const e = try font.encode(a, ch);
                const cw = font.width(e, size);
                try nums(w, &.{ 1, 0, 0, 1, start - cw / 2, offset_y });
                try w.writeAll("Tm ");
                try writePdfText(w, e);
                try w.writeAll(" Tj\n");
                start += step;
            }
            try w.writeAll("ET\n");
        } else {
            const x = switch (align_) {
                1 => columnTextX(1, b.wf / 2, font, enc, size),
                2 => columnTextX(2, b.wf - 2 * @as(f32, @floatCast(offset_x)), font, enc, size),
                else => 2 * offset_x,
            };
            // ColumnText.showTextAligned: yLine = (y + 2) - 2 in floats.
            offset_y = @floatCast((@as(f32, @floatCast(offset_y)) + 2) - 2);
            try w.writeAll("BT\n");
            try writeFontSel(w, font, size);
            try w.writeAll(lay.da.color);
            try w.writeByte('\n');
            try nums(w, &.{ x, offset_y });
            try w.writeAll("Td\n");
            try writePdfText(w, enc);
            try w.writeAll(" Tj\nET\n");
        }
    }
    try w.writeAll("Q\n");
}

/// Where iText's ColumnText.showTextAligned starts a centered or
/// right-aligned line anchored at `x`. iText lays the text out in a
/// 20000pt column in float arithmetic, which lands slightly off x - width/2.
fn columnTextX(alignment: u2, x: f32, font: *const FontInfo, enc: []const u8, size: f64) f64 {
    const llx: f32 = -20000 + x;
    const urx: f32 = (if (alignment == 1) @as(f32, 20000) else 0) + x;
    const remaining = lineWidthLeft(urx - llx, font, enc, size);
    const indent: f32 = if (alignment == 1) remaining / 2 else remaining;
    return @floatCast(llx + indent);
}

/// BidiLine.processLine: the line width left after subtracting each
/// character's width (w * 0.001f * size), one float operation at a time.
fn lineWidthLeft(width: f32, font: *const FontInfo, enc: []const u8, size: f64) f32 {
    const sz: f32 = @floatCast(size);
    var left = width;
    for (enc) |c| left -= @as(f32, @floatFromInt(font.widths[c])) * 0.001 * sz;
    return left;
}

/// ColumnText.getWidth: the text laid out in a 20000pt line.
fn itextLineWidth(font: *const FontInfo, enc: []const u8, size: f64) f32 {
    const big: f32 = 20000;
    return big - lineWidthLeft(big, font, enc, size);
}

fn codepoints(a: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const view = std.unicode.Utf8View.init(text) catch {
        for (0..text.len) |i| try out.append(a, text[i .. i + 1]);
        return out.toOwnedSlice(a);
    };
    var it = view.iterator();
    while (it.nextCodepointSlice()) |s| try out.append(a, s);
    return out.toOwnedSlice(a);
}

fn writeFontSel(w: *Writer, font: *const FontInfo, size: f64) !void {
    try obj.writeName(w, font.res_name);
    try w.writeByte(' ');
    try num(w, size);
    try w.writeAll(" Tf\n");
}

const ListLayout = struct {
    choices: []const []const u8,
    selected: []const usize,
    da: DaInfo,
    font: *FontInfo,
};

/// iText TextField.getListAppearance (all selected rows highlighted).
fn writeListContent(a: Allocator, w: *Writer, b: Box, lay: ListLayout) !usize {
    const font = lay.font;
    if (lay.choices.len == 0) return 0;
    var top_choice: usize = if (lay.selected.len > 0) lay.selected[0] else 0;
    if (top_choice >= lay.choices.len) top_choice = lay.choices.len - 1;
    var size = lay.da.size;
    if (size == 0) size = 12;
    const extra = b.style == .beveled or b.style == .inset;
    var h = b.h - b.border_width * 2;
    var offset_x = b.border_width;
    if (extra) {
        h -= b.border_width * 2;
        offset_x *= 2;
    }
    const leading = (font.bbox[3] - font.bbox[1]) * size / 1000.0;
    const max_fit: i64 = @as(i64, javaInt(h / leading)) + 1;
    var last: i64 = @as(i64, @intCast(top_choice)) + @divTrunc(max_fit, 2) + 1;
    var first: i64 = last - max_fit;
    if (first < 0) {
        last += first;
        first = 0;
    }
    last = first + max_fit;
    if (last > lay.choices.len) last = @intCast(lay.choices.len);
    try w.writeAll("q\n");
    try nums(w, &.{ offset_x, offset_x, b.w - 2 * offset_x, b.h - 2 * offset_x });
    try w.writeAll("re W n\n");
    for (lay.selected) |sel| {
        const s: i64 = @intCast(sel);
        if (s < first or s >= last) continue;
        try w.writeAll("0.03922 0.14118 0.41569 rg\n");
        try nums(w, &.{ offset_x, offset_x + h - @as(f64, @floatFromInt(s - first + 1)) * leading, b.w - 2 * offset_x, leading });
        try w.writeAll("re f\n");
    }
    const xp = offset_x * 2;
    var yp = offset_x + h - font.bbox[3] * size / 1000.0;
    var idx = first;
    while (idx < last) : (idx += 1) {
        const ui: usize = @intCast(idx);
        var is_sel = false;
        for (lay.selected) |s| if (s == ui) {
            is_sel = true;
        };
        const enc = try font.encode(a, lay.choices[ui]);
        try w.writeAll("BT\n");
        try writeFontSel(w, font, size);
        try w.writeAll(if (is_sel) "1 g" else lay.da.color);
        try w.writeByte('\n');
        try nums(w, &.{ xp, yp });
        try w.writeAll("Td\n");
        try writePdfText(w, enc);
        try w.writeAll(" Tj\nET\n");
        yp -= leading;
    }
    try w.writeAll("Q\n");
    return @intCast(first);
}

const Content = union(enum) {
    text: []const u8,
    list: struct { choices: []const []const u8, selected: []const usize },
};

/// Build and attach a /N appearance for a text or choice widget.
/// Returns the list box top index (for /TI), if any.
fn generateWidgetAppearance(c: *ApCtx, it: *const Item, wi: WidgetInfo, content: Content) !?usize {
    const doc = c.doc;
    const a = c.a;
    const m = c.model;
    const rect = (try doc.getRect(wi.dict, "Rect")) orelse return null;
    const b = try boxFor(c, wi.dict, rect);
    const da_str: []const u8 = if (try m.inherit(wi.dict, "DA")) |v| (v.asString() orelse "/Helv 0 Tf 0 g") else "/Helv 0 Tf 0 g";
    const da = parseDa(a, da_str);
    const ff = try m.fieldFlags(it);
    const field_font = try c.resolveFont(wi.dict, da.font);
    const font = switch (content) {
        // Password fields show asterisks.
        .text => |t| if (ff & ff_password != 0) field_font else try c.fontFor(field_font, &.{t}),
        .list => |l| try c.fontFor(field_font, l.choices),
    };
    const q: i64 = if (try m.inherit(wi.dict, "Q")) |v| (v.asInt() orelse 0) else 0;
    var max_len: u32 = 0;
    if (try m.inheritField(wi.dict, "MaxLen")) |v| if (v.asInt()) |n| {
        if (n > 0) max_len = @intCast(@min(n, 100000));
    };

    var aw: Writer.Allocating = .init(a);
    const w = &aw.writer;
    const comb_cells: u32 = if (ff & ff_comb != 0 and content == .text) max_len else 0;
    writeBorder(w, b, comb_cells) catch return error.OutOfMemory;
    w.writeAll("/Tx BMC\n") catch return error.OutOfMemory;
    var top: ?usize = null;
    switch (content) {
        .text => |t| if (t.len > 0) {
            writeTextContent(a, w, b, .{ .text = t, .da = da, .font = font, .q = q, .ff = ff, .max_len = max_len }) catch |err| return oom(err);
        },
        .list => |l| {
            top = writeListContent(a, w, b, .{ .choices = l.choices, .selected = l.selected, .da = da, .font = font }) catch |err| return oom(err);
        },
    }
    w.writeAll("EMC\n") catch return error.OutOfMemory;
    const data = aw.toOwnedSlice() catch return error.OutOfMemory;

    const sd = try Dict.create(a);
    try sd.put(a, "Type", .{ .name = "XObject" });
    try sd.put(a, "Subtype", .{ .name = "Form" });
    // Rounded the way iText writes them.
    const bw_r = itextRounded(b.w);
    const bh_r = itextRounded(b.h);
    try sd.put(a, "BBox", try Object.rect(a, .{ 0, 0, bw_r, bh_r }));
    switch (b.rotation) {
        90 => try sd.put(a, "Matrix", try Object.newArray(a, &.{ Object.num(0), Object.num(1), Object.num(-1), Object.num(0), Object.num(bh_r), Object.num(0) })),
        180 => try sd.put(a, "Matrix", try Object.newArray(a, &.{ Object.num(-1), Object.num(0), Object.num(0), Object.num(-1), Object.num(bw_r), Object.num(bh_r) })),
        270 => try sd.put(a, "Matrix", try Object.newArray(a, &.{ Object.num(0), Object.num(-1), Object.num(1), Object.num(0), Object.num(0), Object.num(bw_r) })),
        else => {},
    }
    const fonts = try Dict.create(a);
    try fonts.put(a, font.res_name, font.font_obj);
    const res = try Dict.create(a);
    try res.put(a, "Font", .{ .dict = fonts });
    try sd.put(a, "Resources", .{ .dict = res });
    const ref = try doc.addStream(sd, data);
    const ap = try Dict.create(a);
    try ap.put(a, "N", .{ .ref = ref });
    try wi.dict.put(a, "AP", .{ .dict = ap });
    return top;
}

// Filling

pub fn isTruthy(v: []const u8) bool {
    const words = [_][]const u8{ "yes", "on", "true", "1", "x", "checked", "y", "t" };
    for (words) |wd| if (std.ascii.eqlIgnoreCase(v, wd)) return true;
    return false;
}

pub fn isFalsy(v: []const u8) bool {
    const words = [_][]const u8{ "off", "no", "false", "0", "", "n", "f", "unchecked" };
    for (words) |wd| if (std.ascii.eqlIgnoreCase(v, wd)) return true;
    return false;
}

fn truncateCodepoints(s: []const u8, max: usize) []const u8 {
    const view = std.unicode.Utf8View.init(s) catch return s[0..@min(s.len, max)];
    var it = view.iterator();
    var n: usize = 0;
    while (n < max) : (n += 1) {
        if (it.nextCodepointSlice() == null) return s;
    }
    return s[0..it.i];
}

const Setter = struct {
    doc: *Document,
    a: Allocator,
    model: *Model,
    ap: ApCtx,
    need_appearances: bool,
    /// Text drawn in text and combo box appearances instead of the value
    /// (what a format script made of it).
    shown: ?[]const u8 = null,
    /// Draw text and choice appearances (scripts' values are drawn once,
    /// when the scripts are done).
    draw: bool = true,

    fn setV(s: *Setter, it: *const Item, v: Object) !void {
        try it.value_dict.put(s.a, "V", v);
        // A stale value on a separate widget dict would shadow the field's.
        for (it.widgets.items) |wi| if (wi.dict != it.value_dict) {
            _ = wi.dict.remove("V");
        };
    }

    fn textObj(s: *Setter, utf8: []const u8) !Object {
        return Object.str(try textstr.fromUtf8(s.a, utf8));
    }

    fn setText(s: *Setter, it: *const Item, fv: FieldValue) !void {
        var value = fv.value;
        if (fv.values.len > 0) value = try std.mem.join(s.a, "\n", fv.values);
        if (try s.model.inheritField(Model.base(it), "MaxLen")) |mv| if (mv.asInt()) |n| {
            if (n > 0) value = truncateCodepoints(value, @intCast(n));
        };
        try s.setV(it, try s.textObj(value));
        _ = it.value_dict.remove("RV");
        if (s.draw) for (it.widgets.items) |wi| {
            _ = try generateWidgetAppearance(&s.ap, it, wi, .{ .text = s.shown orelse value });
        };
    }

    fn setChoice(s: *Setter, it: *const Item, fv: FieldValue, kind: Kind) !void {
        const doc = s.doc;
        const a = s.a;
        const b = Model.base(it);
        const ff = try s.model.fieldFlags(it);
        const opts: []const Option = if (try s.model.inheritField(b, "Opt")) |v| (if (v.asArray()) |arr| try optionsOf(doc, a, arr) else &.{}) else &.{};
        var wanted: std.ArrayList([]const u8) = .empty;
        if (fv.values.len > 0) try wanted.appendSlice(a, fv.values) else try wanted.append(a, fv.value);
        if (kind == .combo or ff & ff_multi_select == 0) wanted.shrinkRetainingCapacity(@min(1, wanted.items.len));
        // Accept display texts for options whose export value differs. The
        // first option with each export value and display text, looked up
        // by hash: linear in the options and the values wanted.
        var by_export: std.StringHashMapUnmanaged(usize) = .empty;
        var by_display: std.StringHashMapUnmanaged(usize) = .empty;
        for (opts, 0..) |o, i| {
            const e = try by_export.getOrPut(a, o.export_value);
            if (!e.found_existing) e.value_ptr.* = i;
            const d = try by_display.getOrPut(a, o.display);
            if (!d.found_existing) d.value_ptr.* = i;
        }
        var is_selected = try std.DynamicBitSetUnmanaged.initEmpty(a, opts.len);
        var selected: std.ArrayList(usize) = .empty;
        for (wanted.items) |*wv| {
            var found = by_export.get(wv.*);
            if (found == null) if (by_display.get(wv.*)) |i| {
                found = i;
                wv.* = opts[i].export_value;
            };
            if (found) |i| if (!is_selected.isSet(i)) {
                is_selected.set(i);
                try selected.append(a, i);
            };
        }
        std.mem.sort(usize, selected.items, {}, std.sort.asc(usize));
        if (wanted.items.len == 1) {
            try s.setV(it, try s.textObj(wanted.items[0]));
        } else {
            var arr: std.ArrayList(Object) = .empty;
            for (wanted.items) |wv| try arr.append(a, try s.textObj(wv));
            try s.setV(it, try Object.newArray(a, arr.items));
        }
        if (kind == .list and selected.items.len > 0) {
            var iarr: std.ArrayList(Object) = .empty;
            for (selected.items) |i| try iarr.append(a, Object.int(i));
            try it.value_dict.put(a, "I", try Object.newArray(a, iarr.items));
        } else _ = it.value_dict.remove("I");

        if (s.draw) for (it.widgets.items) |wi| {
            if (kind == .combo) {
                var shown = if (wanted.items.len > 0) wanted.items[0] else "";
                for (opts) |o| if (std.mem.eql(u8, o.export_value, shown)) {
                    shown = o.display;
                    break;
                };
                _ = try generateWidgetAppearance(&s.ap, it, wi, .{ .text = s.shown orelse shown });
            } else {
                const choices = try a.alloc([]const u8, opts.len);
                for (opts, 0..) |o, i| choices[i] = o.display;
                const top = try generateWidgetAppearance(&s.ap, it, wi, .{ .list = .{ .choices = choices, .selected = selected.items } });
                if (top) |t| {
                    if (t > 0) try it.value_dict.put(a, "TI", Object.int(t)) else _ = it.value_dict.remove("TI");
                }
            }
        };
    }

    fn setButton(s: *Setter, it: *const Item, fv: FieldValue, kind: Kind) !void {
        const doc = s.doc;
        const a = s.a;
        // Distinct on-states over all widgets.
        var states: std.ArrayList([]const u8) = .empty;
        for (it.widgets.items) |wi| {
            if (try widgetOnState(doc, wi.dict)) |st| {
                var seen = false;
                for (states.items) |e| if (std.mem.eql(u8, e, st)) {
                    seen = true;
                };
                if (!seen) try states.append(a, st);
            }
        }
        const value = fv.value;
        var target: ?[]const u8 = null; // null = Off
        var resolved = false;
        if (fv.checked) |ck| {
            resolved = true;
            if (ck and states.items.len > 0) target = states.items[0];
        }
        if (!resolved) {
            for (states.items) |st| if (std.mem.eql(u8, st, value)) {
                target = st;
                resolved = true;
                break;
            };
        }
        if (!resolved) if (try doc.getArray(it.value_dict, "Opt")) |opts| {
            for (opts.items, 0..) |o, i| {
                const os = (try doc.resolve(o)).asString() orelse continue;
                if (std.mem.eql(u8, try decodeText(a, os), value)) {
                    target = try std.fmt.allocPrint(a, "{d}", .{i});
                    resolved = true;
                    break;
                }
            }
        };
        if (!resolved and std.mem.eql(u8, value, "Off")) resolved = true;
        if (!resolved) for (states.items) |st| if (std.ascii.eqlIgnoreCase(st, value)) {
            target = st;
            resolved = true;
            break;
        };
        if (!resolved and isTruthy(value) and states.items.len > 0 and (kind == .checkbox or states.items.len == 1)) {
            target = states.items[0];
            resolved = true;
        }
        if (!resolved and isFalsy(value)) resolved = true;
        if (!resolved) target = value; // pdftk: /V gets the value, widgets go Off

        const vname = target orelse "Off";
        try s.setV(it, .{ .name = vname });
        for (it.widgets.items) |wi| {
            const on = if (target) |t| try widgetHasState(doc, wi.dict, t) else false;
            try wi.dict.put(a, "AS", .{ .name = if (on) target.? else "Off" });
        }
    }
};

/// The fields of a form as its scripts see them (acrojs.zig): read live
/// from the document, and set the way a fill sets them. Fields are
/// numbered in /Fields order; allocations come from the document arena
/// unless an allocator is given.
pub const ScriptForm = struct {
    doc: *Document,
    model: *Model,
    setter: *Setter,

    fn item(f: *const ScriptForm, i: usize) *Item {
        return f.model.items.items[i];
    }

    pub fn count(f: *const ScriptForm) usize {
        return f.model.items.items.len;
    }

    pub fn indexOf(f: *const ScriptForm, field_name: []const u8) ?usize {
        const it = f.model.by_name.get(field_name) orelse return null;
        return it.position;
    }

    /// Fully qualified name.
    pub fn name(f: *const ScriptForm, i: usize) []const u8 {
        return f.item(i).name;
    }

    pub fn kind(f: *const ScriptForm, i: usize) !Kind {
        return f.model.kind(f.item(i));
    }

    pub fn flags(f: *const ScriptForm, i: usize) !u32 {
        return f.model.fieldFlags(f.item(i));
    }

    /// The field dictionary (the one with the value).
    pub fn fieldDict(f: *const ScriptForm, i: usize) *Dict {
        return f.item(i).value_dict;
    }

    pub fn widgetCount(f: *const ScriptForm, i: usize) usize {
        return f.item(i).widgets.items.len;
    }

    pub fn widgetDict(f: *const ScriptForm, i: usize, w: usize) *Dict {
        return f.item(i).widgets.items[w].dict;
    }

    /// Zero-based page of a widget, null when it is on no page.
    pub fn widgetPage(f: *const ScriptForm, i: usize, w: usize) ?usize {
        return f.item(i).widgets.items[w].page;
    }

    /// An attribute inherited down the field tree (/V, /DV, /Ff, /Opt,
    /// /MaxLen ...), from the first widget up.
    pub fn attr(f: *const ScriptForm, i: usize, key: []const u8) !?Object {
        return f.model.inheritField(Model.base(f.item(i)), key);
    }

    /// An attribute with the AcroForm's default (/DA, /Q), from widget
    /// `w` up.
    pub fn widgetAttr(f: *const ScriptForm, i: usize, w: usize, key: []const u8) !?Object {
        const it = f.item(i);
        const start: *const Dict = if (w < it.widgets.items.len) it.widgets.items[w].dict else Model.base(it);
        return f.model.inherit(start, key);
    }

    pub fn acroform(f: *const ScriptForm) ?*Dict {
        return f.model.acroform;
    }

    /// The values (/V) as text: one, several for a multi-select list box,
    /// a button's state name, none when unset.
    pub fn values(f: *const ScriptForm, a: Allocator, i: usize) ![]const []const u8 {
        const v = (try f.attr(i, "V")) orelse return &.{};
        return valueStrings(f.doc, a, v);
    }

    /// The default values (/DV) as text.
    pub fn defaults(f: *const ScriptForm, a: Allocator, i: usize) ![]const []const u8 {
        const v = (try f.attr(i, "DV")) orelse return &.{};
        return valueStrings(f.doc, a, v);
    }

    /// The options of a choice field (/Opt), or the export values of a
    /// check box or radio group.
    pub fn options(f: *const ScriptForm, a: Allocator, i: usize) ![]const Option {
        const v = (try f.attr(i, "Opt")) orelse return &.{};
        const arr = v.asArray() orelse return &.{};
        return optionsOf(f.doc, a, arr);
    }

    /// The on-state of a check box or radio button widget.
    pub fn onState(f: *const ScriptForm, a: Allocator, i: usize, w: usize) !?[]const u8 {
        const st = (try widgetOnState(f.doc, f.widgetDict(i, w))) orelse return null;
        return try nameText(a, st);
    }

    /// Set a value as a fill does, without drawing it: `redraw` draws it
    /// once the scripts are done.
    pub fn set(f: *const ScriptForm, i: usize, fv: FieldValue) !void {
        const it = f.item(i);
        f.setter.shown = null;
        f.setter.draw = false;
        defer f.setter.draw = true;
        switch (try f.model.kind(it)) {
            .text => try f.setter.setText(it, fv),
            .combo => try f.setter.setChoice(it, fv, .combo),
            .list => try f.setter.setChoice(it, fv, .list),
            .checkbox => try f.setter.setButton(it, fv, .checkbox),
            .radio => try f.setter.setButton(it, fv, .radio),
            .pushbutton, .signature, .unknown => {},
        }
    }

    /// Regenerate a text or choice field's appearances from its value,
    /// drawing `shown` in text and combo boxes when given.
    pub fn redraw(f: *const ScriptForm, i: usize, shown: ?[]const u8) !void {
        _ = try redrawItem(&f.setter.ap, f.item(i), shown);
    }
};

/// Set field values. Unknown names are reported, not errors.
pub fn setValues(doc: *Document, gpa: Allocator, values: []const FieldValue, opts: FillOptions) !FillReport {
    const a = doc.allocator();
    var model = try buildModel(doc, a);
    var s: Setter = .{ .doc = doc, .a = a, .model = &model, .ap = .{ .doc = doc, .a = a, .model = &model }, .need_appearances = opts.need_appearances };
    var report: FillReport = .{};
    var unknown: std.ArrayList([]const u8) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    const has_xfa = opts.update_xfa and try xfa.hasXfa(doc);
    const xfa_scripts = has_xfa and opts.scripts and opts.xfa_scripts and xfa.hasScripts(doc, gpa);
    // When the XFA is about to go (flattening, --drop-xfa), it is still
    // filled if it has scripts, so that their results reach the AcroForm
    // fields of a hybrid form first.
    const with_xfa = has_xfa and ((!opts.drop_xfa and !opts.flatten) or xfa_scripts);
    // A hybrid form's AcroForm scripts run too (document scripts, and the
    // widgets' keystroke, format and calculate actions), except a
    // widget's validate action where its XFA field validates (see
    // xfa.fieldHasScript); the XFA scripts run after them.
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var form: ScriptForm = .{ .doc = doc, .model = &model, .setter = &s };
    const from: acrojs.Context = if (opts.session) |sess| .{ .session = sess } else .{ .own = .{ .file_name = opts.file_name } };
    const runner: ?*acrojs.Runner = if (opts.scripts)
        try acrojs.start(&form, gpa, scratch.allocator(), .{ .now = opts.now, .interactive = opts.interactive, .answers = opts.answers }, from, false)
    else
        null;
    defer if (runner) |r| r.deinit();
    if (runner) |r| if (xfa_scripts) for (try xfa.validatedFields(doc, gpa, scratch.allocator())) |name| {
        if (form.indexOf(name)) |i| r.fields[i].v = null;
    };
    var xfa_entries: std.ArrayList(xfa.Entry) = .empty;
    for (values) |given| {
        const it = model.by_name.get(given.name) orelse {
            if (with_xfa) try xfa_entries.append(a, .{ .value = given }) else try unknown.append(a, given.name);
            continue;
        };
        const kind = try model.kind(it);
        switch (kind) {
            .pushbutton, .signature, .unknown => {
                try skipped.append(a, given.name);
                continue;
            },
            else => {},
        }
        // The field's keystroke and validate scripts may change the value,
        // or reject it.
        var fv = given;
        if (runner) |r| fv = (try r.commit(it.position, given)) orelse {
            report.rejected += 1;
            continue;
        };
        switch (kind) {
            .text => try s.setText(it, fv),
            .combo, .list => try s.setChoice(it, fv, kind),
            .checkbox, .radio => try s.setButton(it, fv, kind),
            .pushbutton, .signature, .unknown => unreachable,
        }
        if (runner) |r| try r.changed(it.position);
        report.filled += 1;
        if (with_xfa) try xfa_entries.append(a, .{ .value = fv, .acroform = true });
    }
    var notes: std.ArrayList(xfa.Note) = .empty;
    if (runner) |r| {
        const res = try r.finish();
        report.script = res;
        // A run waiting for an answer is dropped.
        if (res.ask != null) return report;
        try notes.appendSlice(a, res.notes);
        report.calculated = res.changed.len;
        // What the scripts changed goes into the XFA data too.
        if (with_xfa) for (res.changed) |i| {
            const vals = try form.values(a, i);
            try xfa_entries.append(a, .{ .acroform = true, .value = .{
                .name = form.name(i),
                .value = if (vals.len > 0) vals[0] else "",
                .values = if (vals.len > 1) vals else &.{},
            } });
        };
    }
    if (xfa_entries.items.len > 0 or (opts.click != null and with_xfa)) {
        if (xfa.fill(doc, gpa, xfa_entries.items, .{ .scripts = xfa_scripts, .now = opts.now, .click = opts.click })) |res| {
            report.filled += res.xfa_only;
            report.xfa_updated = res.written > 0 or res.calculated > 0 or res.added > 0 or res.script_added > 0 or res.script_removed > 0;
            report.clicked = res.clicked;
            report.calculated += res.calculated;
            report.requests = res.requests;
            try notes.appendSlice(a, res.notes);
            try unknown.appendSlice(a, res.unknown);
            try skipped.appendSlice(a, res.skipped);
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            report.xfa_error = err;
            for (xfa_entries.items) |e| if (!e.acroform) try unknown.append(a, e.value.name);
        }
    }
    report.notes = try notes.toOwnedSlice(a);
    report.unknown = try unknown.toOwnedSlice(a);
    report.skipped = try skipped.toOwnedSlice(a);
    if (model.acroform) |af| {
        if (opts.need_appearances) try af.put(a, "NeedAppearances", .{ .boolean = true });
        if (opts.drop_xfa and report.filled > 0 and af.contains("XFA")) {
            try dropXfa(doc);
            report.xfa_dropped = true;
        }
    }
    if (opts.flatten) try flattenInternal(doc, gpa, false);
    return report;
}

/// Fill the form from FDF, XFDF or JSON data (autodetected).
pub fn fillForm(doc: *Document, gpa: Allocator, data: []const u8, opts: FillOptions) !FillReport {
    const values = try fdf.parse(doc.allocator(), data);
    return setValues(doc, gpa, values, opts);
}

/// An event of the editor for the form's AcroForm scripts.
pub const FormEvent = struct {
    kind: acrojs.EventKind,
    /// The field, and the widget's annotation (its page, and its index
    /// in the page's /Annots), which tells a field's widgets apart.
    field: ?[]const u8 = null,
    annot: ?struct { page: usize, index: usize } = null,
    page: usize = 0,
    value: []const u8 = "",
    change: []const u8 = "",
    sel_start: usize = 0,
    sel_end: usize = 0,
    /// An item picked from a combo box's or list box's list: its export
    /// value (`change` is its text).
    change_ex: ?[]const u8 = null,
    /// A new selection in a list box that takes several items.
    picks: ?acrojs.Picks = null,
    timer: u32 = 0,
};

/// The XFA activity a field event of a hybrid form stands for (as PDFium
/// maps them); null for events that stay the AcroForm's.
fn xfaActivity(kind: acrojs.EventKind) ?xfa.Activity {
    return switch (kind) {
        .keystroke => .change,
        .focus => .enter,
        .blur => .exit,
        .mouse_enter => .mouse_enter,
        .mouse_exit => .mouse_exit,
        .mouse_down => .mouse_down,
        .mouse_up => .mouse_up,
        else => null,
    };
}

/// Run the AcroForm scripts of an event in `sess` (see
/// acrojs.Runner.dispatch). The result says whether the document changed
/// (`mutated`) and, with `ask`, that it is to be dropped. In a hybrid
/// form, a field event whose XFA field has a script for it is the XFA
/// form's: the widget's own action does not run.
pub fn runEvent(doc: *Document, gpa: Allocator, sess: *acrojs.Session, ev: FormEvent, req: acrojs.Request) !acrojs.Result {
    const a = doc.allocator();
    const has_xfa = try xfa.hasXfa(doc);
    if (has_xfa) if (ev.field) |name| if (xfaActivity(ev.kind)) |act| {
        if (xfa.fieldHasScript(doc, gpa, name, act)) return .{};
    };
    var model = try buildModel(doc, a);
    var s: Setter = .{ .doc = doc, .a = a, .model = &model, .ap = .{ .doc = doc, .a = a, .model = &model }, .need_appearances = false };
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var form: ScriptForm = .{ .doc = doc, .model = &model, .setter = &s };
    var e: acrojs.EventIn = .{
        .kind = ev.kind,
        .page = ev.page,
        .value = ev.value,
        .change = ev.change,
        .sel_start = ev.sel_start,
        .sel_end = ev.sel_end,
        .change_ex = ev.change_ex,
        .picks = ev.picks,
        .timer = ev.timer,
    };
    if (ev.field) |name| {
        const i = form.indexOf(name) orelse return error.FieldNotFound;
        e.field = i;
        if (ev.annot) |at| e.widget = try widgetNumber(doc, &form, i, at.page, at.index);
    }
    var rq = req;
    rq.open = ev.kind == .open;
    const r = (try acrojs.start(&form, gpa, scratch.allocator(), rq, .{ .session = sess }, true)).?;
    defer r.deinit();
    try r.dispatch(e);
    const res = try r.finish();
    // What the scripts set goes into the data of a hybrid form's XFA.
    if (res.ask == null and has_xfa and res.changed.len > 0) {
        var entries: std.ArrayList(xfa.Entry) = .empty;
        for (res.changed) |i| {
            const vals = try form.values(a, i);
            try entries.append(a, .{ .acroform = true, .value = .{
                .name = form.name(i),
                .value = if (vals.len > 0) vals[0] else "",
                .values = if (vals.len > 1) vals else &.{},
            } });
        }
        _ = xfa.fill(doc, gpa, entries.items, .{ .scripts = false, .now = req.now }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
        };
    }
    return res;
}

/// The number of field `i`'s widget that is annotation `index` of page
/// `page` (0 when it is none of them).
fn widgetNumber(doc: *Document, form: *const ScriptForm, i: usize, page: usize, index: usize) !usize {
    if (page >= try doc.pageCount()) return 0;
    const annots = (try doc.getArray(try doc.pageDict(page), "Annots")) orelse return 0;
    if (index >= annots.items.len) return 0;
    const d = (try doc.resolveDict(annots.items[index])) orelse return 0;
    for (0..form.widgetCount(i)) |w| if (form.widgetDict(i, w) == d) return w;
    return 0;
}

// Flattening

/// Regenerate text/choice appearances from the current values (used when
/// /NeedAppearances is set or a valued widget has no appearance).
fn refreshAppearances(doc: *Document, all: bool) !void {
    const a = doc.allocator();
    var model = try buildModel(doc, a);
    var s: Setter = .{ .doc = doc, .a = a, .model = &model, .ap = .{ .doc = doc, .a = a, .model = &model }, .need_appearances = false };
    for (model.items.items) |it| {
        const kind = try model.kind(it);
        if (kind != .text and kind != .combo and kind != .list) continue;
        const b = Model.base(it);
        const v = (try model.inheritField(b, "V")) orelse continue;
        var missing = all;
        if (!missing) for (it.widgets.items) |wi| {
            const ap = (try doc.getDict(wi.dict, "AP")) orelse {
                missing = true;
                break;
            };
            if ((try doc.getObj(ap, "N")) == null) missing = true;
        };
        if (!missing) continue;
        const vals = try valueStrings(doc, a, v);
        var fv: FieldValue = .{ .name = it.name, .value = if (vals.len > 0) vals[0] else "" };
        if (kind == .list and vals.len > 1) fv.values = vals;
        // Re-apply without touching /V semantics beyond normalization.
        switch (kind) {
            .text => {
                for (it.widgets.items) |wi| _ = try generateWidgetAppearance(&s.ap, it, wi, .{ .text = fv.value });
            },
            else => try s.setChoice(it, fv, kind),
        }
    }
}

fn matMul(x: [6]f64, y: [6]f64) [6]f64 {
    return .{
        x[0] * y[0] + x[1] * y[2],
        x[0] * y[1] + x[1] * y[3],
        x[2] * y[0] + x[3] * y[2],
        x[2] * y[1] + x[3] * y[3],
        x[4] * y[0] + x[5] * y[2] + y[4],
        x[4] * y[1] + x[5] * y[3] + y[5],
    };
}

/// ISO 32000 12.5.5: the matrix that maps the appearance's (transformed)
/// BBox onto the annotation rectangle (to be applied after /Matrix).
pub fn appearanceMatrix(bbox: [4]f64, matrix: [6]f64, rect: [4]f64) ?[6]f64 {
    const corners = [4][2]f64{ .{ bbox[0], bbox[1] }, .{ bbox[2], bbox[1] }, .{ bbox[0], bbox[3] }, .{ bbox[2], bbox[3] } };
    var x0: f64 = std.math.inf(f64);
    var y0: f64 = std.math.inf(f64);
    var x1: f64 = -std.math.inf(f64);
    var y1: f64 = -std.math.inf(f64);
    for (corners) |p| {
        const x = p[0] * matrix[0] + p[1] * matrix[2] + matrix[4];
        const y = p[0] * matrix[1] + p[1] * matrix[3] + matrix[5];
        x0 = @min(x0, x);
        y0 = @min(y0, y);
        x1 = @max(x1, x);
        y1 = @max(y1, y);
    }
    const tw = x1 - x0;
    const th = y1 - y0;
    if (tw <= 1e-9 or th <= 1e-9) return null;
    var sx = (rect[2] - rect[0]) / tw;
    var sy = (rect[3] - rect[1]) / th;
    // Ignore rounding noise between /Rect and /BBox (8.1818 vs 8.18182).
    if (@abs(sx - 1) < 1e-3) sx = 1;
    if (@abs(sy - 1) < 1e-3) sy = 1;
    return .{ sx, 0, 0, sy, rect[0] - x0 * sx, rect[1] - y0 * sy };
}

/// Draw all widgets into the page content and remove the form. Hidden
/// widgets are dropped and, as in pdftk, only widgets with the Print flag
/// are drawn (unless none has it). Appearances are fitted to /Rect per
/// ISO 32000 12.5.5; pdftk only translates them. Missing text/choice
/// appearances (all of them with /NeedAppearances) are generated first.
pub fn flatten(doc: *Document, gpa: Allocator) !void {
    return flattenInternal(doc, gpa, true);
}

fn flattenInternal(doc: *Document, gpa: Allocator, refresh: bool) !void {
    const a = doc.allocator();
    const cat = try doc.catalog();
    const af = try doc.getDict(cat, "AcroForm");
    if (af) |form| {
        const need = (try doc.getBool(form, "NeedAppearances")) orelse false;
        if (refresh or need) try refreshAppearances(doc, need);
    }
    const dr: ?Object = if (af) |form| form.get("DR") else null;

    const n_pages = try doc.pageCount();
    // Does any widget carry the Print flag?
    var any_print = false;
    for (0..n_pages) |pi| {
        const page = try doc.pageDict(pi);
        const annots = (try doc.getArray(page, "Annots")) orelse continue;
        for (annots.items) |e| {
            const d = (try doc.resolve(e)).asDict() orelse continue;
            if (!isWidgetDict(d)) continue;
            const f = (try doc.getInt(d, "F")) orelse 0;
            if (f & af_print != 0) any_print = true;
        }
    }

    var counter: usize = 0;
    for (0..n_pages) |pi| {
        const page = try doc.pageDict(pi);
        const annots = (try doc.getArray(page, "Annots")) orelse continue;
        var keep: std.ArrayList(Object) = .empty;
        var ops: Writer.Allocating = .init(a);
        // Each appearance stream gets a name in the page's /XObject
        // resources (by object number: generations are not told apart
        // when loading), one no resource of the page uses already.
        var names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
        var taken: std.StringHashMapUnmanaged(void) = .empty;
        var xobj: ?*Dict = null;
        var removed = false;
        for (annots.items) |e| {
            const d = (try doc.resolve(e)).asDict() orelse continue;
            if (!isWidgetDict(d)) {
                try keep.append(a, e);
                continue;
            }
            removed = true;
            const f = (try doc.getInt(d, "F")) orelse 0;
            if (f & af_hidden != 0) continue;
            if (any_print and f & af_print == 0) continue;
            const rect = (try doc.getRect(d, "Rect")) orelse continue;
            const ap = (try doc.getDict(d, "AP")) orelse continue;
            var n_obj = ap.get("N") orelse continue;
            var n_res = try doc.resolve(n_obj);
            if (n_res == .dict) {
                const as = (try doc.getName(d, "AS")) orelse continue;
                n_obj = n_res.dict.get(as) orelse continue;
                n_res = try doc.resolve(n_obj);
            }
            const st = n_res.asStream() orelse continue;
            const ref = n_obj.asRef() orelse try doc.add(n_res);
            try st.dict.put(a, "Type", .{ .name = "XObject" });
            try st.dict.put(a, "Subtype", .{ .name = "Form" });
            const bbox = (try doc.getRect(st.dict, "BBox")) orelse blk: {
                const bb: [4]f64 = .{ 0, 0, rect[2] - rect[0], rect[3] - rect[1] };
                try st.dict.put(a, "BBox", try Object.rect(a, bb));
                break :blk bb;
            };
            if (!st.dict.contains("Resources")) if (dr) |r| try st.dict.put(a, "Resources", r);
            var matrix: [6]f64 = .{ 1, 0, 0, 1, 0, 0 };
            if (try doc.getArray(st.dict, "Matrix")) |marr| if (marr.items.len >= 6) {
                for (0..6) |i| matrix[i] = (try doc.resolve(marr.items[i])).asNumber() orelse matrix[i];
            };
            const m = appearanceMatrix(bbox, matrix, rect) orelse continue;
            const gop = try names.getOrPut(a, ref.num);
            if (!gop.found_existing) {
                const xd = xobj orelse try pageXObjects(doc, page, &taken);
                xobj = xd;
                var nm: []const u8 = undefined;
                while (true) {
                    counter += 1;
                    nm = try std.fmt.allocPrint(a, "FlatFld{d}", .{counter});
                    if (!taken.contains(nm)) break;
                }
                try taken.put(a, nm, {});
                try xd.put(a, nm, .{ .ref = ref });
                gop.value_ptr.* = nm;
            }
            const name = gop.value_ptr.*;
            const w = &ops.writer;
            w.writeAll("q\n") catch return error.OutOfMemory;
            nums(w, &m) catch return error.OutOfMemory;
            w.writeAll("cm\n") catch return error.OutOfMemory;
            obj.writeName(w, name) catch return error.OutOfMemory;
            w.writeAll(" Do\nQ\n") catch return error.OutOfMemory;
        }
        if (removed) {
            if (keep.items.len == 0) {
                _ = page.remove("Annots");
            } else try page.put(a, "Annots", try Object.newArray(a, keep.items));
        }
        if (xobj == null) continue;

        // Contents: [ "q" original... "Q" + flattened widgets ].
        const q_ref = try doc.addStream(null, "q\n");
        const tail = try std.mem.concat(a, u8, &.{ "\nQ\n", ops.written() });
        const tail_ref = try doc.addStream(null, tail);
        var contents: std.ArrayList(Object) = .empty;
        try contents.append(a, .{ .ref = q_ref });
        if (page.get("Contents")) |cv| switch (try doc.resolve(cv)) {
            .stream => try contents.append(a, cv),
            .array => |arr| for (arr.items) |item| try contents.append(a, item),
            else => {},
        };
        try contents.append(a, .{ .ref = tail_ref });
        try page.put(a, "Contents", try Object.newArray(a, contents.items));
    }
    _ = cat.remove("AcroForm");
    _ = gpa;
}

/// The /XObject resources of a page being flattened (its inherited
/// attributes made its own, the dictionaries created if missing), with
/// their names put in `taken`.
fn pageXObjects(doc: *Document, page: *Dict, taken: *std.StringHashMapUnmanaged(void)) !*Dict {
    const a = doc.allocator();
    try doc.materializeInherited(page);
    const res = (try doc.getDict(page, "Resources")) orelse blk: {
        const d = try Dict.create(a);
        try page.put(a, "Resources", .{ .dict = d });
        break :blk d;
    };
    const xobj = (try doc.getDict(res, "XObject")) orelse blk: {
        const d = try Dict.create(a);
        try res.put(a, "XObject", .{ .dict = d });
        break :blk d;
    };
    for (xobj.entries.items) |e| try taken.put(a, e.key, {});
    return xobj;
}

/// Remove the XFA form (pdftk drop_xfa). No-op without an AcroForm.
pub fn dropXfa(doc: *Document) !void {
    const cat = try doc.catalog();
    const af = (try doc.getDict(cat, "AcroForm")) orelse return;
    _ = af.remove("XFA");
    _ = cat.remove("NeedsRendering");
}

test "java hash order" {
    const gpa = std.testing.allocator;
    // pdftk prints Off before Yes, and Red before Off.
    const order = try javaHashOrder(gpa, &.{ pdfNameHash("Yes"), pdfNameHash("Off") });
    defer gpa.free(order);
    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, order);
    const o2 = try javaHashOrder(gpa, &.{ pdfNameHash("Red"), pdfNameHash("Off") });
    defer gpa.free(o2);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, o2);
    try std.testing.expectEqual(@as(i32, 120609), javaStringHash("zip"));
}

test "parseDa" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const d = parseDa(arena.allocator(), "/Helv 0 Tf 0 0 1 rg");
    try std.testing.expectEqualStrings("Helv", d.font);
    try std.testing.expectEqual(@as(f64, 0), d.size);
    try std.testing.expectEqualStrings("0 0 1 rg", d.color);
    const e = parseDa(arena.allocator(), "0.5 g /TiRo 9.5 Tf");
    try std.testing.expectEqualStrings("TiRo", e.font);
    try std.testing.expectEqual(@as(f64, 9.5), e.size);
    try std.testing.expectEqualStrings("0.5 g", e.color);
}

test "itext number format" {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    for ([_]f64{ 0, 4.3216, -27.546, 0.9019607, 1, 12.9818, 40000.4, 0.000001, -0.5, 16.3349, 2.1 }) |v| {
        try num(&w, v);
        try w.writeByte(' ');
    }
    try std.testing.expectEqualStrings("0 4.32 -27.55 0.90196 1 12.98 40000 0 -0.5 16.33 2.1 ", w.buffered());
    // pdftk centers "responsibili 22" (Helvetica 12) in a 21.6pt box at -27.54.
    var fi: FontInfo = .{ .res_name = "Helv", .font_obj = .null, .widths = std14.helvetica.widths, .ascent = 718, .descent = -207, .bbox = .{ -166, -225, 1000, 931 }, .symbolic = false };
    var w2: Writer = .fixed(&buf);
    try num(&w2, columnTextX(1, @as(f32, 21.6) / 2, &fi, "responsibili 22", 12));
    try std.testing.expectEqualStrings("-27.54", w2.buffered());
    // ... and "med_i_freq 367" (Courier 4) in a 23.84pt box at -4.87.
    var fc = fi;
    fc.widths = std14.courier.widths;
    var w3: Writer = .fixed(&buf);
    try num(&w3, columnTextX(1, (@as(f32, 590.829) - @as(f32, 566.989)) / 2, &fc, "med_i_freq 367", 4));
    try std.testing.expectEqualStrings("-4.87", w3.buffered());
}

test "appearance matrix" {
    const m = appearanceMatrix(.{ 0, 0, 100, 20 }, .{ 1, 0, 0, 1, 0, 0 }, .{ 50, 60, 150, 80 }).?;
    try std.testing.expectEqualSlices(f64, &.{ 1, 0, 0, 1, 50, 60 }, &m);
    // Rotated 90 degrees: BBox 20x100 with Matrix [0 1 -1 0 20 0].
    const r = appearanceMatrix(.{ 0, 0, 100, 20 }, .{ 0, 1, -1, 0, 20, 0 }, .{ 10, 10, 30, 110 }).?;
    try std.testing.expectEqualSlices(f64, &.{ 1, 0, 0, 1, 10, 10 }, &r);
}

test "wrapLines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = &std14.helvetica;
    var fi: FontInfo = .{ .res_name = "Helv", .font_obj = .null, .widths = m.widths, .ascent = 718, .descent = -207, .bbox = .{ -166, -225, 1000, 931 }, .symbolic = false };
    const lines = try wrapLines(a, &fi, "hello world foo\nbar", 10, 60);
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings("hello world", lines[0]);
    try std.testing.expectEqualStrings("foo", lines[1]);
    try std.testing.expectEqualStrings("bar", lines[2]);
}

fn openFixture(gpa: Allocator) !*Document {
    const bytes = try buildFormFixture(gpa);
    defer gpa.free(bytes);
    return Document.open(gpa, bytes, .{});
}

/// A tiny form built in memory: text "name", checkbox "agree" (on-state
/// /On), radio "color" (/Red /Blue), list "langs", hierarchical "p.first".
fn buildFormFixture(gpa: Allocator) ![]u8 {
    const doc = try Document.create(gpa);
    defer doc.deinit();
    const a = doc.allocator();
    const page_src = "<< /Type /Page /MediaBox [0 0 300 300] /Resources << >> >>";
    const page = try parseObj(a, page_src);
    const page_ref = try doc.add(page);
    try doc.setPages(&.{page_ref});
    const helv = try doc.add(try parseObj(a, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"));
    const on = try doc.addStream(null, "0 g 0 0 10 10 re f");
    const off = try doc.addStream(null, "");
    var annots: std.ArrayList(Object) = .empty;
    var fields: std.ArrayList(Object) = .empty;

    const name = try parseObj(a, "<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /Rect [10 250 200 270] /F 4 /DA (/Helv 12 Tf 0 g) /MaxLen 8 >>");
    const name_ref = try doc.add(name);
    try annots.append(a, .{ .ref = name_ref });
    try fields.append(a, .{ .ref = name_ref });

    const agree = try parseObj(a, "<< /Type /Annot /Subtype /Widget /FT /Btn /T (agree) /Rect [10 220 20 230] /F 4 /AS /Off >>");
    const ap = try Dict.create(a);
    const nd = try Dict.create(a);
    try nd.put(a, "On", .{ .ref = on });
    try nd.put(a, "Off", .{ .ref = off });
    try ap.put(a, "N", .{ .dict = nd });
    try agree.dict.put(a, "AP", .{ .dict = ap });
    const agree_ref = try doc.add(agree);
    try annots.append(a, .{ .ref = agree_ref });
    try fields.append(a, .{ .ref = agree_ref });

    const radio = try parseObj(a, "<< /FT /Btn /T (color) /Ff 49152 >>");
    const radio_ref = try doc.add(radio);
    var kids: std.ArrayList(Object) = .empty;
    for ([_][]const u8{ "Red", "Blue" }, 0..) |st, i| {
        const k = try parseObj(a, "<< /Type /Annot /Subtype /Widget /F 4 /AS /Off >>");
        try k.dict.put(a, "Rect", try Object.rect(a, .{ 10 + 20 * @as(f64, @floatFromInt(i)), 190, 20 + 20 * @as(f64, @floatFromInt(i)), 200 }));
        try k.dict.put(a, "Parent", .{ .ref = radio_ref });
        const kap = try Dict.create(a);
        const knd = try Dict.create(a);
        try knd.put(a, st, .{ .ref = on });
        try knd.put(a, "Off", .{ .ref = off });
        try kap.put(a, "N", .{ .dict = knd });
        try k.dict.put(a, "AP", .{ .dict = kap });
        const kr = try doc.add(k);
        try kids.append(a, .{ .ref = kr });
        try annots.append(a, .{ .ref = kr });
    }
    try radio.dict.put(a, "Kids", try Object.newArray(a, kids.items));
    try fields.append(a, .{ .ref = radio_ref });

    const langs = try parseObj(a, "<< /Type /Annot /Subtype /Widget /FT /Ch /T (langs) /Ff 2097152 /Rect [10 100 100 160] /F 4 /DA (/Helv 10 Tf 0 g) /Opt [(English) [(fr) (French)] (Swahili)] >>");
    const langs_ref = try doc.add(langs);
    try annots.append(a, .{ .ref = langs_ref });
    try fields.append(a, .{ .ref = langs_ref });

    const parent = try parseObj(a, "<< /T (p) >>");
    const parent_ref = try doc.add(parent);
    const first = try parseObj(a, "<< /Type /Annot /Subtype /Widget /FT /Tx /T (first) /Rect [10 50 200 70] /F 4 >>");
    try first.dict.put(a, "Parent", .{ .ref = parent_ref });
    const first_ref = try doc.add(first);
    try parent.dict.put(a, "Kids", try Object.newArray(a, &.{.{ .ref = first_ref }}));
    try annots.append(a, .{ .ref = first_ref });
    try fields.append(a, .{ .ref = parent_ref });

    try page.dict.put(a, "Annots", try Object.newArray(a, annots.items));
    const af = try Dict.create(a);
    try af.put(a, "Fields", try Object.newArray(a, fields.items));
    const dr = try Dict.create(a);
    const fonts = try Dict.create(a);
    try fonts.put(a, "Helv", .{ .ref = helv });
    try dr.put(a, "Font", .{ .dict = fonts });
    try af.put(a, "DR", .{ .dict = dr });
    try af.put(a, "DA", Object.str("/Helv 0 Tf 0 g"));
    const cat = try doc.catalog();
    try cat.put(a, "AcroForm", .{ .dict = af });
    return @import("writer.zig").saveToBytes(doc, gpa, .{ .compress = false });
}

fn parseObj(a: Allocator, src: []const u8) !Object {
    var p = @import("parser.zig").Parser.init(a, src);
    return p.parseObject();
}

test "fields sharing one Kids array" {
    const gpa = std.testing.allocator;
    // Thousands of fields sharing a large Kids array took gigabytes.
    const pdf = "%PDF-1.7\n1 0 obj << /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [10 0 R 11 0 R 12 0 R] >> >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 9 9] /Annots [8 0 R 9 0 R] >> endobj\n" ++
        "7 0 obj [8 0 R 9 0 R] endobj\n8 0 obj << /Subtype /Widget /Rect [0 0 9 9] >> endobj\n9 0 obj << /Subtype /Widget /Rect [0 0 9 9] >> endobj\n" ++
        "10 0 obj << /FT /Tx /T (a) /Kids 7 0 R >> endobj\n11 0 obj << /FT /Tx /T (b) /Kids 7 0 R >> endobj\n" ++
        "12 0 obj << /FT /Tx /T (c) /Kids 7 0 R >> endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n";
    const doc = try Document.open(gpa, pdf, .{});
    defer doc.deinit();
    const fields = try listFields(doc, gpa);
    try std.testing.expectEqual(@as(usize, 3), fields.len);
    try std.testing.expectEqual(@as(usize, 2), fields[0].widgets.len);
    try std.testing.expectEqual(@as(usize, 0), fields[1].widgets.len);
}

test "dump, fill and flatten an in-memory form" {
    const gpa = std.testing.allocator;
    const doc = try openFixture(gpa);
    defer doc.deinit();

    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try dumpDataFields(doc, gpa, &aw.writer, false);
    try std.testing.expectEqualStrings(
        "---\nFieldType: Text\nFieldName: name\nFieldFlags: 0\nFieldJustification: Left\nFieldMaxLength: 8\n" ++
            "---\nFieldType: Button\nFieldName: agree\nFieldFlags: 0\nFieldJustification: Left\nFieldStateOption: Off\nFieldStateOption: On\n" ++
            "---\nFieldType: Button\nFieldName: color\nFieldFlags: 49152\nFieldJustification: Left\nFieldStateOption: Red\nFieldStateOption: Off\nFieldStateOption: Blue\n" ++
            "---\nFieldType: Choice\nFieldName: langs\nFieldFlags: 2097152\nFieldJustification: Left\nFieldStateOption: English\nFieldStateOption: Swahili\nFieldStateOption: fr\nFieldStateOptionDisplay: French\n" ++
            "---\nFieldType: Text\nFieldName: p.first\nFieldFlags: 0\nFieldJustification: Left\n",
        aw.written(),
    );

    const fields = try listFields(doc, gpa);
    try std.testing.expectEqual(@as(usize, 5), fields.len);
    try std.testing.expectEqual(Kind.radio, fields[2].kind);
    try std.testing.expectEqual(@as(usize, 2), fields[2].widgets.len);
    try std.testing.expectEqualStrings("Blue", fields[2].states[1]);
    try std.testing.expectEqual(@as(?usize, 0), fields[2].widgets[1].page);
    try std.testing.expectEqualStrings("p.first", fields[4].name);

    const rep = try fillForm(doc, gpa,
        \\{"name": "Ann (the) Example", "agree": "Yes", "color": "Blue", "langs": ["English", "French"], "p.first": "Bo", "nope": "x"}
    , .{});
    try std.testing.expectEqual(@as(usize, 5), rep.filled);
    try std.testing.expectEqual(@as(usize, 1), rep.unknown.len);

    aw.clearRetainingCapacity();
    try dumpDataFields(doc, gpa, &aw.writer, true);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "FieldValue: Ann (the\n") != null); // MaxLen 8
    try std.testing.expect(std.mem.indexOf(u8, out, "FieldValue: On\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "FieldValue: Blue\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "FieldValue: English\nFieldValue: fr\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "FieldValue: Bo\n") != null);

    const f2 = try listFields(doc, gpa);
    try std.testing.expectEqualStrings("Off", f2[2].widgets[0].appearance_state.?);
    try std.testing.expectEqualStrings("Blue", f2[2].widgets[1].appearance_state.?);

    const fdf_bytes = try generateFdf(doc, gpa);
    defer gpa.free(fdf_bytes);
    try std.testing.expect(std.mem.indexOf(u8, fdf_bytes, "/T (agree)\n/V /On") != null);

    try flatten(doc, gpa);
    const cat = try doc.catalog();
    try std.testing.expect(!cat.contains("AcroForm"));
    const page = try doc.pageDict(0);
    try std.testing.expect(!page.contains("Annots"));
    const content = try doc.pageContents(page);
    try std.testing.expect(std.mem.indexOf(u8, content, "Do") != null);
    const bytes = try @import("writer.zig").saveToBytes(doc, gpa, .{});
    defer gpa.free(bytes);
    const re = try Document.open(gpa, bytes, .{});
    defer re.deinit();
    try std.testing.expectEqual(@as(usize, 1), try re.pageCount());
}

test "list boxes: values by export value, then display text, each option selected once" {
    const gpa = std.testing.allocator;
    const doc = try openFixture(gpa);
    defer doc.deinit();
    // langs: English, Swahili, and fr shown as French; multiple selection.
    _ = try fillForm(doc, gpa,
        \\{"langs": ["French", "Swahili", "fr", "English", "Swahili", "Klingon"]}
    , .{});
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try dumpDataFields(doc, gpa, &aw.writer, true);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "FieldValue: fr\nFieldValue: Swahili\nFieldValue: English\nFieldValue: Klingon\n") != null);
    // Selected: English, Swahili and fr, once each, in order.
    const bytes = try @import("writer.zig").saveToBytes(doc, gpa, .{});
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "/I [0 1 2]") != null or std.mem.indexOf(u8, bytes, "/I[0 1 2]") != null);
}

test "flatten names appearances once each, past the names a page uses" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Widgets naming one appearance stream with many generations (which
    // loading ignores), on a page whose resources use every name flatten
    // would pick first: renaming used to copy the content over and over.
    const n = 3000;
    var annots: std.ArrayList(u8) = .empty;
    var xobjs: std.ArrayList(u8) = .empty;
    for (0..n) |g| try annots.print(a, "<</Subtype/Widget/Rect[0 0 10 10]/AP<</N 5 {d} R>>>> ", .{g});
    for (1..n + 1) |i| try xobjs.print(a, "/FlatFld{d} 5 0 R ", .{i});
    var w: Writer.Allocating = .init(a);
    var offsets: [5]usize = undefined;
    try w.writer.writeAll("%PDF-1.7\n");
    const objs = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        try std.fmt.allocPrint(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << /XObject << {s} >> >> /Contents 4 0 R /Annots [{s}] >>", .{ xobjs.items, annots.items }),
        "<< /Length 13 >>\nstream\n0 0 m 1 1 l S\nendstream",
        "<< /BBox [0 0 10 10] /Length 15 >>\nstream\n0 0 m 10 10 l S\nendstream",
    };
    for (objs, 0..) |o, i| {
        offsets[i] = w.writer.end;
        try w.writer.print("{d} 0 obj\n{s}\nendobj\n", .{ i + 1, o });
    }
    const xref = w.writer.end;
    try w.writer.writeAll("xref\n0 6\n0000000000 65535 f \n");
    for (offsets) |o| try w.writer.print("{d:0>10} 00000 n \n", .{o});
    try w.writer.print("trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{xref});
    const doc = try Document.open(gpa, w.written(), .{});
    defer doc.deinit();
    try flatten(doc, gpa);
    const page = try doc.pageDict(0);
    const xd = (try doc.getDict((try doc.getDict(page, "Resources")).?, "XObject")).?;
    try std.testing.expectEqual(@as(usize, n + 1), xd.count());
    const name = try std.fmt.allocPrint(a, "FlatFld{d}", .{n + 1});
    try std.testing.expectEqual(@as(u32, 5), xd.get(name).?.ref.num);
    const content = try doc.pageContents(page);
    try std.testing.expectEqual(@as(usize, n), std.mem.count(u8, content, name));
}

test "field fonts encode text in their own encoding" {
    const gpa = std.testing.allocator;
    const doc = try Document.create(gpa);
    defer doc.deinit();
    const a = doc.allocator();
    var model = try buildModel(doc, a);
    var c: ApCtx = .{ .doc = doc, .a = a, .model = &model };
    const cases = [_]struct { font: []const u8, text: []const u8, want: []const u8 }{
        // No /Encoding: StandardEncoding, where ' and ` are 0xA9 and 0xC1,
        // Ł is 0xE8 and é is missing; a no-break space shows the space.
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>", .text = "José O'Brien `Ł\u{a0}", .want = "Jos\x00 O\xa9Brien \xc1\xe8 " },
        // Acrobat's /Helv: PDFDocEncoding as /Differences over StandardEncoding.
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /Differences " ++ pdfdoc_differences ++ " >> >>", .text = "é’€–½'\u{3a9}", .want = "\xe9\x90\xa0\x85\xbd'\x00" },
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /MacRomanEncoding >>", .text = "é", .want = "\x8e" },
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [128 /Lslash] >> >>", .text = "Ł€é", .want = "\x80\x00\xe9" },
        // WinAnsi as before.
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>", .text = "José €\u{2713}", .want = "Jos\xe9 \x80\x00" },
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding >> >>", .text = "é", .want = "\xe9" },
        .{ .font = "<< /Type /Font /Subtype /TrueType /BaseFont /Arial >>", .text = "é", .want = "\xe9" },
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Foo /FontDescriptor << /Flags 32 /FontFile 1 0 R >> >>", .text = "é", .want = "\xe9" },
    };
    for (cases, 0..) |case, i| {
        const fo = try parseObj(a, case.font);
        const fi = (try c.fontFromDict("F", fo, fo.dict)).?;
        try std.testing.expectEqual(i < 4, fi.encoding != null);
        try std.testing.expectEqualSlices(u8, case.want, try fi.encode(a, case.text));
    }
    // Standard 14 widths follow the glyphs: StandardEncoding's 0x27 is the
    // quoteright (WinAnsi 0x92), 0xA9 the quotesingle, 0xE8 Ł (as wide as L).
    const fo = try parseObj(a, cases[0].font);
    const fi = (try c.fontFromDict("F", fo, fo.dict)).?;
    const hw = std14.helvetica.widths;
    try std.testing.expectEqual(hw[0x92], fi.widths['\'']);
    try std.testing.expectEqual(hw['\''], fi.widths[0xA9]);
    try std.testing.expectEqual(hw['L'], fi.widths[0xE8]);
    try std.testing.expectEqual(hw['A'], fi.widths['A']);
    try std.testing.expectEqual(@as(u16, 0), fi.widths[0xA0]);
    // The variant for characters the encoding lacks: Helvetica in WinAnsi.
    try std.testing.expect(try c.fontFor(fi, &.{"O'Brien Łukasz"}) == fi);
    const v = try c.fontFor(fi, &.{"José"});
    try std.testing.expect(v != fi and v.encoding == null);
    try std.testing.expectEqualStrings("F", v.res_name);
    try std.testing.expectEqualSlices(u8, "Jos\xe9", try v.encode(a, "José"));
    const vd = (try doc.resolve(v.font_obj)).asDict().?;
    try std.testing.expectEqualStrings("Helvetica", (try doc.getName(vd, "BaseFont")).?);
    try std.testing.expectEqualStrings("WinAnsiEncoding", (try doc.getName(vd, "Encoding")).?);
    // Ties keep the field's font: Ł in StandardEncoding, ó in WinAnsi.
    try std.testing.expect(try c.fontFor(fi, &.{"Łó"}) == fi);
}

/// Acrobat's PDFDocEncoding for /Helv in a form's /DR.
const pdfdoc_differences = "[24 /breve /caron /circumflex /dotaccent /hungarumlaut /ogonek /ring /tilde 39 /quotesingle 96 /grave " ++
    "128 /bullet /dagger /daggerdbl /ellipsis /emdash /endash /florin /fraction /guilsinglleft /guilsinglright /minus /perthousand " ++
    "/quotedblbase /quotedblleft /quotedblright /quoteleft /quoteright /quotesinglbase /trademark /fi /fl /Lslash /OE /Scaron " ++
    "/Ydieresis /Zcaron /dotlessi /lslash /oe /scaron /zcaron 160 /Euro 164 /currency 166 /brokenbar 168 /dieresis /copyright " ++
    "/ordfeminine 172 /logicalnot /.notdef /registered /macron /degree /plusminus /twosuperior /threesuperior /acute /mu " ++
    "183 /periodcentered /cedilla /onesuperior /ordmasculine 188 /onequarter /onehalf /threequarters 192 /Agrave /Aacute " ++
    "/Acircumflex /Atilde /Adieresis /Aring /AE /Ccedilla /Egrave /Eacute /Ecircumflex /Edieresis /Igrave /Iacute /Icircumflex " ++
    "/Idieresis /Eth /Ntilde /Ograve /Oacute /Ocircumflex /Otilde /Odieresis /multiply /Oslash /Ugrave /Uacute /Ucircumflex " ++
    "/Udieresis /Yacute /Thorn /germandbls /agrave /aacute /acircumflex /atilde /adieresis /aring /ae /ccedilla /egrave /eacute " ++
    "/ecircumflex /edieresis /igrave /iacute /icircumflex /idieresis /eth /ntilde /ograve /oacute /ocircumflex /otilde /odieresis " ++
    "/divide /oslash /ugrave /uacute /ucircumflex /udieresis /yacute /thorn /ydieresis]";

/// A form with Acrobat's fonts: each widget's own /DR has a /Helv with no
/// /Encoding (StandardEncoding), the AcroForm /DR a /Helv in
/// PDFDocEncoding and a /HeWi in WinAnsiEncoding.
fn buildEncodingFixture(gpa: Allocator) ![]u8 {
    const doc = try Document.create(gpa);
    defer doc.deinit();
    const a = doc.allocator();
    const page = try parseObj(a, "<< /Type /Page /MediaBox [0 0 400 300] /Resources << >> >>");
    const page_ref = try doc.add(page);
    try doc.setPages(&.{page_ref});
    const std_helv = try doc.add(try parseObj(a, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Name /Helv >>"));
    const pdfdoc_helv = try doc.add(try parseObj(a, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Name /Helv /Encoding << /Type /Encoding /Differences " ++ pdfdoc_differences ++ " >> >>"));
    const win_helv = try doc.add(try parseObj(a, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"));
    const own_dr = try std.fmt.allocPrint(a, "/DR << /Font << /Helv {d} 0 R >> >>", .{std_helv.num});
    const specs = [_][]const u8{
        try std.fmt.allocPrint(a, "/FT /Tx /T (standard) /DA (/Helv 0 Tf 0 g) /Rect [10 270 390 290] {s}", .{own_dr}),
        try std.fmt.allocPrint(a, "/FT /Tx /T (apostrophe) /DA (/Helv 12 Tf 0 g) /Rect [10 240 390 260] {s}", .{own_dr}),
        "/FT /Tx /T (pdfdoc) /DA (/Helv 12 Tf 0 g) /Rect [10 210 390 230]",
        "/FT /Tx /T (winansi) /DA (/HeWi 12 Tf 0 g) /Rect [10 180 390 200]",
        try std.fmt.allocPrint(a, "/FT /Ch /Ff 131072 /T (choice) /DA (/Helv 12 Tf 0 g) /Opt [(Fran\\347ais) (English)] /Rect [10 150 390 170] {s}", .{own_dr}),
        try std.fmt.allocPrint(a, "/FT /Tx /Ff 4096 /T (multiline) /DA (/Helv 12 Tf 0 g) /Rect [10 60 390 140] {s}", .{own_dr}),
    };
    var refs: std.ArrayList(Object) = .empty;
    for (specs) |s| {
        const r = try doc.add(try parseObj(a, try std.fmt.allocPrint(a, "<< /Type /Annot /Subtype /Widget /F 4 {s} >>", .{s})));
        try refs.append(a, .{ .ref = r });
    }
    try page.dict.put(a, "Annots", try Object.newArray(a, refs.items));
    const af = try parseObj(a, try std.fmt.allocPrint(a, "<< /DA (/Helv 0 Tf 0 g) /DR << /Font << /Helv {d} 0 R /HeWi {d} 0 R >> >> >>", .{ pdfdoc_helv.num, win_helv.num }));
    try af.dict.put(a, "Fields", try Object.newArray(a, refs.items));
    try (try doc.catalog()).put(a, "AcroForm", af);
    return @import("writer.zig").saveToBytes(doc, gpa, .{ .compress = false });
}

test "fill draws non-ASCII text with the glyphs of its characters, whatever the field font's encoding" {
    const gpa = std.testing.allocator;
    const bytes = try buildEncodingFixture(gpa);
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    _ = try fillForm(doc, gpa,
        \\{"standard": "José Núñez", "apostrophe": "O'Brien", "pdfdoc": "It’s 5 € – ½", "winansi": "José Núñez",
        \\ "choice": "Français", "multiline": "Chloë Núñez\nRenée"}
    , .{});

    // Each field's appearance: its font resource and content.
    const Ap = struct { font: Object, font_dict: *Dict, content: []const u8 };
    var aps: std.StringHashMapUnmanaged(Ap) = .empty;
    defer aps.deinit(gpa);
    for (try listFields(doc, gpa)) |f| {
        const wd = (try doc.resolve(.{ .ref = f.widgets[0].ref.? })).asDict().?;
        const n = (try doc.getStream((try doc.getDict(wd, "AP")).?, "N")).?;
        const fonts = (try doc.getDict((try doc.getDict(n.dict, "Resources")).?, "Font")).?;
        try std.testing.expectEqual(@as(usize, 1), fonts.count());
        const fv = fonts.get(f.font_name.?).?;
        try aps.put(gpa, f.name, .{ .font = fv, .font_dict = (try doc.resolve(fv)).asDict().?, .content = try doc.decodeStream(n) });
    }
    const expectRef = struct {
        fn f(want: Object, got: Object) !void {
            try std.testing.expect(want == .ref and got == .ref and want.ref.eql(got.ref));
        }
    }.f;
    const fields_dr = (try doc.getDict((try doc.getDict((try doc.catalog()), "AcroForm")).?, "DR")).?;
    const acro_fonts = (try doc.getDict(fields_dr, "Font")).?;

    // StandardEncoding /Helv lacks é, ú, ñ, ë: those fields use Helvetica in
    // WinAnsiEncoding, one font for all of them; the /DR keeps its /Helv.
    const std_ap = aps.get("standard").?;
    try std.testing.expect(std.mem.indexOf(u8, std_ap.content, "(Jos\\351 N\\372\\361ez) Tj") != null);
    try std.testing.expectEqualStrings("Helvetica", (try doc.getName(std_ap.font_dict, "BaseFont")).?);
    try std.testing.expectEqualStrings("WinAnsiEncoding", (try doc.getName(std_ap.font_dict, "Encoding")).?);
    try expectRef(std_ap.font, aps.get("choice").?.font);
    try expectRef(std_ap.font, aps.get("multiline").?.font);
    const own_helv = aps.get("apostrophe").?;
    try std.testing.expect(!own_helv.font.ref.eql(std_ap.font.ref));
    try std.testing.expect(!own_helv.font_dict.contains("Encoding"));
    // ... which has the quotesingle, at 0xA9.
    try std.testing.expect(std.mem.indexOf(u8, own_helv.content, "(O\\251Brien) Tj") != null);
    // PDFDocEncoding has all of these, at its own codes.
    const pd = aps.get("pdfdoc").?;
    try expectRef(acro_fonts.get("Helv").?, pd.font);
    try std.testing.expect(std.mem.indexOf(u8, pd.content, "(It\\220s 5 \\240 \\205 \\275) Tj") != null);
    // WinAnsi fonts as before.
    const wa = aps.get("winansi").?;
    try expectRef(acro_fonts.get("HeWi").?, wa.font);
    try std.testing.expect(std.mem.indexOf(u8, wa.content, "(Jos\\351 N\\372\\361ez) Tj") != null);

    // What a reader sees once flattened.
    try flatten(doc, gpa);
    const shown = try @import("text.zig").extractPage(doc, gpa, 0);
    defer gpa.free(shown);
    for ([_][]const u8{ "José Núñez", "O'Brien", "It’s 5 € – ½", "Français", "Chloë Núñez", "Renée" }) |want| {
        if (std.mem.indexOf(u8, shown, want) == null) {
            std.debug.print("missing {s} in:\n{s}\n", .{ want, shown });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, shown, "José Núñez"));
}

test "a border colour without /BS /W or /Border draws a 1 point border, as pdftk does" {
    const gpa = std.testing.allocator;
    const doc = try Document.create(gpa);
    defer doc.deinit();
    const a = doc.allocator();
    const page = try parseObj(a, "<< /Type /Page /MediaBox [0 0 200 200] /Resources << >> >>");
    const page_ref = try doc.add(page);
    try doc.setPages(&.{page_ref});
    const helv = try doc.add(try parseObj(a, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"));
    // Each widget is 100 x 20; the clip shows the text inset.
    const cases = [_]struct { spec: []const u8, border: ?[]const u8, clip: []const u8 }{
        .{ .spec = "/T (bc) /MK << /BC [0.25] >>", .border = "0.25 G\n1 w\n0.5 0.5 99 19 re S\n", .clip = "1 1 98 18 re W n" },
        // /BS without /W keeps the default.
        .{ .spec = "/T (dashed) /MK << /BC [0.25] >> /BS << /S /D >>", .border = "[3] 0 d\n0.25 G\n1 w\n0.5 0.5 99 19 re S\n", .clip = "1 1 98 18 re W n" },
        .{ .spec = "/T (bs0) /MK << /BC [0.25] >> /BS << /W 0 >>", .border = null, .clip = "0 0 100 20 re W n" },
        .{ .spec = "/T (border2) /MK << /BC [0.25] >> /Border [0 0 2]", .border = "0.25 G\n2 w\n1 1 98 18 re S\n", .clip = "2 2 96 16 re W n" },
        // No border colour, no border: iText keeps width 0.
        .{ .spec = "/T (nobc) /MK << /BG [1] >>", .border = null, .clip = "0 0 100 20 re W n" },
        .{ .spec = "/T (nomk)", .border = null, .clip = "0 0 100 20 re W n" },
    };
    var refs: std.ArrayList(Object) = .empty;
    for (cases, 0..) |case, i| {
        const y = 180 - 25 * @as(f64, @floatFromInt(i));
        const r = try doc.add(try parseObj(a, try std.fmt.allocPrint(a, "<< /Type /Annot /Subtype /Widget /F 4 /FT /Tx /DA (/Helv 10 Tf 0 g) /Rect [10 {d} 110 {d}] {s} >>", .{ y - 20, y, case.spec })));
        try refs.append(a, .{ .ref = r });
    }
    try page.dict.put(a, "Annots", try Object.newArray(a, refs.items));
    const af = try parseObj(a, try std.fmt.allocPrint(a, "<< /DR << /Font << /Helv {d} 0 R >> >> >>", .{helv.num}));
    try af.dict.put(a, "Fields", try Object.newArray(a, refs.items));
    try (try doc.catalog()).put(a, "AcroForm", af);

    _ = try fillForm(doc, gpa,
        \\{"bc": "x", "dashed": "x", "bs0": "x", "border2": "x", "nobc": "x", "nomk": "x"}
    , .{});
    const fields = try listFields(doc, gpa);
    try std.testing.expectEqual(cases.len, fields.len);
    for (cases, fields) |case, f| {
        const wd = (try doc.resolve(.{ .ref = f.widgets[0].ref.? })).asDict().?;
        const n = (try doc.getStream((try doc.getDict(wd, "AP")).?, "N")).?;
        const content = try doc.decodeStream(n);
        errdefer std.debug.print("{s}:\n{s}\n", .{ f.name, content });
        if (case.border) |want| {
            try std.testing.expect(std.mem.indexOf(u8, content, want) != null);
        } else try std.testing.expect(std.mem.indexOf(u8, content, "re S") == null);
        try std.testing.expect(std.mem.indexOf(u8, content, case.clip) != null);
    }
}

// Appearances of edited fields

/// Regenerate the normal appearance of every widget of text or choice
/// field `name` from its current value; an empty field gets only its border
/// and background. Returns false when no such text or choice field exists.
pub fn refreshFieldAppearance(doc: *Document, name: []const u8) !bool {
    const a = doc.allocator();
    var model = try buildModel(doc, a);
    const it = model.by_name.get(name) orelse return false;
    var ap: ApCtx = .{ .doc = doc, .a = a, .model = &model };
    return redrawItem(&ap, it, null);
}

/// Regenerate the appearances of a text or choice field from its value,
/// drawing `shown` instead of the value in text and combo boxes when
/// given; false for other fields.
fn redrawItem(ap: *ApCtx, it: *Item, shown: ?[]const u8) !bool {
    const doc = ap.doc;
    const a = ap.a;
    const model = ap.model;
    const kind = try model.kind(it);
    const b = Model.base(it);
    const vals: []const []const u8 = if (try model.inheritField(b, "V")) |v| try valueStrings(doc, a, v) else &.{};
    const opts: []const Option = if (try model.inheritField(b, "Opt")) |v| (if (v.asArray()) |arr| try optionsOf(doc, a, arr) else &.{}) else &.{};
    switch (kind) {
        .text => for (it.widgets.items) |wi| {
            _ = try generateWidgetAppearance(ap, it, wi, .{ .text = shown orelse if (vals.len > 0) vals[0] else "" });
        },
        .combo => {
            var text: []const u8 = if (vals.len > 0) vals[0] else "";
            for (opts) |o| if (std.mem.eql(u8, o.export_value, text)) {
                text = o.display;
                break;
            };
            for (it.widgets.items) |wi| _ = try generateWidgetAppearance(ap, it, wi, .{ .text = shown orelse text });
        },
        .list => {
            const choices = try a.alloc([]const u8, opts.len);
            var selected: std.ArrayList(usize) = .empty;
            for (opts, 0..) |o, i| {
                choices[i] = o.display;
                for (vals) |v| if (std.mem.eql(u8, v, o.export_value)) {
                    try selected.append(a, i);
                    break;
                };
            }
            for (it.widgets.items) |wi| {
                const top = try generateWidgetAppearance(ap, it, wi, .{ .list = .{ .choices = choices, .selected = selected.items } });
                if (top) |t| {
                    if (t > 0) try it.value_dict.put(a, "TI", Object.int(t)) else _ = it.value_dict.remove("TI");
                }
            }
        },
        .pushbutton => for (it.widgets.items) |wi| try pushButtonAppearance(ap, wi),
        .checkbox, .radio => for (it.widgets.items) |wi| try checkAppearance(ap, wi, kind),
        else => return false,
    }
    return true;
}

/// A widget's appearance stream of `data` for box `b` (its rotation in
/// the matrix), with `fonts` and `xobjects` as resources.
fn appearanceStream(c: *ApCtx, b: Box, data: []const u8, fonts: ?*Dict, xobjects: ?*Dict) !Ref {
    const a = c.a;
    const sd = try Dict.create(a);
    try sd.put(a, "Type", .{ .name = "XObject" });
    try sd.put(a, "Subtype", .{ .name = "Form" });
    try sd.put(a, "BBox", try Object.rect(a, .{ 0, 0, b.w, b.h }));
    const m: ?[6]f64 = switch (b.rotation) {
        90 => .{ 0, 1, -1, 0, b.h, 0 },
        180 => .{ -1, 0, 0, -1, b.w, b.h },
        270 => .{ 0, -1, 1, 0, 0, b.w },
        else => null,
    };
    if (m) |mm| {
        var items: [6]Object = undefined;
        for (mm, &items) |x, *o| o.* = Object.num(x);
        try sd.put(a, "Matrix", try Object.newArray(a, &items));
    }
    const res = try Dict.create(a);
    if (fonts) |f| try res.put(a, "Font", .{ .dict = f });
    if (xobjects) |x| try res.put(a, "XObject", .{ .dict = x });
    try sd.put(a, "Resources", .{ .dict = res });
    return c.doc.addStream(sd, data);
}

/// The border width inside which content goes (doubled for the beveled
/// and inset styles).
fn innerBorder(b: Box) f64 {
    const bw = @max(b.border_width, 0);
    return if (b.style == .beveled or b.style == .inset) bw * 2 else bw;
}

/// A push button drawn again (after a script changed its caption or
/// look): background and border, its icon (MK /I) unless MK /TP shows the
/// caption only, and its caption (MK /CA) centred in the DA font unless
/// /TP shows the icon only. The down and rollover appearances go: they
/// would show the old look.
fn pushButtonAppearance(c: *ApCtx, wi: WidgetInfo) !void {
    const doc = c.doc;
    const a = c.a;
    const rect = (try doc.getRect(wi.dict, "Rect")) orelse return;
    const b = try boxFor(c, wi.dict, rect);
    if (!(b.w > 0 and b.h > 0)) return;
    const da = parseDa(a, if (try c.model.inherit(wi.dict, "DA")) |v| (v.asString() orelse "/Helv 0 Tf 0 g") else "/Helv 0 Tf 0 g");
    var caption: []const u8 = "";
    var icon: ?Object = null;
    var tp: i64 = 0;
    if (try doc.getDict(wi.dict, "MK")) |mk| {
        if (try doc.getString(mk, "CA")) |ca| caption = try decodeText(a, ca);
        if (mk.get("I")) |io| if ((try doc.resolve(io)).asStream() != null) {
            icon = io;
        };
        tp = (try doc.getInt(mk, "TP")) orelse 0;
    }
    const show_icon = icon != null and tp != 0;
    const show_caption = caption.len > 0 and tp != 1;

    var aw: Writer.Allocating = .init(a);
    const w = &aw.writer;
    writeBorder(w, b, 0) catch return error.OutOfMemory;
    const pad = innerBorder(b) + 1;
    var xobjects: ?*Dict = null;
    if (show_icon) icon: {
        const st = (try doc.resolve(icon.?)).asStream().?;
        const bbox = (try doc.getRect(st.dict, "BBox")) orelse break :icon;
        const iw = bbox[2] - bbox[0];
        const ih = bbox[3] - bbox[1];
        // With a caption, the icon takes the top two thirds.
        const area_h = (if (show_caption) b.h * 2 / 3 else b.h) - 2 * pad;
        const area_w = b.w - 2 * pad;
        if (!(iw > 0 and ih > 0 and area_w > 0 and area_h > 0)) break :icon;
        const scale = @min(area_w / iw, area_h / ih);
        const x = (b.w - iw * scale) / 2 - bbox[0] * scale;
        const y = b.h - pad - area_h + (area_h - ih * scale) / 2 - bbox[1] * scale;
        w.writeAll("q\n") catch return error.OutOfMemory;
        nums(w, &.{ scale, 0, 0, scale, x, y }) catch return error.OutOfMemory;
        w.writeAll("cm /Icon Do Q\n") catch return error.OutOfMemory;
        const x_dict = try Dict.create(a);
        try x_dict.put(a, "Icon", icon.?);
        xobjects = x_dict;
    }
    var fonts: ?*Dict = null;
    if (show_caption) {
        const font = try c.fontFor(try c.resolveFont(wi.dict, da.font), &.{caption});
        var tb = b;
        if (show_icon and xobjects != null) tb.h = b.h / 3 + pad;
        writeTextContent(a, w, tb, .{ .text = caption, .da = da, .font = font, .q = 1, .ff = 0, .max_len = 0 }) catch |err| return oom(err);
        const f = try Dict.create(a);
        try f.put(a, font.res_name, font.font_obj);
        fonts = f;
    }
    const ref = try appearanceStream(c, b, try aw.toOwnedSlice(), fonts, xobjects);
    const ap = try Dict.create(a);
    try ap.put(a, "N", .{ .ref = ref });
    try wi.dict.put(a, "AP", .{ .dict = ap });
}

/// A check box or radio button drawn again (after a script changed its
/// style, colours or font): background and border (a circle for radio
/// buttons in the circle style), and in the on state the style's
/// ZapfDingbats character (MK /CA) in the DA colour.
fn checkAppearance(c: *ApCtx, wi: WidgetInfo, kind: Kind) !void {
    const doc = c.doc;
    const a = c.a;
    const rect = (try doc.getRect(wi.dict, "Rect")) orelse return;
    const b = try boxFor(c, wi.dict, rect);
    if (!(b.w > 0 and b.h > 0)) return;
    const on = (try widgetOnState(doc, wi.dict)) orelse return;
    const da = parseDa(a, if (try c.model.inherit(wi.dict, "DA")) |v| (v.asString() orelse "/ZaDb 0 Tf 0 g") else "/ZaDb 0 Tf 0 g");
    var ch: u8 = if (kind == .radio) 'l' else '4';
    if (try doc.getDict(wi.dict, "MK")) |mk| if (try doc.getString(mk, "CA")) |ca| if (ca.len > 0) {
        ch = ca[0];
    };
    const font = try c.stdFont("ZaDb", "ZapfDingbats");
    const round = kind == .radio and ch == 'l';
    const pad = innerBorder(b);
    const inner = @max(@min(b.w, b.h) - 2 * pad, 1);
    const gw = @as(f64, @floatFromInt(font.widths[ch])) / 1000;
    var size = da.size;
    if (size <= 0) size = inner * 0.8;
    if (round) size = inner * 0.5 / @max(gw, 0.1);
    if (gw > 0) size = @min(size, (b.w - 2 * pad) * 0.9 / gw);
    const x = (b.w - gw * size) / 2;
    const y = (b.h - size * 0.705) / 2;

    var streams: [2]Ref = undefined;
    for (0..2) |n| {
        var aw: Writer.Allocating = .init(a);
        const w = &aw.writer;
        if (round) {
            writeCircleFrame(w, b) catch return error.OutOfMemory;
        } else writeBorder(w, b, 0) catch return error.OutOfMemory;
        if (n == 0) {
            w.writeAll("q BT\n") catch return error.OutOfMemory;
            writeFontSel(w, font, size) catch return error.OutOfMemory;
            w.print("{s}\n", .{da.color}) catch return error.OutOfMemory;
            nums(w, &.{ x, y }) catch return error.OutOfMemory;
            w.writeAll("Td ") catch return error.OutOfMemory;
            writePdfText(w, &.{ch}) catch return error.OutOfMemory;
            w.writeAll(" Tj ET Q\n") catch return error.OutOfMemory;
        }
        const fonts = try Dict.create(a);
        try fonts.put(a, font.res_name, font.font_obj);
        streams[n] = try appearanceStream(c, b, try aw.toOwnedSlice(), fonts, null);
    }
    const nd = try Dict.create(a);
    try nd.put(a, try a.dupe(u8, on), .{ .ref = streams[0] });
    try nd.put(a, "Off", .{ .ref = streams[1] });
    const ap = try Dict.create(a);
    try ap.put(a, "N", .{ .dict = nd });
    try wi.dict.put(a, "AP", .{ .dict = ap });
}

/// Background and border as circles (radio buttons).
fn writeCircleFrame(w: *Writer, b: Box) !void {
    const r = @min(b.w, b.h) / 2;
    const cx = b.w / 2;
    const cy = b.h / 2;
    try w.writeAll("q\n");
    if (b.background) |bg| {
        try bg.write(w, false);
        try circle(w, cx, cy, r);
        try w.writeAll("f\n");
    }
    if (b.border) |bc| if (b.border_width > 0) {
        try bc.write(w, true);
        try num(w, b.border_width);
        try w.writeAll(" w\n");
        try circle(w, cx, cy, @max(r - b.border_width / 2, 0.1));
        try w.writeAll("s\n");
    };
    try w.writeAll("Q\n");
}

/// A circle as four Bezier arcs.
fn circle(w: *Writer, cx: f64, cy: f64, r: f64) !void {
    const k = r * 0.5522847498;
    try nums(w, &.{ cx + r, cy });
    try w.writeAll("m\n");
    try nums(w, &.{ cx + r, cy + k, cx + k, cy + r, cx, cy + r });
    try w.writeAll("c\n");
    try nums(w, &.{ cx - k, cy + r, cx - r, cy + k, cx - r, cy });
    try w.writeAll("c\n");
    try nums(w, &.{ cx - r, cy - k, cx - k, cy - r, cx, cy - r });
    try w.writeAll("c\n");
    try nums(w, &.{ cx + k, cy - r, cx + r, cy - k, cx + r, cy });
    try w.writeAll("c\n");
}
