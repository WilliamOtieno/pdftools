//! Annotations for the web editor: Text (sticky note), FreeText, Square,
//! Circle, Line, text markup, Ink and image Stamp annotations with their
//! own normal appearance (/AP /N), so they render alike in every viewer;
//! listing (widgets include their field data), moving, restyling, deleting
//! and flattening into the page content.
//!
//! Coordinates are in the page's default user space: points, origin at the
//! bottom-left of the unrotated MediaBox. Annotations created here have an
//! /NM starting with "pdftools-" and get regenerated appearances when edited.

const std = @import("std");
const pdf = @import("pdf");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Document = pdf.Document;
const Object = pdf.Object;
const Dict = pdf.Dict;
const Array = pdf.Array;
const Ref = pdf.Ref;

pub const Kind = enum { text, freetext, square, circle, line, highlight, underline, strikeout, squiggly, ink };

/// A new annotation as the client sends it.
pub const Spec = struct {
    page: u32,
    /// One of `Kind`.
    type: []const u8,
    /// Text: the top-left corner anchors the icon. Markup: used when
    /// `quads` is absent.
    rect: ?[4]f64 = null,
    /// RGB, components 0..1: stroke, text or markup colour.
    color: ?[3]f64 = null,
    /// Interior (Square, Circle) or background (FreeText).
    fill: ?[3]f64 = null,
    opacity: ?f64 = null,
    /// Border or line width in points.
    width: ?f64 = null,
    /// UTF-8; the visible text of a FreeText.
    contents: ?[]const u8 = null,
    author: ?[]const u8 = null,
    font_size: ?f64 = null,
    /// Markup: one box per text line.
    quads: ?[]const [4]f64 = null,
    /// Ink strokes.
    paths: ?[]const []const [2]f64 = null,
    /// Line: [x1 y1 x2 y2].
    line: ?[4]f64 = null,
};

pub const Error = error{
    UnsupportedAnnotationType,
    InvalidAnnotation,
    AnnotationNotFound,
};

// Creation

/// Add an annotation described by `spec`. `now` is the Unix time used for
/// /M and /CreationDate; `nonce` makes /NM unique. Returns the index of the
/// new annotation in the page's /Annots array.
pub fn add(doc: *Document, spec: Spec, now: i64, nonce: u64) !usize {
    const kind = std.meta.stringToEnum(Kind, spec.type) orelse return error.UnsupportedAnnotationType;
    const a = doc.allocator();
    if (spec.page >= try doc.pageCount()) return error.PageOutOfRange;
    const page_ref = try doc.pageRef(spec.page);
    const page = try doc.pageDict(spec.page);
    const rotation = try doc.pageRotation(page);

    const d = try Dict.create(a);
    try d.put(a, "Type", .{ .name = "Annot" });
    try d.put(a, "Subtype", .{ .name = subtypeName(kind) });
    try d.put(a, "P", .{ .ref = page_ref });
    const date = try pdfDate(a, now);
    try d.put(a, "NM", Object.str(try std.fmt.allocPrint(a, "pdftools-{x}", .{nonce})));
    try d.put(a, "M", Object.str(date));
    try d.put(a, "CreationDate", Object.str(date));
    try d.put(a, "F", Object.int(4)); // Print
    if (spec.author) |t| if (t.len > 0) try d.put(a, "T", Object.str(try pdf.textstr.fromUtf8(a, t)));
    if (spec.contents) |c| try d.put(a, "Contents", Object.str(try pdf.textstr.fromUtf8(a, c)));
    try build(doc, d, spec, kind, rotation);

    const ref = try doc.add(.{ .dict = d });
    return appendToPage(doc, page, ref);
}

/// (Re)generate geometry, style entries and the appearance of `d`.
fn build(doc: *Document, d: *Dict, spec: Spec, kind: Kind, rotation: i64) !void {
    const a = doc.allocator();
    const opacity: ?f64 = if (spec.opacity) |o| std.math.clamp(o, 0.05, 1.0) else null;
    if (opacity != null and opacity.? < 1) try d.put(a, "CA", Object.num(opacity.?)) else _ = d.remove("CA");
    switch (kind) {
        .text => try buildText(doc, d, spec),
        .freetext => try buildFreeText(doc, d, spec, rotation),
        .square, .circle => try buildShape(doc, d, spec, kind == .circle, opacity),
        .line => try buildLine(doc, d, spec, opacity),
        .highlight, .underline, .strikeout, .squiggly => try buildMarkup(doc, d, spec, kind, opacity),
        .ink => try buildInk(doc, d, spec, opacity),
    }
}

fn kindOf(subtype: []const u8) ?Kind {
    for (std.enums.values(Kind)) |k| {
        if (std.mem.eql(u8, subtypeName(k), subtype)) return k;
    }
    return null;
}

fn subtypeName(k: Kind) []const u8 {
    return switch (k) {
        .text => "Text",
        .freetext => "FreeText",
        .square => "Square",
        .circle => "Circle",
        .line => "Line",
        .highlight => "Highlight",
        .underline => "Underline",
        .strikeout => "StrikeOut",
        .squiggly => "Squiggly",
        .ink => "Ink",
    };
}

fn appendToPage(doc: *Document, page: *Dict, ref: Ref) !usize {
    const a = doc.allocator();
    if (try doc.getArray(page, "Annots")) |arr| {
        try arr.append(a, .{ .ref = ref });
        return arr.items.len - 1;
    }
    try page.put(a, "Annots", try Object.newArray(a, &.{.{ .ref = ref }}));
    return 0;
}

fn normRect(r: [4]f64) [4]f64 {
    return .{ @min(r[0], r[2]), @min(r[1], r[3]), @max(r[0], r[2]), @max(r[1], r[3]) };
}

fn validRect(r: [4]f64) bool {
    for (r) |v| if (!std.math.isFinite(v)) return false;
    return true;
}

fn colorObj(a: Allocator, c: [3]f64) !Object {
    return Object.newArray(a, &.{ Object.num(clamp01(c[0])), Object.num(clamp01(c[1])), Object.num(clamp01(c[2])) });
}

fn clamp01(v: f64) f64 {
    if (!std.math.isFinite(v)) return 0;
    return std.math.clamp(v, 0, 1);
}

fn borderStyle(a: Allocator, w: f64) !Object {
    const bs = try Dict.create(a);
    try bs.put(a, "W", Object.num(w));
    try bs.put(a, "S", .{ .name = "S" });
    return .{ .dict = bs };
}

const Content = struct {
    aw: Writer.Allocating,

    fn init(a: Allocator) Content {
        return .{ .aw = .init(a) };
    }
    fn w(c: *Content) *Writer {
        return &c.aw.writer;
    }
    fn n(c: *Content, v: f64) !void {
        try pdf.object.writeReal(c.w(), if (std.math.isFinite(v)) v else 0);
        try c.w().writeByte(' ');
    }
    fn nums(c: *Content, vs: []const f64) !void {
        for (vs) |v| try c.n(v);
    }
    fn op(c: *Content, s: []const u8) !void {
        try c.w().writeAll(s);
        try c.w().writeByte('\n');
    }
    fn rg(c: *Content, col: [3]f64) !void {
        try c.nums(&.{ clamp01(col[0]), clamp01(col[1]), clamp01(col[2]) });
        try c.op("rg");
    }
    fn RG(c: *Content, col: [3]f64) !void {
        try c.nums(&.{ clamp01(col[0]), clamp01(col[1]), clamp01(col[2]) });
        try c.op("RG");
    }
    fn bytes(c: *Content) []const u8 {
        return c.aw.written();
    }
};

const Resources = struct {
    font: bool = false,
    /// For ExtGState /GS0.
    opacity: ?f64 = null,
    multiply: bool = false,
};

fn resourcesDict(a: Allocator, res: Resources) !*Dict {
    const rd = try Dict.create(a);
    if (res.font) {
        const f = try Dict.create(a);
        try f.put(a, "Type", .{ .name = "Font" });
        try f.put(a, "Subtype", .{ .name = "Type1" });
        try f.put(a, "BaseFont", .{ .name = "Helvetica" });
        try f.put(a, "Encoding", .{ .name = "WinAnsiEncoding" });
        const fonts = try Dict.create(a);
        try fonts.put(a, "Helv", .{ .dict = f });
        try rd.put(a, "Font", .{ .dict = fonts });
    }
    if (res.opacity != null or res.multiply) {
        const gs = try Dict.create(a);
        try gs.put(a, "Type", .{ .name = "ExtGState" });
        if (res.opacity) |o| {
            try gs.put(a, "CA", Object.num(o));
            try gs.put(a, "ca", Object.num(o));
        }
        if (res.multiply) try gs.put(a, "BM", .{ .name = "Multiply" });
        const gss = try Dict.create(a);
        try gss.put(a, "GS0", .{ .dict = gs });
        try rd.put(a, "ExtGState", .{ .dict = gss });
    }
    return rd;
}

fn setAppearance(doc: *Document, d: *Dict, bbox: [4]f64, matrix: ?[6]f64, res: Resources, content: []const u8) !void {
    return setAppearanceRes(doc, d, bbox, matrix, try resourcesDict(doc.allocator(), res), content);
}

fn setAppearanceRes(doc: *Document, d: *Dict, bbox: [4]f64, matrix: ?[6]f64, res: *Dict, content: []const u8) !void {
    const a = doc.allocator();
    const sd = try Dict.create(a);
    try sd.put(a, "Type", .{ .name = "XObject" });
    try sd.put(a, "Subtype", .{ .name = "Form" });
    try sd.put(a, "FormType", Object.int(1));
    try sd.put(a, "BBox", try Object.rect(a, bbox));
    if (matrix) |m| try sd.put(a, "Matrix", try Object.newArray(a, &.{
        Object.num(m[0]), Object.num(m[1]), Object.num(m[2]), Object.num(m[3]), Object.num(m[4]), Object.num(m[5]),
    }));
    try sd.put(a, "Resources", .{ .dict = res });
    const ref = try doc.addStream(sd, try a.dupe(u8, content));
    const ap = try Dict.create(a);
    try ap.put(a, "N", .{ .ref = ref });
    try d.put(a, "AP", .{ .dict = ap });
}

fn gsPrefix(c: *Content, opacity: ?f64, multiply: bool) !Resources {
    const use_alpha = if (opacity) |o| o < 1 else false;
    if (!use_alpha and !multiply) return .{};
    try c.op("/GS0 gs");
    return .{ .opacity = if (use_alpha) opacity else null, .multiply = multiply };
}

// Text (sticky note)

const note_size = 24.0;

fn buildText(doc: *Document, d: *Dict, spec: Spec) !void {
    const a = doc.allocator();
    const r = normRect(spec.rect orelse return error.InvalidAnnotation);
    if (!validRect(r)) return error.InvalidAnnotation;
    const x = r[0];
    const top = r[3];
    const rect: [4]f64 = .{ x, top - note_size, x + note_size, top };
    const col = spec.color orelse [3]f64{ 1.0, 0.83, 0.2 };
    try d.put(a, "Rect", try Object.rect(a, rect));
    try d.put(a, "Name", .{ .name = "Comment" });
    try d.put(a, "Open", .{ .boolean = false });
    try d.put(a, "C", try colorObj(a, col));
    try d.put(a, "F", Object.int(4 | 8 | 16)); // Print, NoZoom, NoRotate

    var c: Content = .init(a);
    try c.op("q 0.75 w 1 j");
    try c.RG(.{ col[0] * 0.45, col[1] * 0.45, col[2] * 0.45 });
    try c.rg(col);
    // Speech bubble with a tail.
    try c.op("2.5 6 m 2.5 21.5 l 21.5 21.5 l 21.5 6 l 11 6 l 6.5 2 l 7.5 6 l h B");
    try c.RG(.{ col[0] * 0.35, col[1] * 0.35, col[2] * 0.35 });
    try c.op("1.2 w 1 J 6 17 m 18 17 l S 6 13.5 m 18 13.5 l S 6 10 m 14 10 l S Q");
    try setAppearance(doc, d, .{ 0, 0, note_size, note_size }, null, .{}, c.bytes());
}

// FreeText

fn buildFreeText(doc: *Document, d: *Dict, spec: Spec, rotation: i64) !void {
    const a = doc.allocator();
    var r = normRect(spec.rect orelse return error.InvalidAnnotation);
    if (!validRect(r)) return error.InvalidAnnotation;
    const fs = std.math.clamp(spec.font_size orelse 12, 4, 144);
    const col = spec.color orelse [3]f64{ 0, 0, 0 };
    const bw = std.math.clamp(spec.width orelse 0, 0, 20);
    const sideways = rotation == 90 or rotation == 270;

    // Visual (as displayed) box size.
    var vw = if (sideways) r[3] - r[1] else r[2] - r[0];
    var vh = if (sideways) r[2] - r[0] else r[3] - r[1];
    vw = @max(vw, fs + 4);
    const pad = 2 + bw;

    const text = try winAnsi(a, spec.contents orelse "");
    const lines = try wrapText(a, text, fs, vw - 2 * pad);
    const leading = fs * 1.2;
    const needed = @as(f64, @floatFromInt(@max(lines.len, 1))) * leading + 2 * pad + fs * 0.25;
    if (needed > vh) {
        const grow = needed - vh;
        // Grow towards the visual bottom.
        switch (rotation) {
            90 => r[2] += grow,
            180 => r[3] += grow,
            270 => r[0] -= grow,
            else => r[1] -= grow,
        }
        vh = needed;
    }
    // Keep the rectangle consistent with the (possibly widened) visual box.
    if (sideways) r[3] = r[1] + vw else r[2] = r[0] + vw;

    try d.put(a, "Rect", try Object.rect(a, r));
    var da: Writer.Allocating = .init(a);
    try da.writer.writeAll("/Helv ");
    try pdf.object.writeReal(&da.writer, fs);
    try da.writer.writeAll(" Tf ");
    for (col) |v| {
        try pdf.object.writeReal(&da.writer, clamp01(v));
        try da.writer.writeByte(' ');
    }
    try da.writer.writeAll("rg");
    try d.put(a, "DA", Object.str(da.written()));
    try d.put(a, "Q", Object.int(0));
    try d.put(a, "BS", try borderStyle(a, bw));
    if (spec.fill) |f| try d.put(a, "C", try colorObj(a, f));
    if (spec.contents == null) try d.put(a, "Contents", Object.str(""));

    var c: Content = .init(a);
    var res = try gsPrefix(&c, if (spec.opacity) |o| std.math.clamp(o, 0.05, 1) else null, false);
    res.font = true;
    if (spec.fill) |f| {
        try c.rg(f);
        try c.nums(&.{ 0, 0, vw, vh });
        try c.op("re f");
    }
    if (bw > 0) {
        try c.n(bw);
        try c.op("w");
        try c.RG(col);
        try c.nums(&.{ bw / 2, bw / 2, vw - bw, vh - bw });
        try c.op("re S");
    }
    try c.nums(&.{ 0, 0, vw, vh });
    try c.op("re W n");
    try c.op("BT");
    try c.w().writeAll("/Helv ");
    try c.n(fs);
    try c.op("Tf");
    try c.rg(col);
    try c.nums(&.{ pad, vh - pad - fs * 0.85 });
    try c.op("Td");
    for (lines, 0..) |line, i| {
        if (i > 0) {
            try c.nums(&.{ 0, -leading });
            try c.op("Td");
        }
        try pdf.object.writeString(c.w(), line, false);
        try c.op(" Tj");
    }
    try c.op("ET");

    const matrix: ?[6]f64 = switch (rotation) {
        90 => .{ 0, 1, -1, 0, 0, 0 },
        180 => .{ -1, 0, 0, -1, 0, 0 },
        270 => .{ 0, -1, 1, 0, 0, 0 },
        else => null,
    };
    try setAppearance(doc, d, .{ 0, 0, vw, vh }, matrix, res, c.bytes());
}

// Square and Circle

fn buildShape(doc: *Document, d: *Dict, spec: Spec, circle: bool, opacity: ?f64) !void {
    const a = doc.allocator();
    var r = normRect(spec.rect orelse return error.InvalidAnnotation);
    if (!validRect(r)) return error.InvalidAnnotation;
    const bw = std.math.clamp(spec.width orelse 2, 0, 50);
    const col = spec.color orelse [3]f64{ 0.86, 0.15, 0.15 };
    if (r[2] - r[0] < bw + 2) r[2] = r[0] + bw + 2;
    if (r[3] - r[1] < bw + 2) r[3] = r[1] + bw + 2;
    try d.put(a, "Rect", try Object.rect(a, r));
    try d.put(a, "C", try colorObj(a, col));
    if (spec.fill) |f| try d.put(a, "IC", try colorObj(a, f));
    try d.put(a, "BS", try borderStyle(a, bw));

    var c: Content = .init(a);
    const res = try gsPrefix(&c, opacity, false);
    try c.n(bw);
    try c.op("w");
    try c.RG(col);
    if (spec.fill) |f| try c.rg(f);
    const x0 = r[0] + bw / 2;
    const y0 = r[1] + bw / 2;
    const x1 = r[2] - bw / 2;
    const y1 = r[3] - bw / 2;
    if (circle) {
        const k = 0.5522847498;
        const cx = (x0 + x1) / 2;
        const cy = (y0 + y1) / 2;
        const rx = (x1 - x0) / 2;
        const ry = (y1 - y0) / 2;
        try c.nums(&.{ cx + rx, cy });
        try c.op("m");
        try c.nums(&.{ cx + rx, cy + ry * k, cx + rx * k, cy + ry, cx, cy + ry });
        try c.op("c");
        try c.nums(&.{ cx - rx * k, cy + ry, cx - rx, cy + ry * k, cx - rx, cy });
        try c.op("c");
        try c.nums(&.{ cx - rx, cy - ry * k, cx - rx * k, cy - ry, cx, cy - ry });
        try c.op("c");
        try c.nums(&.{ cx + rx * k, cy - ry, cx + rx, cy - ry * k, cx + rx, cy });
        try c.op("c h");
    } else {
        try c.nums(&.{ x0, y0, x1 - x0, y1 - y0 });
        try c.op("re");
    }
    try c.op(if (spec.fill != null) (if (bw > 0) "B" else "f") else (if (bw > 0) "S" else "n"));
    try setAppearance(doc, d, r, null, res, c.bytes());
}

// Line

fn buildLine(doc: *Document, d: *Dict, spec: Spec, opacity: ?f64) !void {
    const a = doc.allocator();
    const l = spec.line orelse return error.InvalidAnnotation;
    if (!validRect(l)) return error.InvalidAnnotation;
    const bw = std.math.clamp(spec.width orelse 2, 0.25, 50);
    const col = spec.color orelse [3]f64{ 0.86, 0.15, 0.15 };
    const m = bw + 2;
    const r: [4]f64 = .{ @min(l[0], l[2]) - m, @min(l[1], l[3]) - m, @max(l[0], l[2]) + m, @max(l[1], l[3]) + m };
    try d.put(a, "Rect", try Object.rect(a, r));
    try d.put(a, "L", try Object.rect(a, l));
    try d.put(a, "C", try colorObj(a, col));
    try d.put(a, "BS", try borderStyle(a, bw));

    var c: Content = .init(a);
    const res = try gsPrefix(&c, opacity, false);
    try c.n(bw);
    try c.op("w 1 J");
    try c.RG(col);
    try c.nums(&.{ l[0], l[1] });
    try c.op("m");
    try c.nums(&.{ l[2], l[3] });
    try c.op("l S");
    try setAppearance(doc, d, r, null, res, c.bytes());
}

// Text markup

fn buildMarkup(doc: *Document, d: *Dict, spec: Spec, kind: Kind, opacity: ?f64) !void {
    const a = doc.allocator();
    var quads_buf: [1][4]f64 = undefined;
    const quads: []const [4]f64 = if (spec.quads) |q| q else blk: {
        quads_buf[0] = spec.rect orelse return error.InvalidAnnotation;
        break :blk &quads_buf;
    };
    if (quads.len == 0) return error.InvalidAnnotation;
    const col = spec.color orelse switch (kind) {
        .highlight => [3]f64{ 1.0, 0.86, 0.0 },
        .underline => [3]f64{ 0.1, 0.45, 0.95 },
        else => [3]f64{ 0.9, 0.1, 0.1 },
    };

    var u: [4]f64 = .{ std.math.inf(f64), std.math.inf(f64), -std.math.inf(f64), -std.math.inf(f64) };
    const qp = try a.create(Array);
    qp.* = .empty;
    for (quads) |q_in| {
        if (!validRect(q_in)) return error.InvalidAnnotation;
        const q = normRect(q_in);
        u = .{ @min(u[0], q[0]), @min(u[1], q[1]), @max(u[2], q[2]), @max(u[3], q[3]) };
        for ([_]f64{ q[0], q[3], q[2], q[3], q[0], q[1], q[2], q[1] }) |v| try qp.append(a, Object.num(v));
    }
    const rect: [4]f64 = .{ u[0] - 1, u[1] - 1, u[2] + 1, u[3] + 1 };
    try d.put(a, "Rect", try Object.rect(a, rect));
    try d.put(a, "QuadPoints", .{ .array = qp });
    try d.put(a, "C", try colorObj(a, col));

    var c: Content = .init(a);
    const res = try gsPrefix(&c, opacity, kind == .highlight);
    switch (kind) {
        .highlight => {
            try c.rg(col);
            for (quads) |q_in| {
                const q = normRect(q_in);
                try c.nums(&.{ q[0], q[1], q[2] - q[0], q[3] - q[1] });
                try c.op("re");
            }
            try c.op("f");
        },
        .underline, .strikeout => {
            try c.RG(col);
            for (quads) |q_in| {
                const q = normRect(q_in);
                const h = q[3] - q[1];
                const t = @max(0.5, h * 0.07);
                const y = if (kind == .underline) q[1] + h * 0.08 + t / 2 else q[1] + h * 0.42;
                try c.n(t);
                try c.op("w");
                try c.nums(&.{ q[0], y });
                try c.op("m");
                try c.nums(&.{ q[2], y });
                try c.op("l S");
            }
        },
        .squiggly => {
            try c.RG(col);
            for (quads) |q_in| {
                const q = normRect(q_in);
                const h = q[3] - q[1];
                const t = @max(0.5, h * 0.06);
                const amp = @max(1.0, h * 0.08);
                const step = amp * 2;
                try c.n(t);
                try c.op("w 1 j");
                var x = q[0];
                var up = false;
                try c.nums(&.{ x, q[1] + amp });
                try c.op("m");
                while (x < q[2]) {
                    x = @min(x + step, q[2]);
                    try c.nums(&.{ x, if (up) q[1] + amp * 2 else q[1] });
                    try c.op("l");
                    up = !up;
                }
                try c.op("S");
            }
        },
        else => unreachable,
    }
    try setAppearance(doc, d, rect, null, res, c.bytes());
}

// Ink

fn buildInk(doc: *Document, d: *Dict, spec: Spec, opacity: ?f64) !void {
    const a = doc.allocator();
    const paths = spec.paths orelse return error.InvalidAnnotation;
    const bw = std.math.clamp(spec.width orelse 2, 0.25, 50);
    const col = spec.color orelse [3]f64{ 0.1, 0.25, 0.8 };

    var u: [4]f64 = .{ std.math.inf(f64), std.math.inf(f64), -std.math.inf(f64), -std.math.inf(f64) };
    const ink = try a.create(Array);
    ink.* = .empty;
    var npaths: usize = 0;
    for (paths) |path| {
        if (path.len == 0) continue;
        const pa = try a.create(Array);
        pa.* = .empty;
        for (path) |p| {
            if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) return error.InvalidAnnotation;
            u = .{ @min(u[0], p[0]), @min(u[1], p[1]), @max(u[2], p[0]), @max(u[3], p[1]) };
            try pa.append(a, Object.num(p[0]));
            try pa.append(a, Object.num(p[1]));
        }
        try ink.append(a, .{ .array = pa });
        npaths += 1;
    }
    if (npaths == 0) return error.InvalidAnnotation;
    const m = bw + 1;
    const rect: [4]f64 = .{ u[0] - m, u[1] - m, u[2] + m, u[3] + m };
    try d.put(a, "Rect", try Object.rect(a, rect));
    try d.put(a, "InkList", .{ .array = ink });
    try d.put(a, "C", try colorObj(a, col));
    try d.put(a, "BS", try borderStyle(a, bw));

    var c: Content = .init(a);
    const res = try gsPrefix(&c, opacity, false);
    try c.n(bw);
    try c.op("w 1 J 1 j");
    try c.RG(col);
    for (paths) |path| {
        if (path.len == 0) continue;
        try c.nums(&.{ path[0][0], path[0][1] });
        try c.op("m");
        if (path.len == 1) {
            try c.nums(&.{ path[0][0], path[0][1] });
            try c.op("l");
        } else if (path.len == 2) {
            try c.nums(&.{ path[1][0], path[1][1] });
            try c.op("l");
        } else {
            // Quadratic smoothing through midpoints, emitted as cubic curves.
            var prev = path[0];
            for (1..path.len - 1) |i| {
                const p = path[i];
                const mid: [2]f64 = .{ (p[0] + path[i + 1][0]) / 2, (p[1] + path[i + 1][1]) / 2 };
                try c.nums(&.{
                    prev[0] + 2.0 / 3.0 * (p[0] - prev[0]), prev[1] + 2.0 / 3.0 * (p[1] - prev[1]),
                    mid[0] + 2.0 / 3.0 * (p[0] - mid[0]),   mid[1] + 2.0 / 3.0 * (p[1] - mid[1]),
                    mid[0],                                 mid[1],
                });
                try c.op("c");
                prev = mid;
            }
            const last = path[path.len - 1];
            try c.nums(&.{ last[0], last[1] });
            try c.op("l");
        }
        try c.op("S");
    }
    try setAppearance(doc, d, rect, null, res, c.bytes());
}

// Text helpers (Helvetica metrics, WinAnsiEncoding)

/// Helvetica advance widths (1/1000 em) for WinAnsiEncoding codes 32..255.
const helv_widths = [224]u16{
    // 32..63
    278,  278, 355, 556, 556, 889,  667,  191,  333, 333,  389, 584, 278,  333, 278, 278,
    556,  556, 556, 556, 556, 556,  556,  556,  556, 556,  278, 278, 584,  584, 584, 556,
    // 64..95
    1015, 667, 667, 722, 722, 667,  611,  778,  722, 278,  500, 667, 556,  833, 722, 778,
    667,  778, 722, 667, 611, 722,  667,  944,  667, 667,  611, 278, 278,  278, 469, 556,
    // 96..127
    333,  556, 556, 500, 556, 556,  278,  556,  556, 222,  222, 500, 222,  833, 556, 556,
    556,  556, 333, 500, 278, 556,  500,  722,  500, 500,  500, 334, 260,  334, 584, 350,
    // 128..159
    556,  350, 222, 556, 333, 1000, 556,  556,  333, 1000, 667, 333, 1000, 350, 611, 350,
    350,  222, 222, 333, 333, 350,  556,  1000, 333, 1000, 500, 333, 944,  350, 500, 667,
    // 160..191
    278,  333, 556, 556, 556, 556,  260,  556,  333, 737,  370, 556, 584,  333, 737, 333,
    400,  584, 333, 333, 333, 556,  537,  278,  333, 333,  365, 556, 834,  834, 834, 611,
    // 192..223
    667,  667, 667, 667, 667, 667,  1000, 722,  667, 667,  667, 667, 278,  278, 278, 278,
    722,  722, 778, 778, 778, 778,  778,  584,  778, 722,  722, 722, 722,  667, 667, 611,
    // 224..255
    556,  556, 556, 556, 556, 556,  889,  500,  556, 556,  556, 556, 278,  278, 278, 278,
    556,  556, 556, 556, 556, 556,  556,  584,  611, 556,  556, 556, 556,  500, 556, 500,
};

fn charWidth(b: u8) f64 {
    if (b < 32) return 0;
    return @floatFromInt(helv_widths[b - 32]);
}

fn textWidth(s: []const u8, fs: f64) f64 {
    var w: f64 = 0;
    for (s) |b| w += charWidth(b);
    return w * fs / 1000;
}

const cp1252_high = [32]u21{
    0x20AC, 0,      0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017D, 0,
    0,      0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0, 0x017E, 0x0178,
};

fn toWinAnsi(cp: u21) u8 {
    if (cp == '\n') return '\n';
    if (cp == '\t') return ' ';
    if (cp < 32) return ' ';
    if (cp < 128) return @intCast(cp);
    if (cp >= 0xA0 and cp <= 0xFF) return @intCast(cp);
    for (cp1252_high, 0..) |v, i| if (v == cp) return @intCast(0x80 + i);
    return '?';
}

/// UTF-8 -> WinAnsiEncoding bytes (unmappable characters become '?').
fn winAnsi(a: Allocator, utf8: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < utf8.len) {
        const len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            try out.append(a, '?');
            i += 1;
            continue;
        };
        if (i + len > utf8.len) break;
        const cp = std.unicode.utf8Decode(utf8[i .. i + len]) catch '?';
        i += len;
        if (cp == '\r') continue;
        try out.append(a, toWinAnsi(cp));
    }
    return out.toOwnedSlice(a);
}

/// Greedy word wrap of WinAnsi text to `max_w` points.
fn wrapText(a: Allocator, text: []const u8, fs: f64, max_w: f64) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var paras = std.mem.splitScalar(u8, text, '\n');
    while (paras.next()) |para| {
        var start: usize = 0; // start of the current line
        var last_break: ?usize = null; // index of a space where we may break
        var i: usize = 0;
        while (i < para.len) : (i += 1) {
            if (para[i] == ' ') last_break = i;
            if (textWidth(para[start .. i + 1], fs) > max_w and i > start) {
                if (last_break) |b| if (b > start) {
                    try lines.append(a, para[start..b]);
                    start = b + 1;
                    last_break = null;
                    continue;
                };
                try lines.append(a, para[start..i]);
                start = i;
                last_break = null;
            }
        }
        try lines.append(a, para[start..]);
    }
    return lines.toOwnedSlice(a);
}

fn pdfDate(a: Allocator, unix: i64) ![]u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(unix, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "D:{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{
        yd.year,              md.month.numeric(),      @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

// Image stamps

pub const ImageOptions = struct {
    /// Fit the image into the rectangle keeping its proportions (centered).
    keep_aspect: bool = true,
    contents: ?[]const u8 = null,
    author: ?[]const u8 = null,
};

/// Place a PNG or JPEG as a Stamp annotation, upright on rotated pages.
/// Returns its index in the page's /Annots.
pub fn addImage(doc: *Document, page_index: usize, rect_in: [4]f64, bytes: []const u8, opts: ImageOptions, now: i64, nonce: u64) !usize {
    const a = doc.allocator();
    if (page_index >= try doc.pageCount()) return error.PageOutOfRange;
    var r = normRect(rect_in);
    if (!validRect(r) or r[2] - r[0] < 1 or r[3] - r[1] < 1) return error.InvalidAnnotation;
    const page = try doc.pageDict(page_index);
    const rotation = @mod(try doc.pageRotation(page), 360);
    const sideways = rotation == 90 or rotation == 270;
    const img = try pdf.image.embedImage(doc, bytes, .{});

    // Displayed (upright) width and height.
    var dw = if (sideways) r[3] - r[1] else r[2] - r[0];
    var dh = if (sideways) r[2] - r[0] else r[3] - r[1];
    if (opts.keep_aspect) {
        const ar = @as(f64, @floatFromInt(@max(img.width, 1))) / @as(f64, @floatFromInt(@max(img.height, 1)));
        if (dw / dh > ar) dw = dh * ar else dh = dw / ar;
        const cx = (r[0] + r[2]) / 2;
        const cy = (r[1] + r[3]) / 2;
        const hw = (if (sideways) dh else dw) / 2;
        const hh = (if (sideways) dw else dh) / 2;
        r = .{ cx - hw, cy - hh, cx + hw, cy + hh };
    }

    const d = try Dict.create(a);
    try d.put(a, "Type", .{ .name = "Annot" });
    try d.put(a, "Subtype", .{ .name = "Stamp" });
    try d.put(a, "P", .{ .ref = try doc.pageRef(page_index) });
    const date = try pdfDate(a, now);
    try d.put(a, "NM", Object.str(try std.fmt.allocPrint(a, "pdftools-{x}", .{nonce})));
    try d.put(a, "M", Object.str(date));
    try d.put(a, "CreationDate", Object.str(date));
    try d.put(a, "F", Object.int(4)); // Print
    try d.put(a, "Rect", try Object.rect(a, r));
    if (opts.author) |t| if (t.len > 0) try d.put(a, "T", Object.str(try pdf.textstr.fromUtf8(a, t)));
    if (opts.contents) |c| try d.put(a, "Contents", Object.str(try pdf.textstr.fromUtf8(a, c)));

    var c: Content = .init(a);
    try c.op("q");
    try c.nums(&.{ dw, 0, 0, dh, 0, 0 });
    try c.op("cm /Im0 Do Q");
    const xo = try Dict.create(a);
    try xo.put(a, "Im0", .{ .ref = img.ref });
    const res = try Dict.create(a);
    try res.put(a, "XObject", .{ .dict = xo });
    try setAppearanceRes(doc, d, .{ 0, 0, dw, dh }, uprightMatrix(rotation), res, c.bytes());
    return appendToPage(doc, page, try doc.add(.{ .dict = d }));
}

/// Counter-rotates an appearance so it reads upright on a page displayed
/// with /Rotate `rotation`; the BBox-to-Rect fit (12.5.5) places it.
fn uprightMatrix(rotation: i64) ?[6]f64 {
    return switch (rotation) {
        90 => .{ 0, 1, -1, 0, 0, 0 },
        180 => .{ -1, 0, 0, -1, 0, 0 },
        270 => .{ 0, -1, 1, 0, 0, 0 },
        else => null,
    };
}

// Editing

/// Style changes; null leaves a property as it is.
pub const Style = struct {
    color: ?[3]f64 = null,
    /// [] removes the fill.
    fill: ?[]const f64 = null,
    width: ?f64 = null,
    opacity: ?f64 = null,
    contents: ?[]const u8 = null,
    font_size: ?f64 = null,
};

pub const Change = struct {
    rect: ?[4]f64 = null,
    to_page: ?usize = null,
    style: Style = .{},
};

pub const Location = pdf.formedit.Location;

/// Move, resize or restyle annotation `index` of page `page_index`. Ours
/// are rebuilt; others get /Rect and their geometry (/L, /QuadPoints,
/// /InkList, /Vertices, /CL) mapped, their appearance fitted by viewers.
/// Widgets go through pdf.formedit. Returns where the annotation is now.
pub fn update(doc: *Document, page_index: usize, index: usize, change: Change, now: i64) !Location {
    const a = doc.allocator();
    const count = try doc.pageCount();
    if (page_index >= count) return error.PageOutOfRange;
    if (change.to_page) |tp| if (tp >= count) return error.PageOutOfRange;
    const page = try doc.pageDict(page_index);
    const arr = (try doc.getArray(page, "Annots")) orelse return error.AnnotationNotFound;
    if (index >= arr.items.len) return error.AnnotationNotFound;
    const d = (try doc.resolveDict(arr.items[index])) orelse return error.AnnotationNotFound;
    const subtype = (try doc.getName(d, "Subtype")) orelse return error.UnsupportedAnnotationType;
    const at: Location = .{ .page = page_index, .index = index };
    if (std.mem.eql(u8, subtype, "Widget")) {
        const rect = change.rect orelse ((try doc.getRect(d, "Rect")) orelse return error.InvalidAnnotation);
        return pdf.formedit.moveWidget(doc, at, rect, change.to_page);
    }
    if (std.mem.eql(u8, subtype, "Popup")) return error.UnsupportedAnnotationType;

    const old = (try doc.getRect(d, "Rect")) orelse return error.InvalidAnnotation;
    const rect = if (change.rect) |r| normRect(r) else old;
    if (!validRect(rect) or rect[2] - rect[0] < 1 or rect[3] - rect[1] < 1) return error.InvalidAnnotation;

    const loc = if (change.to_page) |tp| (if (tp != page_index) try movePage(doc, at, tp) else at) else at;
    const dest = try doc.pageDict(loc.page);
    const rotation = try doc.pageRotation(dest);
    try d.put(a, "M", Object.str(try pdfDate(a, now)));
    if (change.style.contents) |c| try d.put(a, "Contents", Object.str(try pdf.textstr.fromUtf8(a, c)));

    const kind = kindOf(subtype);
    if (kind != null and try isOurs(doc, d)) {
        var spec = try specOf(doc, a, d, kind.?, loc.page);
        const m = geometryMargin(kind.?, spec);
        const map: Map = .init(inset(old, m), inset(rect, m));
        spec.rect = rect;
        if (spec.quads) |qs| {
            const out = try a.alloc([4]f64, qs.len);
            for (qs, out) |q, *o| o.* = map.box(q);
            spec.quads = out;
        }
        if (spec.paths) |ps| {
            const out = try a.alloc([]const [2]f64, ps.len);
            for (ps, out) |path, *o| {
                const pts = try a.alloc([2]f64, path.len);
                for (path, pts) |pt, *q| q.* = map.point(pt);
                o.* = pts;
            }
            spec.paths = out;
        }
        if (spec.line) |l| {
            const p0 = map.point(.{ l[0], l[1] });
            const p1 = map.point(.{ l[2], l[3] });
            spec.line = .{ p0[0], p0[1], p1[0], p1[1] };
        }
        const st = change.style;
        if (st.color) |c| spec.color = c;
        if (st.fill) |f| spec.fill = if (f.len >= 3) .{ f[0], f[1], f[2] } else null;
        if (st.width) |w| spec.width = w;
        if (st.opacity) |o| spec.opacity = o;
        if (st.contents) |c| spec.contents = c;
        if (st.font_size) |f| spec.font_size = f;
        for ([_][]const u8{ "IC", "C", "QuadPoints", "InkList", "L" }) |k| _ = d.remove(k);
        try build(doc, d, spec, kind.?, rotation);
    } else {
        const map: Map = .init(old, rect);
        try d.put(a, "Rect", try Object.rect(a, rect));
        for ([_][]const u8{ "L", "QuadPoints", "Vertices", "CL" }) |key| {
            if (try doc.getArray(d, key)) |nums| try mapPairs(doc, nums, map);
        }
        if (try doc.getArray(d, "InkList")) |ink| for (ink.items) |item| {
            if (try doc.resolveArray(item)) |nums| try mapPairs(doc, nums, map);
        };
        if (change.style.color) |c| try d.put(a, "C", try colorObj(a, c));
    }
    if (try doc.getDict(d, "Popup")) |popup| if (try doc.getRect(popup, "Rect")) |pr| {
        const dx = rect[0] - old[0];
        const dy = rect[3] - old[3];
        try popup.put(a, "Rect", try Object.rect(a, .{ pr[0] + dx, pr[1] + dy, pr[2] + dx, pr[3] + dy }));
    };
    return loc;
}

/// Move an annotation (and its pop-up) to the end of another page's /Annots.
fn movePage(doc: *Document, at: Location, to: usize) !Location {
    const a = doc.allocator();
    const page = try doc.pageDict(at.page);
    const arr = (try doc.getArray(page, "Annots")).?;
    const entry = arr.orderedRemove(at.index);
    const d = (try doc.resolveDict(entry)).?;
    var moved: std.ArrayList(Object) = .empty;
    try moved.append(a, entry);
    if (d.get("Popup")) |pv| if (pv.asRef()) |pr| {
        var i: usize = 0;
        while (i < arr.items.len) {
            if (arr.items[i].asRef()) |r| if (r.eql(pr)) {
                try moved.append(a, arr.orderedRemove(i));
                continue;
            };
            i += 1;
        }
    };
    if (arr.items.len == 0) _ = page.remove("Annots");
    const dest_ref = try doc.pageRef(to);
    const dest = try doc.pageDict(to);
    const out = (try doc.getArray(dest, "Annots")) orelse blk: {
        try dest.put(a, "Annots", try Object.newArray(a, &.{}));
        break :blk (try doc.getArray(dest, "Annots")).?;
    };
    const index = out.items.len;
    for (moved.items) |e| {
        try out.append(a, e);
        if (try doc.resolveDict(e)) |md| try md.put(a, "P", .{ .ref = dest_ref });
    }
    return .{ .page = to, .index = index };
}

fn isOurs(doc: *Document, d: *const Dict) !bool {
    const nm = (try doc.getString(d, "NM")) orelse return false;
    return std.mem.startsWith(u8, nm, "pdftools-");
}

/// Maps one box onto another; a zero-width or zero-height source axis
/// (a straight line) is moved by its center instead of scaled.
const Map = struct {
    from: [4]f64,
    to: [4]f64,

    fn init(from: [4]f64, to: [4]f64) Map {
        return .{ .from = from, .to = to };
    }
    fn axis(m: Map, v: f64, comptime i: usize) f64 {
        const fs = m.from[i + 2] - m.from[i];
        const ts = m.to[i + 2] - m.to[i];
        if (fs < 0.01) return v - (m.from[i] + m.from[i + 2]) / 2 + (m.to[i] + m.to[i + 2]) / 2;
        return m.to[i] + (v - m.from[i]) * ts / fs;
    }
    fn point(m: Map, p: [2]f64) [2]f64 {
        return .{ m.axis(p[0], 0), m.axis(p[1], 1) };
    }
    fn box(m: Map, b: [4]f64) [4]f64 {
        const p0 = m.point(.{ b[0], b[1] });
        const p1 = m.point(.{ b[2], b[3] });
        return normRect(.{ p0[0], p0[1], p1[0], p1[1] });
    }
};

fn inset(r: [4]f64, m: f64) [4]f64 {
    const mx = @min(m, (r[2] - r[0]) / 2);
    const my = @min(m, (r[3] - r[1]) / 2);
    return .{ r[0] + mx, r[1] + my, r[2] - mx, r[3] - my };
}

/// Room the builders leave around the geometry inside /Rect.
fn geometryMargin(kind: Kind, spec: Spec) f64 {
    return switch (kind) {
        .line => std.math.clamp(spec.width orelse 2, 0.25, 50) + 2,
        .ink => std.math.clamp(spec.width orelse 2, 0.25, 50) + 1,
        .highlight, .underline, .strikeout, .squiggly => 1,
        else => 0,
    };
}

fn mapPairs(doc: *Document, nums: *Array, map: Map) !void {
    var i: usize = 0;
    while (i + 1 < nums.items.len) : (i += 2) {
        const x = (try doc.resolve(nums.items[i])).asNumber() orelse continue;
        const y = (try doc.resolve(nums.items[i + 1])).asNumber() orelse continue;
        const p = map.point(.{ x, y });
        nums.items[i] = Object.num(p[0]);
        nums.items[i + 1] = Object.num(p[1]);
    }
}

fn numbers(doc: *Document, a: Allocator, arr: *const Array) ![]f64 {
    const out = try a.alloc(f64, arr.items.len);
    for (arr.items, out) |it, *o| o.* = (try doc.resolve(it)).asNumber() orelse 0;
    return out;
}

/// Rebuild a Spec from an annotation this module created.
fn specOf(doc: *Document, a: Allocator, d: *Dict, kind: Kind, page: usize) !Spec {
    var spec: Spec = .{ .page = @intCast(page), .type = @tagName(kind) };
    spec.rect = try doc.getRect(d, "Rect");
    spec.contents = try textOf(doc, a, d, "Contents");
    spec.author = try textOf(doc, a, d, "T");
    if (try doc.getNumber(d, "CA")) |o| spec.opacity = o;
    if (try doc.getDict(d, "BS")) |bs| spec.width = try doc.getNumber(bs, "W");
    const c = try colorOf(doc, d, "C");
    switch (kind) {
        .freetext => {
            spec.fill = c;
            if (try doc.getString(d, "DA")) |da| {
                const info = pdf.forms.parseDa(a, da);
                spec.color = info.rgb;
                if (info.size > 0) spec.font_size = info.size;
            }
        },
        else => {
            spec.color = c;
            spec.fill = try colorOf(doc, d, "IC");
        },
    }
    if (try doc.getArray(d, "QuadPoints")) |qa| {
        const v = try numbers(doc, a, qa);
        const qs = try a.alloc([4]f64, v.len / 8);
        for (qs, 0..) |*q, i| {
            const p = v[i * 8 ..][0..8];
            q.* = .{
                @min(@min(p[0], p[2]), @min(p[4], p[6])), @min(@min(p[1], p[3]), @min(p[5], p[7])),
                @max(@max(p[0], p[2]), @max(p[4], p[6])), @max(@max(p[1], p[3]), @max(p[5], p[7])),
            };
        }
        spec.quads = qs;
    }
    if (try doc.getArray(d, "InkList")) |ink| {
        var paths: std.ArrayList([]const [2]f64) = .empty;
        for (ink.items) |item| {
            const pa = (try doc.resolveArray(item)) orelse continue;
            const v = try numbers(doc, a, pa);
            const pts = try a.alloc([2]f64, v.len / 2);
            for (pts, 0..) |*pt, i| pt.* = .{ v[2 * i], v[2 * i + 1] };
            try paths.append(a, pts);
        }
        spec.paths = paths.items;
    }
    if (try doc.getArray(d, "L")) |la| {
        const v = try numbers(doc, a, la);
        if (v.len >= 4) spec.line = .{ v[0], v[1], v[2], v[3] };
    }
    return spec;
}

fn colorOf(doc: *Document, d: *const Dict, key: []const u8) !?[3]f64 {
    const arr = (try doc.getArray(d, key)) orelse return null;
    if (arr.items.len != 3) return null;
    var col: [3]f64 = undefined;
    for (0..3) |i| col[i] = (try doc.resolve(arr.items[i])).asNumber() orelse 0;
    return col;
}

// Flattening

pub const FlattenScope = struct {
    /// All pages when null.
    pages: ?[]const u32 = null,
    /// Only this annotation.
    only: ?Location = null,
};

/// Draw visible annotations (not widgets, links or pop-ups) into the page
/// content and remove them, with their pop-ups. Annotations without a
/// normal appearance stay. Returns how many were flattened.
pub fn flatten(doc: *Document, scope: FlattenScope) !usize {
    const a = doc.allocator();
    const count = try doc.pageCount();
    var total: usize = 0;
    for (0..count) |pi| {
        if (scope.only) |o| if (o.page != pi) continue;
        if (scope.pages) |ps| if (std.mem.indexOfScalar(u32, ps, @intCast(pi)) == null) continue;
        const page = try doc.pageDict(pi);
        const arr = (try doc.getArray(page, "Annots")) orelse continue;
        var ops: Writer.Allocating = .init(a);
        var drop: std.ArrayList(*Dict) = .empty;
        for (arr.items, 0..) |entry, ai| {
            if (scope.only) |o| if (o.index != ai) continue;
            const d = (try doc.resolveDict(entry)) orelse continue;
            if (!try flattenOne(doc, page, d, &ops.writer)) continue;
            try drop.append(a, d);
            if (try doc.getDict(d, "Popup")) |p| try drop.append(a, p);
            total += 1;
        }
        if (scope.only) |o| if (drop.items.len == 0 and o.index < arr.items.len) return error.InvalidAnnotation;
        if (drop.items.len == 0) continue;
        var i: usize = 0;
        while (i < arr.items.len) {
            const d = try doc.resolveDict(arr.items[i]);
            if (d != null and std.mem.indexOfScalar(*Dict, drop.items, d.?) != null) {
                _ = arr.orderedRemove(i);
                continue;
            }
            i += 1;
        }
        if (arr.items.len == 0) _ = page.remove("Annots");
        if (ops.written().len > 0) {
            try pdf.ops.isolateContent(doc, page);
            try pdf.ops.addContent(doc, page, ops.written(), .after);
        }
    }
    return total;
}

fn flattenOne(doc: *Document, page: *Dict, d: *Dict, w: *Writer) !bool {
    const a = doc.allocator();
    const subtype = (try doc.getName(d, "Subtype")) orelse return false;
    for ([_][]const u8{ "Widget", "Link", "Popup" }) |skip| if (std.mem.eql(u8, subtype, skip)) return false;
    const flags = (try doc.getInt(d, "F")) orelse 0;
    if (flags & (2 | 32) != 0) return false; // Hidden, NoView
    const rect = (try doc.getRect(d, "Rect")) orelse return false;
    const ap = (try doc.getDict(d, "AP")) orelse return false;
    var n_obj = ap.get("N") orelse return false;
    var n_res = try doc.resolve(n_obj);
    if (n_res == .dict) {
        const as = (try doc.getName(d, "AS")) orelse return false;
        n_obj = n_res.dict.get(as) orelse return false;
        n_res = try doc.resolve(n_obj);
    }
    const st = n_res.asStream() orelse return false;
    const ref = n_obj.asRef() orelse try doc.add(n_res);
    try st.dict.put(a, "Type", .{ .name = "XObject" });
    try st.dict.put(a, "Subtype", .{ .name = "Form" });
    const bbox = (try doc.getRect(st.dict, "BBox")) orelse return false;
    var matrix: [6]f64 = .{ 1, 0, 0, 1, 0, 0 };
    if (try doc.getArray(st.dict, "Matrix")) |marr| if (marr.items.len >= 6) {
        for (0..6) |i| matrix[i] = (try doc.resolve(marr.items[i])).asNumber() orelse matrix[i];
    };
    const m = pdf.forms.appearanceMatrix(bbox, matrix, rect) orelse return false;
    const name = try pdf.ops.addXObject(doc, page, ref, "PdftoolsAnnot");

    try w.writeAll("q\n");
    // /CA applies to the whole appearance unless the stream sets its own
    // transparency, as the appearances built here do.
    const ca = (try doc.getNumber(d, "CA")) orelse 1;
    const own_gs = if (try doc.getDict(st.dict, "Resources")) |res| res.contains("ExtGState") else false;
    if (ca < 1 and !own_gs) {
        const gs = try Dict.create(a);
        try gs.put(a, "Type", .{ .name = "ExtGState" });
        try gs.put(a, "CA", Object.num(ca));
        try gs.put(a, "ca", Object.num(ca));
        try pdf.object.writeName(w, try addExtGState(doc, page, gs));
        try w.writeAll(" gs\n");
    }
    for (m) |v| {
        try pdf.object.writeReal(w, v);
        try w.writeByte(' ');
    }
    try w.writeAll("cm\n");
    try pdf.object.writeName(w, name);
    try w.writeAll(" Do\nQ\n");
    return true;
}

fn addExtGState(doc: *Document, page: *Dict, gs: *Dict) ![]const u8 {
    const a = doc.allocator();
    const res = (try doc.getDict(page, "Resources")).?;
    const gss = (try doc.getDict(res, "ExtGState")) orelse blk: {
        const g = try Dict.create(a);
        try res.put(a, "ExtGState", .{ .dict = g });
        break :blk g;
    };
    var n: usize = 1;
    while (true) : (n += 1) {
        const name = try std.fmt.allocPrint(a, "PdftoolsGS{d}", .{n});
        if (!gss.contains(name)) {
            try gss.put(a, name, .{ .dict = gs });
            return name;
        }
    }
}

// Listing and deletion

pub const Option = struct { value: []const u8, label: []const u8 };

pub const WidgetInfo = struct {
    /// Fully qualified.
    name: []const u8,
    /// text, checkbox, radio, button, combo, list, signature or unknown.
    kind: []const u8,
    flags: i64 = 0,
    value: ?[]const u8 = null,
    /// A list box's items selected, when it has several (/V an array;
    /// `value` is the first).
    values: ?[]const []const u8 = null,
    /// /AS of a button widget.
    state: ?[]const u8 = null,
    /// The appearance state that means "checked".
    on_state: ?[]const u8 = null,
    options: []const Option = &.{},
    max_len: ?i64 = null,
    read_only: bool = false,
    multiline: bool = false,
    password: bool = false,
    font_size: ?f64 = null,
    text_color: ?[3]f64 = null,
    /// /Q: 0 left, 1 centered, 2 right.
    alignment: i64 = 0,
    tooltip: ?[]const u8 = null,
    default_value: ?[]const u8 = null,
    border_color: ?[3]f64 = null,
    background_color: ?[3]f64 = null,
    border_width: ?f64 = null,
    /// A push button's caption (MK /CA).
    caption: ?[]const u8 = null,
    /// The events with actions, on the widget or its field (/AA keys: K,
    /// V, C, F, Fo, Bl, E, X, D, U; A for the widget's /A): the editor
    /// sends those it has (see the events endpoint).
    actions: []const []const u8 = &.{},
};

pub const AnnotInfo = struct {
    page: u32,
    /// Position in the page's /Annots; identifies the annotation in ops.
    index: u32,
    subtype: []const u8,
    rect: [4]f64,
    contents: ?[]const u8 = null,
    author: ?[]const u8 = null,
    /// /C; the text colour for FreeText.
    color: ?[3]f64 = null,
    /// /IC; the background (/C) for FreeText.
    fill: ?[3]f64 = null,
    width: ?f64 = null,
    opacity: ?f64 = null,
    font_size: ?f64 = null,
    modified: ?[]const u8 = null,
    name: ?[]const u8 = null,
    hidden: bool = false,
    /// Created by pdftools (its appearance is regenerated on edits).
    ours: bool = false,
    uri: ?[]const u8 = null,
    widget: ?WidgetInfo = null,
};

/// All annotations of all pages. Strings are allocated with `alloc`.
pub fn list(doc: *Document, alloc: Allocator) ![]AnnotInfo {
    var out: std.ArrayList(AnnotInfo) = .empty;
    const n = try doc.pageCount();
    for (0..n) |pi| {
        const page = doc.pageDict(pi) catch continue;
        const arr = (doc.getArray(page, "Annots") catch null) orelse continue;
        for (arr.items, 0..) |item, ai| {
            const d = (doc.resolveDict(item) catch null) orelse continue;
            const info = describe(doc, alloc, d, @intCast(pi), @intCast(ai)) catch continue;
            try out.append(alloc, info);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn textOf(doc: *Document, alloc: Allocator, d: *const Dict, key: []const u8) !?[]const u8 {
    const s = (try doc.getString(d, key)) orelse return null;
    return try pdf.textstr.toUtf8(alloc, s);
}

fn describe(doc: *Document, alloc: Allocator, d: *Dict, page: u32, index: u32) !AnnotInfo {
    const subtype = (try doc.getName(d, "Subtype")) orelse "Unknown";
    const rect = (try doc.getRect(d, "Rect")) orelse [4]f64{ 0, 0, 0, 0 };
    var info: AnnotInfo = .{
        .page = page,
        .index = index,
        .subtype = try alloc.dupe(u8, subtype),
        .rect = rect,
        .contents = try textOf(doc, alloc, d, "Contents"),
        .author = try textOf(doc, alloc, d, "T"),
        .modified = try textOf(doc, alloc, d, "M"),
        .name = try textOf(doc, alloc, d, "NM"),
        .hidden = ((try doc.getInt(d, "F")) orelse 0) & 2 != 0,
        .ours = try isOurs(doc, d),
    };
    info.color = try colorOf(doc, d, "C");
    info.fill = try colorOf(doc, d, "IC");
    info.opacity = try doc.getNumber(d, "CA");
    if (try doc.getDict(d, "BS")) |bs| info.width = try doc.getNumber(bs, "W");
    if (std.mem.eql(u8, subtype, "FreeText")) {
        info.fill = info.color;
        if (try doc.getString(d, "DA")) |da| {
            const di = pdf.forms.parseDa(alloc, da);
            info.color = di.rgb;
            if (di.size > 0) info.font_size = di.size;
        }
    }
    if (std.mem.eql(u8, subtype, "Widget")) {
        info.author = null;
        info.widget = try widgetInfo(doc, alloc, d);
    } else if (std.mem.eql(u8, subtype, "Link")) {
        if (try doc.getDict(d, "A")) |act| {
            if (try doc.getString(act, "URI")) |u| info.uri = try alloc.dupe(u8, u);
        }
    }
    return info;
}

fn inherited(doc: *Document, d: *const Dict, key: []const u8) !?Object {
    var cur: *const Dict = d;
    var depth: usize = 0;
    while (depth < 32) : (depth += 1) {
        if (try doc.getObj(cur, key)) |v| return v;
        cur = (try doc.getDict(cur, "Parent")) orelse return null;
    }
    return null;
}

fn fieldName(doc: *Document, alloc: Allocator, d: *const Dict) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var cur: *const Dict = d;
    var depth: usize = 0;
    while (depth < 32) : (depth += 1) {
        if (try doc.getString(cur, "T")) |t| try parts.append(alloc, try pdf.textstr.toUtf8(alloc, t));
        cur = (try doc.getDict(cur, "Parent")) orelse break;
    }
    std.mem.reverse([]const u8, parts.items);
    return std.mem.join(alloc, ".", parts.items);
}

fn valueString(doc: *Document, alloc: Allocator, v: Object) !?[]const u8 {
    const r = try doc.resolve(v);
    return switch (r) {
        .string => |s| try pdf.textstr.toUtf8(alloc, s.bytes),
        .name => |n| try alloc.dupe(u8, n),
        .array => |arr| if (arr.items.len > 0) try valueString(doc, alloc, arr.items[0]) else null,
        .integer => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
        .real => |f| try std.fmt.allocPrint(alloc, "{d}", .{f}),
        else => null,
    };
}

fn widgetInfo(doc: *Document, alloc: Allocator, d: *Dict) !WidgetInfo {
    const ft: []const u8 = if (try inherited(doc, d, "FT")) |v| (v.asName() orelse "") else "";
    const flags: i64 = if (try inherited(doc, d, "Ff")) |v| (v.asInt() orelse 0) else 0;
    var w: WidgetInfo = .{
        .name = try fieldName(doc, alloc, d),
        .kind = "unknown",
        .flags = flags,
        .read_only = flags & 1 != 0,
    };
    if (std.mem.eql(u8, ft, "Tx")) {
        w.kind = "text";
        w.multiline = flags & (1 << 12) != 0;
        w.password = flags & (1 << 13) != 0;
        if (try inherited(doc, d, "MaxLen")) |v| w.max_len = v.asInt();
    } else if (std.mem.eql(u8, ft, "Btn")) {
        w.kind = if (flags & (1 << 16) != 0) "button" else if (flags & (1 << 15) != 0) "radio" else "checkbox";
    } else if (std.mem.eql(u8, ft, "Ch")) {
        w.kind = if (flags & (1 << 17) != 0) "combo" else "list";
    } else if (std.mem.eql(u8, ft, "Sig")) {
        w.kind = "signature";
    }
    if (try inherited(doc, d, "V")) |v| {
        w.value = try valueString(doc, alloc, v);
        if (std.mem.eql(u8, w.kind, "list")) if ((try doc.resolve(v)).asArray()) |arr| {
            var vals: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| if (try valueString(doc, alloc, item)) |t| try vals.append(alloc, t);
            w.values = vals.items;
        };
    }
    if (try doc.getName(d, "AS")) |as| w.state = try alloc.dupe(u8, as);
    // A state dictionary, not a single appearance stream: its keys are the states.
    if (try doc.getDict(d, "AP")) |ap| if (ap.get("N")) |n| switch (try doc.resolve(n)) {
        .dict => |nd| for (nd.entries.items) |e| {
            if (!std.mem.eql(u8, e.key, "Off")) {
                w.on_state = try alloc.dupe(u8, e.key);
                break;
            }
        },
        else => {},
    };
    if (try inherited(doc, d, "Opt")) |ov| if (ov.asArray()) |opts| {
        var list_opts: std.ArrayList(Option) = .empty;
        for (opts.items) |o| {
            const r = try doc.resolve(o);
            switch (r) {
                .array => |pair| if (pair.items.len >= 2) {
                    const ev = (try valueString(doc, alloc, pair.items[0])) orelse "";
                    const lv = (try valueString(doc, alloc, pair.items[1])) orelse ev;
                    try list_opts.append(alloc, .{ .value = ev, .label = lv });
                },
                else => if (try valueString(doc, alloc, r)) |s| try list_opts.append(alloc, .{ .value = s, .label = s }),
            }
        }
        w.options = try list_opts.toOwnedSlice(alloc);
    };
    if (try inherited(doc, d, "DA")) |da| if (da.asString()) |s| {
        const info = pdf.forms.parseDa(alloc, s);
        w.font_size = info.size;
        w.text_color = info.rgb;
    };
    if (try inherited(doc, d, "Q")) |q| w.alignment = q.asInt() orelse 0;
    if (try inherited(doc, d, "TU")) |tu| w.tooltip = try valueString(doc, alloc, tu);
    if (try inherited(doc, d, "DV")) |dv| w.default_value = try valueString(doc, alloc, dv);
    if (try doc.getDict(d, "MK")) |mk| {
        w.border_color = try colorOf(doc, mk, "BC");
        w.background_color = try colorOf(doc, mk, "BG");
    }
    if (try doc.getDict(d, "BS")) |bs| w.border_width = try doc.getNumber(bs, "W");
    if (std.mem.eql(u8, w.kind, "button")) if (try doc.getDict(d, "MK")) |mk| if (try doc.getString(mk, "CA")) |ca| {
        w.caption = try pdf.forms.decodeText(alloc, ca);
    };
    w.actions = try widgetActions(doc, alloc, d);
    return w;
}

const action_keys = [_][]const u8{ "K", "V", "C", "F", "Fo", "Bl", "E", "X", "D", "U" };

/// The events a widget, or its field, has actions for.
fn widgetActions(doc: *Document, alloc: Allocator, d: *Dict) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var dicts: [2]?*Dict = .{ d, null };
    // The field's own dictionary, when the widget is a kid without a name.
    if (d.get("T") == null) dicts[1] = try doc.getDict(d, "Parent");
    for (action_keys) |key| for (dicts) |dm| {
        const x = dm orelse continue;
        const aa = (try doc.getDict(x, "AA")) orelse continue;
        if (aa.get(key) != null) {
            try out.append(alloc, key);
            break;
        }
    };
    if (d.get("A") != null) try out.append(alloc, "A");
    return out.toOwnedSlice(alloc);
}

/// Delete annotation `index` of page `page_index` with its pop-up. A
/// widget is removed from its field, and the field from the form when it
/// has no widgets left.
pub fn delete(doc: *Document, page_index: usize, index: usize) !void {
    if (page_index >= try doc.pageCount()) return error.PageOutOfRange;
    const page = try doc.pageDict(page_index);
    const arr = (try doc.getArray(page, "Annots")) orelse return error.AnnotationNotFound;
    if (index >= arr.items.len) return error.AnnotationNotFound;
    const item = arr.items[index];
    var popup: ?Ref = null;
    if (try doc.resolveDict(item)) |d| {
        if (d.getName("Subtype")) |st| if (std.mem.eql(u8, st, "Widget")) return pdf.formedit.deleteWidget(doc, .{ .page = page_index, .index = index });
        if (d.get("Popup")) |p| popup = p.asRef();
    }
    _ = arr.orderedRemove(index);
    if (popup) |pr| {
        var i: usize = 0;
        while (i < arr.items.len) {
            if (arr.items[i].asRef()) |r| if (r.eql(pr)) {
                _ = arr.orderedRemove(i);
                continue;
            };
            i += 1;
        }
    }
}

test "add, list and delete annotations" {
    const gpa = std.testing.allocator;
    const bytes = try pdf.document.buildTestPdf(gpa, 2);
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{ .borrow = true });
    defer doc.deinit();

    const kinds = [_][]const u8{ "text", "freetext", "square", "circle", "highlight", "underline", "strikeout", "squiggly" };
    for (kinds) |k| {
        _ = try add(doc, .{ .page = 0, .type = k, .rect = .{ 100, 100, 220, 140 }, .contents = "Hello wörld, a fairly long line that wraps" }, 1_700_000_000, 1);
    }
    const strokes = [_][]const [2]f64{&.{ .{ 10, 10 }, .{ 20, 30 }, .{ 40, 35 }, .{ 50, 20 } }};
    _ = try add(doc, .{ .page = 1, .type = "ink", .paths = &strokes }, 0, 2);
    _ = try add(doc, .{ .page = 1, .type = "line", .line = .{ 10, 10, 100, 100 } }, 0, 3);
    try std.testing.expectError(error.UnsupportedAnnotationType, add(doc, .{ .page = 0, .type = "bogus" }, 0, 0));

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const items = try list(doc, arena.allocator());
    try std.testing.expectEqual(@as(usize, kinds.len + 2), items.len);
    try std.testing.expectEqualStrings("FreeText", items[1].subtype);
    try std.testing.expectEqualStrings("Hello wörld, a fairly long line that wraps", items[1].contents.?);

    const out = try pdf.writer.saveToBytes(doc, gpa, .{});
    defer gpa.free(out);
    const doc2 = try Document.open(gpa, out, .{ .borrow = true });
    defer doc2.deinit();
    try delete(doc2, 0, 0);
    const items2 = try list(doc2, arena.allocator());
    try std.testing.expectEqual(@as(usize, kinds.len + 1), items2.len);
    try std.testing.expectEqualStrings("FreeText", items2[0].subtype);
}

test "wrapText" {
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const lines = try wrapText(arena.allocator(), "the quick brown fox\njumps", 10, 60);
    try std.testing.expect(lines.len >= 3);
    try std.testing.expectEqualStrings("jumps", lines[lines.len - 1]);
}

fn testPng(a: Allocator) ![]u8 {
    // 2x1 RGB: red, blue.
    const rows = [_]u8{ 0, 255, 0, 0, 0, 0, 255 };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "\x89PNG\r\n\x1a\n");
    const z = try pdf.filters.flateEncode(a, &rows, .default);
    const ihdr = [_]u8{ 0, 0, 0, 2, 0, 0, 0, 1, 8, 2, 0, 0, 0 };
    for ([_]struct { []const u8, []const u8 }{ .{ "IHDR", &ihdr }, .{ "IDAT", z }, .{ "IEND", "" } }) |ch| {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(ch[1].len), .big);
        try out.appendSlice(a, &len);
        try out.appendSlice(a, ch[0]);
        try out.appendSlice(a, ch[1]);
        var crc = std.hash.Crc32.init();
        crc.update(ch[0]);
        crc.update(ch[1]);
        var cb: [4]u8 = undefined;
        std.mem.writeInt(u32, &cb, crc.final(), .big);
        try out.appendSlice(a, &cb);
    }
    return out.items;
}

test "image stamps, moving, restyling and flattening" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const bytes = try pdf.document.buildTestPdf(gpa, 2);
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{ .borrow = true });
    defer doc.deinit();

    // A 2:1 image in a square keeps its proportions.
    const si = try addImage(doc, 0, .{ 100, 100, 200, 200 }, try testPng(arena.allocator()), .{ .contents = "Signature" }, 0, 1);
    var items = try list(doc, arena.allocator());
    try std.testing.expectEqualStrings("Stamp", items[0].subtype);
    try std.testing.expect(items[0].ours);
    try std.testing.expectEqualSlices(f64, &.{ 100, 125, 200, 175 }, &items[0].rect);

    const sq = try add(doc, .{ .page = 0, .type = "square", .rect = .{ 300, 300, 400, 350 }, .width = 4 }, 0, 2);
    const ink_paths = [_][]const [2]f64{&.{ .{ 10, 10 }, .{ 50, 30 } }};
    const ink = try add(doc, .{ .page = 0, .type = "ink", .paths = &ink_paths, .width = 2 }, 0, 3);

    // Resize ours: the shape is rebuilt for the new box with the old border.
    _ = try update(doc, 0, sq, .{ .rect = .{ 300, 300, 500, 400 }, .style = .{ .color = .{ 0, 0, 1 } } }, 0);
    const sd = (try doc.resolveDict((try doc.getArray(try doc.pageDict(0), "Annots")).?.items[sq])).?;
    try std.testing.expectEqualSlices(f64, &.{ 300, 300, 500, 400 }, &(try doc.getRect(sd, "Rect")).?);
    try std.testing.expectEqual(@as(?f64, 4), try doc.getNumber((try doc.getDict(sd, "BS")).?, "W"));

    // Moving ink maps its points; to another page it lands at the end.
    const loc = try update(doc, 0, ink, .{ .rect = .{ 107, 207, 151, 233 }, .to_page = 1 }, 0);
    try std.testing.expectEqual(Location{ .page = 1, .index = 0 }, loc);
    items = try list(doc, arena.allocator());
    const moved = items[items.len - 1];
    try std.testing.expectEqual(@as(u32, 1), moved.page);
    try std.testing.expectApproxEqAbs(@as(f64, 107), moved.rect[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 233), moved.rect[3], 1e-6);

    // Flatten the stamp only: it leaves /Annots and draws in the content.
    try std.testing.expectEqual(@as(usize, 1), try flatten(doc, .{ .only = .{ .page = 0, .index = si } }));
    const content = try doc.pageContents(try doc.pageDict(0));
    try std.testing.expect(std.mem.indexOf(u8, content, "/PdftoolsAnnot1 Do") != null);
    items = try list(doc, arena.allocator());
    try std.testing.expectEqualStrings("Square", items[0].subtype);
    try std.testing.expectEqual(@as(usize, 2), try flatten(doc, .{}));
    try std.testing.expectEqual(@as(usize, 0), (try list(doc, arena.allocator())).len);

    const out = try pdf.writer.saveToBytes(doc, gpa, .{});
    defer gpa.free(out);
    const re = try Document.open(gpa, out, .{ .borrow = true });
    defer re.deinit();
    try std.testing.expectEqual(@as(usize, 2), try re.pageCount());
}

test "foreign annotations keep their appearance and move their geometry" {
    const gpa = std.testing.allocator;
    const bytes = try pdf.document.buildTestPdf(gpa, 1);
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{ .borrow = true });
    defer doc.deinit();
    const index = try add(doc, .{ .page = 0, .type = "line", .line = .{ 10, 10, 110, 10 } }, 0, 1);
    const d = (try doc.resolveDict((try doc.getArray(try doc.pageDict(0), "Annots")).?.items[index])).?;
    try d.put(doc.allocator(), "NM", Object.str("foreign"));
    const ap_before = d.get("AP").?.dict.get("N").?.ref;
    _ = try update(doc, 0, index, .{ .rect = .{ 6, 106, 114, 114 } }, 0);
    try std.testing.expect(d.get("AP").?.dict.get("N").?.ref.eql(ap_before));
    const l = (try doc.getArray(d, "L")).?;
    try std.testing.expectApproxEqAbs(@as(f64, 110), l.items[1].asNumber().?, 1e-6);

    // Widgets are deleted together with their field.
    _ = try pdf.formedit.addField(doc, .{ .type = .text, .page = 0, .rect = .{ 72, 600, 300, 620 } });
    try delete(doc, 0, 1);
    try std.testing.expectEqual(@as(usize, 0), (try pdf.forms.listFields(doc, gpa)).len);
}
