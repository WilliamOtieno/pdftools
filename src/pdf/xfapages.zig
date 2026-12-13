//! The pages of an XFA-only form as ordinary PDF pages: the form merged
//! with its data (xfa.formView, after the scripts that run when it
//! opens) is laid out (xfalayout.zig) and drawn as page content, and the
//! XFA is removed. `pdftools render` draws such a form this way, and
//! `pdftools flatten` writes it.
//!
//! Drawn: borders (edges, round corners; solid, linear and radial
//! gradient fills as shadings, pattern and stipple fills as tiling
//! patterns), captions and values (plain and rich text, xfatext.zig),
//! check box and radio button marks, choice lists, buttons, comb fields
//! (a character a cell, with the cell dividers), barcodes (barcode.zig),
//! signature fields (their border and the tag of an unsigned field), and
//! the text, rectangle, line, arc and image draws. Fields are drawn as
//! they look, not as form fields. Turned content is drawn turned (a cm
//! about its top left corner); a field or draw split over content areas
//! draws its lines in each part, clipped to it, with its border around
//! each part unless the border's break is open (then, as for containers,
//! the part above has no bottom edge and the part below no top edge).
//!
//! Text is drawn with the fonts that measured it (xfafont.zig): a font
//! file the PDF holds is used again, the bundled fonts are embedded as
//! subsets; both as Type 0 fonts with a ToUnicode CMap (fontembed.zig),
//! so any character can be drawn and extracted again. Without font
//! programs (no bundled fonts and none in the PDF) the Standard 14 fonts
//! draw WinAnsi text.
//!
//! Images come from the image element's content (base64 or not), or from
//! its href: an image the PDF holds by that name (the /XFAImages name
//! tree), a data: URI, or a file named by a relative path: one given for
//! the form (Options.images, the editor's uploads), else under the PDF's
//! directory (Options.base_dir) by its real path, links followed. Nothing
//! is fetched from the network. PNG, JPEG, GIF, BMP and TIFF are read.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const xfa = @import("xfa.zig");
const xml = @import("xml.zig");
const lay = @import("xfalayout.zig");
const xfatext = @import("xfatext.zig");
const xfafont = @import("xfafont.zig");
const fontembed = @import("fontembed.zig");
const sysfonts = @import("sysfonts.zig");
const barcode = @import("barcode.zig");
const filters = @import("filters.zig");
const nametree = @import("nametree.zig");
const std14 = @import("std14.zig");
const object = @import("object.zig");
const document = @import("document.zig");
const image = @import("image.zig");
const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;
const Ref = object.Ref;
const Rect = lay.Rect;
const Color = lay.Color;

pub const Error = xfa.Error || lay.Error;

pub const Options = struct {
    /// Run the scripts that run when the form opens (initialize,
    /// calculations) first.
    scripts: bool = true,
    now: i64 = 0,
    max_pages: usize = lay.max_pages,
    /// The bundled fonts: text the PDF's own fonts cannot draw is drawn
    /// with these. Null: the Standard 14 fonts stand in for them.
    std_fonts: ?*const xfafont.StdFonts = null,
    /// Images an href names by a relative path are read from this
    /// directory (the PDF's), with `io`; only regular files whose real
    /// path is under the directory's. Null: they are not read.
    base_dir: ?std.Io.Dir = null,
    io: ?std.Io = null,
    /// Images given for the form by the path an href names them with
    /// (localImagePath); they come before base_dir.
    images: ?*const Images = null,
    /// The system's fonts (one cache for the process), for characters no
    /// font of the PDF and no bundled font has; null: the missing-glyph
    /// box is drawn for them.
    system_fonts: ?*sysfonts.Cache = null,
};

/// Images given for a form (the editor's uploads), by the relative path
/// an href names them with (localImagePath).
pub const Images = struct {
    ctx: *anyopaque,
    /// A copy in `a` of the image given for `path`; null when none is.
    readFn: *const fn (ctx: *anyopaque, a: Allocator, path: []const u8) Allocator.Error!?[]const u8,
    hasFn: *const fn (ctx: *anyopaque, path: []const u8) bool,
};

pub const Result = struct {
    pages: usize,
    /// What the layout left out (document arena).
    notes: []const []const u8,
    /// What the form's scripts reported (document arena).
    script_notes: []const xfa.Note,
};

/// Lay out an XFA-only form, make its pages the document's pages, and
/// remove the XFA (/XFA, /NeedsRendering, and the AcroForm when it has no
/// fields). Null when the document has no XFA template; the document is
/// unchanged then, and on errors.
pub fn drawForm(doc: *Document, gpa: Allocator, opts: Options) Error!?Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const view = (try xfa.formView(doc, a, .{ .scripts = opts.scripts, .now = opts.now })) orelse return null;
    const book = try xfafont.Book.init(a, doc, opts.std_fonts);
    book.useSystemFonts(opts.system_fonts);
    defer book.deinit();
    const laid = try lay.layout(a, view, .{ .max_pages = opts.max_pages, .fonts = book });
    var res: Resources = .{ .doc = doc, .a = a, .opts = opts, .emb = .{ .doc = doc, .a = a } };
    const refs = try a.alloc(Ref, laid.pages.len);
    for (laid.pages, refs) |p, *r| r.* = try paintPage(a, &res, p);
    try res.emb.finish();
    try doc.setPages(refs);
    try dropXfa(doc);
    const da = doc.allocator();
    const notes = try da.alloc([]const u8, laid.notes.len);
    for (laid.notes, notes) |n, *o| o.* = try da.dupe(u8, n);
    const script_notes = try da.alloc(xfa.Note, view.notes.len);
    for (view.notes, script_notes) |n, *o| {
        o.* = n;
        o.text = try da.dupe(u8, n.text);
    }
    return .{ .pages = refs.len, .notes = notes, .script_notes = script_notes };
}

/// Remove the XFA once its pages are drawn.
fn dropXfa(doc: *Document) Error!void {
    const cat = try doc.catalog();
    _ = cat.remove("NeedsRendering");
    const af = (try doc.getDict(cat, "AcroForm")) orelse return;
    _ = af.remove("XFA");
    const fields = try doc.getArray(af, "Fields");
    if (fields == null or fields.?.items.len == 0) _ = cat.remove("AcroForm");
}

/// Fonts and images shared by the pages.
const Resources = struct {
    doc: *Document,
    a: Allocator,
    opts: Options,
    fonts: [std14.all.len]?Ref = @splat(null),
    emb: fontembed.Embedder,
    /// Images by what holds them, the look or the data element (null:
    /// not decodable).
    images: std.AutoHashMapUnmanaged(usize, ?image.EmbeddedImage) = .empty,
    /// Images by href.
    named: std.StringHashMapUnmanaged(?image.EmbeddedImage) = .empty,

    fn font(r: *Resources, i: usize) Error!Ref {
        if (r.fonts[i]) |ref| return ref;
        const a = r.doc.allocator();
        const m = std14.all[i];
        const d = try Dict.create(a);
        try d.put(a, "Type", .{ .name = "Font" });
        try d.put(a, "Subtype", .{ .name = "Type1" });
        try d.put(a, "BaseFont", .{ .name = m.name });
        if (!m.isSymbolic()) try d.put(a, "Encoding", .{ .name = "WinAnsiEncoding" });
        const ref = try r.doc.add(.{ .dict = d });
        r.fonts[i] = ref;
        return ref;
    }
};

fn fontIndex(m: *const std14.Metrics) usize {
    for (std14.all, 0..) |x, i| if (x == m) return i;
    return 0;
}

const max_image_text = 48 << 20;

fn paintPage(a: Allocator, res: *Resources, p: lay.Page) Error!Ref {
    const doc = res.doc;
    const da = doc.allocator();
    var aw: Writer.Allocating = .init(da);
    var P: Painter = .{ .a = a, .res = res, .w = &aw.writer, .page_h = p.h };
    if (p.master) |m| try P.box(m, 0, 0, 0);
    for (p.content) |pl| try P.box(pl.box, pl.x, pl.y, 0);
    const contents = try doc.addStream(null, aw.written());

    const resources = try Dict.create(da);
    var font_dict: ?*Dict = null;
    for (P.used_fonts, 0..) |used, i| {
        if (!used) continue;
        const fd = font_dict orelse blk: {
            const d = try Dict.create(da);
            font_dict = d;
            break :blk d;
        };
        try fd.put(da, try std.fmt.allocPrint(da, "F{d}", .{i}), .{ .ref = try res.font(i) });
    }
    for (P.used_outs.items) |o| {
        const fd = font_dict orelse blk: {
            const d = try Dict.create(da);
            font_dict = d;
            break :blk d;
        };
        try fd.put(da, try std.fmt.allocPrint(da, "X{d}", .{o.index}), .{ .ref = o.ref });
    }
    if (font_dict) |fd| try resources.put(da, "Font", .{ .dict = fd });
    try named(da, resources, "XObject", "Im", P.used_images.items);
    try named(da, resources, "Shading", "Sh", P.shadings.items);
    try named(da, resources, "Pattern", "P", P.patterns.items);
    const page = try Dict.create(da);
    try page.put(da, "Type", .{ .name = "Page" });
    try page.put(da, "MediaBox", try Object.rect(da, .{ 0, 0, p.w, p.h }));
    try page.put(da, "Resources", .{ .dict = resources });
    try page.put(da, "Contents", .{ .ref = contents });
    return doc.add(.{ .dict = page });
}

/// A resource category of numbered names: prefix0, prefix1 ...
fn named(da: Allocator, resources: *Dict, key: []const u8, prefix: []const u8, refs: []const Ref) Error!void {
    if (refs.len == 0) return;
    const d = try Dict.create(da);
    for (refs, 0..) |ref, i| try d.put(da, try std.fmt.allocPrint(da, "{s}{d}", .{ prefix, i }), .{ .ref = ref });
    try resources.put(da, key, .{ .dict = d });
}

/// Where a glyph's font is: a Standard 14 font (by index) or a font of
/// the embedder.
const Target = union(enum) { std: usize, out: *fontembed.Out };

/// A line drawn over text: underline, line-through, overline, a leader.
const Deco = struct { x0: f64, x1: f64, y: f64, thick: f64, color: Color, dots: bool = false };

/// Millimetres in points.
const mm = 72.0 / 25.4;

const Painter = struct {
    a: Allocator,
    res: *Resources,
    w: *Writer,
    page_h: f64,
    used_fonts: [std14.all.len]bool = @splat(false),
    used_outs: std.ArrayList(*fontembed.Out) = .empty,
    used_images: std.ArrayList(Ref) = .empty,
    shadings: std.ArrayList(Ref) = .empty,
    patterns: std.ArrayList(Ref) = .empty,
    // Text state inside BT ... ET.
    cur_target: ?Target = null,
    cur_color: ?Color = null,
    /// Drawing a part of a field or draw split over content areas: the
    /// band of the page it shows (lines of text outside it are left out).
    shown: ?[2]f64 = null,

    fn put(P: *Painter, comptime fmt: []const u8, args: anytype) Error!void {
        P.w.print(fmt, args) catch return error.OutOfMemory;
    }

    fn num(P: *Painter, v: f64) Error!void {
        object.writeReal(P.w, @round(v * 1000) / 1000) catch return error.OutOfMemory;
        P.w.writeByte(' ') catch return error.OutOfMemory;
    }

    fn nums(P: *Painter, vs: []const f64) Error!void {
        for (vs) |v| try P.num(v);
    }

    fn op(P: *Painter, s: []const u8) Error!void {
        P.w.writeAll(s) catch return error.OutOfMemory;
        P.w.writeByte('\n') catch return error.OutOfMemory;
    }

    /// PDF y of XFA y (measured down from the top of the page).
    fn py(P: *const Painter, y: f64) f64 {
        return P.page_h - y;
    }

    fn fillColor(P: *Painter, c: Color) Error!void {
        try P.nums(&.{ c[0], c[1], c[2] });
        try P.op("rg");
    }

    fn strokeColor(P: *Painter, c: Color) Error!void {
        try P.nums(&.{ c[0], c[1], c[2] });
        try P.op("RG");
    }

    fn rectPath(P: *Painter, r: Rect) Error!void {
        try P.nums(&.{ r.x, P.py(r.y + r.h), r.w, r.h });
        try P.op("re");
    }

    /// A rectangle with round corners of radius `rad`.
    fn roundRectPath(P: *Painter, r: Rect, rad0: f64) Error!void {
        const rad = @min(rad0, @min(r.w, r.h) / 2);
        if (rad <= 0) return P.rectPath(r);
        const k = rad * 0.5523;
        const x0 = r.x;
        const x1 = r.x + r.w;
        const y0 = P.py(r.y + r.h);
        const y1 = P.py(r.y);
        try P.nums(&.{ x0 + rad, y0 });
        try P.op("m");
        try P.nums(&.{ x1 - rad, y0 });
        try P.op("l");
        try P.nums(&.{ x1 - rad + k, y0, x1, y0 + rad - k, x1, y0 + rad });
        try P.op("c");
        try P.nums(&.{ x1, y1 - rad });
        try P.op("l");
        try P.nums(&.{ x1, y1 - rad + k, x1 - rad + k, y1, x1 - rad, y1 });
        try P.op("c");
        try P.nums(&.{ x0 + rad, y1 });
        try P.op("l");
        try P.nums(&.{ x0 + rad - k, y1, x0, y1 - rad + k, x0, y1 - rad });
        try P.op("c");
        try P.nums(&.{ x0, y0 + rad });
        try P.op("l");
        try P.nums(&.{ x0, y0 + rad - k, x0 + rad - k, y0, x0 + rad, y0 });
        try P.op("c h");
    }

    fn dash(P: *Painter, e: lay.Edge) Error!void {
        const t = @max(e.thickness, 0.5);
        switch (e.stroke) {
            .dashed => try P.put("[{d:.3} {d:.3}] 0 d\n", .{ 3 * t, 3 * t }),
            .dotted => try P.put("[{d:.3} {d:.3}] 0 d\n", .{ t, 2 * t }),
            .dash_dot => try P.put("[{d:.3} {d:.3} {d:.3} {d:.3}] 0 d\n", .{ 3 * t, 2 * t, t, 2 * t }),
            .dash_dot_dot => try P.put("[{d:.3} {d:.3} {d:.3} {d:.3} {d:.3} {d:.3}] 0 d\n", .{ 3 * t, 2 * t, t, 2 * t, t, 2 * t }),
            else => try P.op("[] 0 d"),
        }
    }

    /// The colour of an edge on side `side` (top, right, bottom, left):
    /// lowered and raised edges are darker on two sides, lighter on the others.
    fn edgeColor(e: lay.Edge, side: usize) Color {
        const dark = side == 0 or side == 3;
        const light: Color = .{ 0.75, 0.75, 0.75 };
        return switch (e.stroke) {
            .lowered => if (dark) e.color else light,
            .raised => if (dark) light else e.color,
            else => e.color,
        };
    }

    // Fills

    /// Paint the current path (already a clip) with a fill over `r`.
    fn paintFill(P: *Painter, f: lay.Fill, r: Rect) Error!void {
        if (f.gradient != .none) {
            const i = try P.shading(f, r);
            try P.put("/Sh{d} sh\n", .{i});
            return;
        }
        if (f.pattern != null or f.stipple != null) {
            const i = try P.pattern(f);
            try P.put("/Pattern cs /P{d} scn\n", .{i});
            try P.rectPath(r);
            try P.op("f");
            return;
        }
        try P.fillColor(f.color);
        try P.rectPath(r);
        try P.op("f");
    }

    /// A gradient fill as a shading: linear from one side to the other,
    /// radial from the middle to the corners (toEdge) or back (toCenter);
    /// from the fill colour to the gradient's.
    fn shading(P: *Painter, f: lay.Fill, r: Rect) Error!usize {
        const doc = P.res.doc;
        const a = doc.allocator();
        var c0 = f.color;
        var c1 = f.end;
        const sh = try Dict.create(a);
        const x0 = r.x;
        const x1 = r.x + r.w;
        const top = P.py(r.y);
        const bottom = P.py(r.y + r.h);
        switch (f.gradient) {
            .to_right, .to_left, .to_top, .to_bottom, .none => {
                try sh.put(a, "ShadingType", .{ .integer = 2 });
                const coords: [4]f64 = switch (f.gradient) {
                    .to_left => .{ x1, top, x0, top },
                    .to_top => .{ x0, bottom, x0, top },
                    .to_bottom => .{ x0, top, x0, bottom },
                    else => .{ x0, top, x1, top },
                };
                try sh.put(a, "Coords", try numArray(a, &coords));
            },
            .to_edge, .to_center => {
                if (f.gradient == .to_center) std.mem.swap(Color, &c0, &c1);
                try sh.put(a, "ShadingType", .{ .integer = 3 });
                const cx = r.x + r.w / 2;
                const cy = P.py(r.y + r.h / 2);
                const rad = @max(0.01, @sqrt(r.w * r.w + r.h * r.h) / 2);
                try sh.put(a, "Coords", try numArray(a, &.{ cx, cy, 0, cx, cy, rad }));
            },
        }
        try sh.put(a, "ColorSpace", .{ .name = "DeviceRGB" });
        const func = try Dict.create(a);
        try func.put(a, "FunctionType", .{ .integer = 2 });
        try func.put(a, "Domain", try numArray(a, &.{ 0, 1 }));
        try func.put(a, "C0", try numArray(a, &.{ c0[0], c0[1], c0[2] }));
        try func.put(a, "C1", try numArray(a, &.{ c1[0], c1[1], c1[2] }));
        try func.put(a, "N", .{ .integer = 1 });
        try sh.put(a, "Function", .{ .dict = func });
        try sh.put(a, "Extend", try Object.newArray(a, &.{ .{ .boolean = true }, .{ .boolean = true } }));
        try P.shadings.append(P.a, try doc.add(.{ .dict = sh }));
        return P.shadings.items.len - 1;
    }

    /// A pattern or stipple fill as a tiling pattern: lines (hatching) or
    /// dots of the pattern's colour over the fill colour.
    fn pattern(P: *Painter, f: lay.Fill) Error!usize {
        const doc = P.res.doc;
        const a = doc.allocator();
        var aw: Writer.Allocating = .init(a);
        var T: Painter = .{ .a = P.a, .res = P.res, .w = &aw.writer, .page_h = 0 };
        const cell: f64 = if (f.stipple != null) 2 else 5;
        try T.fillColor(f.color);
        try T.nums(&.{ 0, 0, cell, cell });
        try T.op("re f");
        if (f.stipple) |rate| {
            if (rate > 0) {
                const side = cell * @sqrt(@min(rate, 1));
                try T.fillColor(f.end);
                try T.nums(&.{ 0, 0, side, side });
                try T.op("re f");
            }
        } else if (f.pattern) |h| {
            try T.strokeColor(f.end);
            try T.op("0.6 w 0 J");
            const half = cell / 2;
            const horizontal = h == .horizontal or h == .cross_hatch;
            const vertical = h == .vertical or h == .cross_hatch;
            const rising = h == .diagonal_right or h == .cross_diagonal;
            const falling = h == .diagonal_left or h == .cross_diagonal;
            if (horizontal) try T.put("0 {d:.3} m {d:.3} {d:.3} l S\n", .{ half, cell, half });
            if (vertical) try T.put("{d:.3} 0 m {d:.3} {d:.3} l S\n", .{ half, half, cell });
            for ([_]f64{ -1, 0, 1 }) |k| {
                if (rising) try T.put("{d:.3} {d:.3} m {d:.3} {d:.3} l S\n", .{ -cell, -cell + k * cell, 2 * cell, 2 * cell + k * cell });
                if (falling) try T.put("{d:.3} {d:.3} m {d:.3} {d:.3} l S\n", .{ -cell, 2 * cell + k * cell, 2 * cell, -cell + k * cell });
            }
        }
        const d = try Dict.create(a);
        try d.put(a, "Type", .{ .name = "Pattern" });
        try d.put(a, "PatternType", .{ .integer = 1 });
        try d.put(a, "PaintType", .{ .integer = 1 });
        try d.put(a, "TilingType", .{ .integer = 1 });
        try d.put(a, "BBox", try Object.rect(a, .{ 0, 0, cell, cell }));
        try d.put(a, "XStep", Object.num(cell));
        try d.put(a, "YStep", Object.num(cell));
        try d.put(a, "Resources", .{ .dict = try Dict.create(a) });
        try P.patterns.append(P.a, try doc.addStream(d, aw.written()));
        return P.patterns.items.len - 1;
    }

    /// A border (or a rectangle draw) around `r0`: its fill, then its edges.
    fn border(P: *Painter, bd: lay.Border, r0: Rect) Error!void {
        const r = r0.inset(bd.inset);
        if (bd.fill) |f| {
            try P.op("q");
            try P.roundRectPath(r, bd.radius);
            try P.op("W n");
            try P.paintFill(f, r);
            try P.op("Q");
        }
        const e0 = bd.edges[0];
        var uniform = e0.stroke != .lowered and e0.stroke != .raised;
        for (bd.edges[1..]) |e| {
            if (e.visible != e0.visible or e.thickness != e0.thickness or e.stroke != e0.stroke or !std.meta.eql(e.color, e0.color)) uniform = false;
        }
        if (uniform or bd.radius > 0) {
            if (!e0.visible or e0.thickness <= 0) return;
            const off = handOffset(bd.hand, e0.thickness);
            const s: Rect = .{ .x = r.x + off, .y = r.y + off, .w = @max(0, r.w - 2 * off), .h = @max(0, r.h - 2 * off) };
            try P.op("q");
            try P.strokeColor(e0.color);
            try P.num(e0.thickness);
            try P.op("w");
            try P.dash(e0);
            try P.roundRectPath(s, @max(0, bd.radius - off));
            try P.op("S Q");
            return;
        }
        // Each edge on its own: top, right, bottom, left.
        for (bd.edges, 0..) |e, side| {
            if (!e.visible or e.thickness <= 0) continue;
            const off = handOffset(bd.hand, e.thickness);
            var x0: f64 = undefined;
            var y0: f64 = undefined;
            var x1: f64 = undefined;
            var y1: f64 = undefined;
            switch (side) {
                0 => {
                    x0 = r.x;
                    x1 = r.x + r.w;
                    y0 = r.y + off;
                    y1 = y0;
                },
                1 => {
                    x0 = r.x + r.w - off;
                    x1 = x0;
                    y0 = r.y;
                    y1 = r.y + r.h;
                },
                2 => {
                    x0 = r.x;
                    x1 = r.x + r.w;
                    y0 = r.y + r.h - off;
                    y1 = y0;
                },
                else => {
                    x0 = r.x + off;
                    x1 = x0;
                    y0 = r.y;
                    y1 = r.y + r.h;
                },
            }
            try P.op("q");
            try P.strokeColor(edgeColor(e, side));
            try P.num(e.thickness);
            try P.op("w 2 J");
            try P.dash(e);
            try P.nums(&.{ x0, P.py(y0) });
            try P.op("m");
            try P.nums(&.{ x1, P.py(y1) });
            try P.op("l S Q");
        }
    }

    fn handOffset(hand: lay.Hand, t: f64) f64 {
        return switch (hand) {
            .even => 0,
            .right => t / 2,
            .left => -t / 2,
        };
    }

    // Text

    /// Plain text in `r`, aligned by its paragraph; wrapped to its width
    /// unless `wrap` is false; clipped to `r` when `clip`.
    fn text(P: *Painter, font: lay.Font, para: lay.Para, s: []const u8, r: Rect, wrap: bool, clip: bool) Error!void {
        if (s.len == 0) return;
        const tb = try lay.layoutText(P.a, font, para, s, if (wrap) r.w else null);
        try P.block(tb, para.v_align, r, clip);
    }

    /// Laid out text in `r`: each line aligned by its paragraph, the
    /// block by `v_align`; clipped to `r` when `clip`.
    fn block(P: *Painter, b: lay.TextBlock, v_align: lay.VAlign, r: Rect, clip: bool) Error!void {
        if (b.lines.len == 0) return;
        const top = switch (v_align) {
            .top => r.y,
            .middle => r.y + (r.h - b.h) / 2,
            .bottom => r.y + r.h - b.h,
        };
        try P.op("q");
        if (clip) {
            try P.rectPath(r);
            try P.op("W n");
        }
        var decos: std.ArrayList(Deco) = .empty;
        var y = top;
        try P.beginText();
        for (b.lines, 0..) |*ln, li| {
            y += if (li < b.above.len) b.above[li] else 0;
            // A part of a split field or draw: only its own lines.
            if (P.shown) |band| if (y < band[0] - 0.01 or y + ln.h > band[1] + 0.01) {
                y += ln.h;
                continue;
            };
            const avail = r.w - ln.x - ln.right;
            const pl = xfatext.place(ln, avail);
            const xs = try xfatext.positions(P.a, ln, pl);
            const base = y + ln.h - ln.descent;
            const x0 = r.x + ln.x;
            try P.glyphs(ln.items, xs, x0, base);
            try decorations(P.a, &decos, ln.items, xs, x0, base);
            y += ln.h;
        }
        try P.op("ET");
        try P.strokeDecos(decos.items);
        try P.op("Q");
    }

    fn beginText(P: *Painter) Error!void {
        try P.op("BT");
        P.cur_target = null;
        P.cur_color = null;
    }

    /// Glyphs at `x0 + xs[i]` on the baseline `base` (XFA y), as runs of
    /// one font and style, inside BT ... ET.
    fn glyphs(P: *Painter, items: []const xfatext.Item, xs: []const f64, x0: f64, base: f64) Error!void {
        var i: usize = 0;
        while (i < items.len) {
            const it = items[i];
            if (it.kind == .tab) {
                i += 1;
                continue;
            }
            const f = it.font;
            const t0 = try P.target(it);
            // The run: glyphs of the same font (and style) and target.
            var codes: std.ArrayList(u32) = .empty;
            var run_xs: std.ArrayList(f64) = .empty;
            var advs: std.ArrayList(f64) = .empty;
            var j = i;
            while (j < items.len) : (j += 1) {
                const g = items[j];
                if (g.kind == .tab) break;
                if (g.font != f and !sameStyle(g.font, f)) break;
                const tj = if (j == i) t0 else try P.target(g);
                if (!sameTarget(tj.t, t0.t)) break;
                try codes.append(P.a, tj.code);
                try run_xs.append(P.a, x0 + xs[j]);
                try advs.append(P.a, g.g.adv);
            }
            try P.run(t0.t, f, codes.items, run_xs.items, advs.items, base);
            i = j;
        }
    }

    fn sameStyle(a: *const xfatext.Font, b: *const xfatext.Font) bool {
        return a.size == b.size and a.h_scale == b.h_scale and a.v_scale == b.v_scale and
            a.baseline_shift == b.baseline_shift and std.meta.eql(a.color, b.color);
    }

    fn sameTarget(a: Target, b: Target) bool {
        return switch (a) {
            .std => |i| b == .std and b.std == i,
            .out => |o| b == .out and b.out == o,
        };
    }

    const Coded = struct { t: Target, code: u32 };

    /// The font and code that draw an item's glyph.
    fn target(P: *Painter, it: xfatext.Item) Error!Coded {
        if (it.g.src == null) {
            const i = fontIndex(it.font.metrics);
            P.used_fonts[i] = true;
            return .{ .t = .{ .std = i }, .code = it.g.key & 0xFF };
        }
        const u = try P.res.emb.use(it.g, it.cp);
        for (P.used_outs.items) |o| {
            if (o == u.out) break;
        } else try P.used_outs.append(P.a, u.out);
        return .{ .t = .{ .out = u.out }, .code = u.cid };
    }

    /// One run of glyphs: Tm at its first glyph, TJ moving each glyph to
    /// its place (letter spacing, kerning, justification).
    fn run(P: *Painter, t: Target, f: *const xfatext.Font, codes: []const u32, xs: []const f64, advs: []const f64, base: f64) Error!void {
        if (codes.len == 0) return;
        const hs = f.size * f.h_scale;
        const vs = f.size * f.v_scale;
        if (hs <= 0 or vs <= 0) return;
        if (P.cur_target == null or !sameTarget(P.cur_target.?, t)) {
            switch (t) {
                .std => |i| try P.put("/F{d} 1 Tf\n", .{i}),
                .out => |o| try P.put("/X{d} 1 Tf\n", .{o.index}),
            }
            P.cur_target = t;
        }
        if (P.cur_color == null or !std.meta.eql(P.cur_color.?, f.color)) {
            try P.fillColor(f.color);
            P.cur_color = f.color;
        }
        try P.nums(&.{ hs, 0, 0, vs, xs[0], P.py(base - f.baseline_shift) });
        try P.op("Tm");
        const two = t == .out;
        try P.put("[", .{});
        var open = false;
        for (codes, 0..) |c, k| {
            if (k > 0) {
                // Where the glyph would go, against where it goes, in
                // thousandths of the text space unit.
                const natural = xs[k - 1] + advs[k - 1] * hs;
                const adj = (natural - xs[k]) / hs * 1000;
                if (@abs(adj) > 0.05) {
                    if (open) try P.put(">", .{});
                    open = false;
                    try P.put("{d:.2}", .{std.math.clamp(adj, -1e6, 1e6)});
                }
            }
            if (!open) try P.put("<", .{});
            open = true;
            if (two) try P.put("{X:0>4}", .{c & 0xFFFF}) else try P.put("{X:0>2}", .{c & 0xFF});
        }
        if (open) try P.put(">", .{});
        try P.op("] TJ");
    }

    fn strokeDecos(P: *Painter, ds: []const Deco) Error!void {
        for (ds) |d| {
            if (d.x1 <= d.x0) continue;
            try P.strokeColor(d.color);
            try P.num(d.thick);
            if (d.dots) {
                try P.put("w 1 J [0 {d:.3}] 0 d\n", .{d.thick * 3});
            } else try P.op("w 0 J [] 0 d");
            try P.nums(&.{ d.x0, P.py(d.y) });
            try P.op("m");
            try P.nums(&.{ d.x1, P.py(d.y) });
            try P.op("l S");
        }
    }

    // Boxes

    fn box(P: *Painter, b: *const lay.Box, ox: f64, oy: f64, depth: usize) Error!void {
        if (depth > 200) return;
        const n = b.node;
        if (n.presence != .visible) return;
        if (n.rotate == 0) return P.paint(b, .{ .x = ox + b.x, .y = oy + b.y, .w = b.w, .h = b.h }, depth);
        // Turned: drawn unturned from where its top left corner goes,
        // turned about that point.
        const o = lay.turnedOrigin(n.rotate, b.w, b.h);
        const x = ox + b.x + o[0];
        const y = P.py(oy + b.y + o[1]);
        const cs: [2]f64 = switch (n.rotate) {
            0 => .{ 1, 0 },
            1 => .{ 0, 1 },
            2 => .{ -1, 0 },
            3 => .{ 0, -1 },
        };
        try P.op("q");
        try P.nums(&.{ cs[0], cs[1], -cs[1], cs[0], x - (cs[0] * x - cs[1] * y), y - (cs[1] * x + cs[0] * y) });
        try P.op("cm");
        const us = b.size();
        try P.paint(b, .{ .x = x, .y = oy + b.y + o[1], .w = us[0], .h = us[1] }, depth);
        try P.op("Q");
    }

    fn paint(P: *Painter, b: *const lay.Box, r: Rect, depth: usize) Error!void {
        const n = b.node;
        const open = if (n.el.child("border")) |be| std.mem.eql(u8, be.attr("break") orelse "", "open") else false;
        if (b.clip) |cl| {
            // A part of a field or draw split over content areas: the
            // whole of it, shown from cl.offset down.
            try P.op("q");
            try P.rectPath(.{ .x = r.x - 10_000, .y = r.y, .w = r.w + 20_000, .h = r.h });
            try P.op("W n");
            const whole: Rect = .{ .x = r.x, .y = r.y - cl.offset, .w = r.w, .h = cl.full };
            P.shown = .{ r.y, r.y + r.h };
            defer P.shown = null;
            switch (n.kind) {
                .field => try P.field(n, whole),
                .draw => try P.draw(n, whole),
                else => {},
            }
            try P.op("Q");
            // A border closes around each part, unless it is open.
            if (!open) if (n.look) |look| if (look.border) |bd| try P.border(bd, r);
            return;
        }
        switch (n.kind) {
            .field => return P.field(n, r),
            .draw => return P.draw(n, r),
            else => {},
        }
        if (n.border) |bd| {
            var shown = bd.*;
            if (open) {
                if (b.above) shown.edges[0].visible = false;
                if (b.below) shown.edges[2].visible = false;
            }
            try P.border(shown, r);
        }
        for (b.children) |c| try P.box(c, r.x, r.y, depth + 1);
    }

    fn caption(P: *Painter, cap: *const lay.Caption, r: Rect, clip: bool) Error!void {
        const tb = try lay.captionText(P.a, cap, r.w);
        try P.block(tb, cap.para.v_align, r, clip);
    }

    fn field(P: *Painter, n: *const lay.Node, r: Rect) Error!void {
        const look = n.look orelse return;
        if (look.border) |bd| try P.border(bd, r);
        const regions = try lay.fieldRegions(P.a, n, r.inset(n.margin));
        const wr = regions.widget;
        if (look.ui != .button) if (regions.caption) |cr| {
            const cap = &look.caption.?;
            try P.caption(cap, cr.inset(cap.margin), false);
        };
        switch (look.ui) {
            .button => {
                if (look.ui_border) |ub| try P.border(ub, wr);
                if (regions.caption) |cr| {
                    const cap = &look.caption.?;
                    try P.caption(cap, cr.inset(cap.margin), true);
                }
            },
            .check, .radio => try P.checkButton(n, look, wr),
            .list => {
                if (look.ui_border) |ub| try P.border(ub, wr);
                try P.listBox(n, look, wr.inset(look.ui_margin));
            },
            .image => {
                if (look.ui_border) |ub| try P.border(ub, wr);
                const inner = wr.inset(look.ui_margin);
                // The data's image, else the template's.
                if (try lay.fieldImage(P.a, n)) |img| {
                    try P.picture(@intFromPtr(n.view.?.image_data.?), img, inner, look.para);
                } else if (look.content == .image) try P.picture(@intFromPtr(look), look.content.image, inner, look.para);
            },
            .signature => try P.signature(look, wr),
            .barcode => {
                if (look.ui_border) |ub| try P.border(ub, wr);
                if (look.barcode) |bc| {
                    try P.barcodeField(n, look, bc, wr.inset(look.ui_margin));
                } else try P.value(n, look, wr);
            },
            else => {
                if (look.ui_border) |ub| try P.border(ub, wr);
                try P.value(n, look, wr);
            },
        }
    }

    /// A field's value as text in its widget: comb cells, or lines.
    fn value(P: *Painter, n: *const lay.Node, look: *const lay.Look, wr: Rect) Error!void {
        var shown = n.text();
        if (look.ui == .password) {
            const stars = try P.a.alloc(u8, @min(std.unicode.utf8CountCodepoints(shown) catch shown.len, lay.max_text));
            @memset(stars, '*');
            shown = stars;
        }
        const inner = wr.inset(look.ui_margin);
        if (look.comb > 0 and !look.multi_line and n.rich == null) return P.comb(look, wr, inner, shown);
        if (n.rich) |rich| {
            const tb = try xfatext.layout(P.a, rich, if (look.multi_line) inner.w else null);
            return P.block(tb, look.para.v_align, inner, true);
        }
        try P.text(look.font, look.para, shown, inner, look.multi_line, true);
    }

    /// A comb field: the widget split in `look.comb` cells, a character
    /// centred in each (aligned by the paragraph), dividers between the
    /// cells drawn as the widget's (or the field's) border edge.
    fn comb(P: *Painter, look: *const lay.Look, wr: Rect, inner: Rect, shown: []const u8) Error!void {
        const cells = look.comb;
        if (cells == 0 or wr.w <= 0) return;
        const cw = wr.w / @as(f64, @floatFromInt(cells));
        if (combEdge(look)) |e| if (cells > 1) {
            try P.op("q");
            try P.strokeColor(e.color);
            try P.num(e.thickness);
            try P.op("w 0 J");
            try P.dash(e);
            for (1..cells) |i| {
                const x = wr.x + cw * @as(f64, @floatFromInt(i));
                try P.nums(&.{ x, P.py(wr.y) });
                try P.op("m");
                try P.nums(&.{ x, P.py(wr.y + wr.h) });
                try P.op("l");
            }
            try P.op("S Q");
        };
        const f = &look.font;
        const all = try xfatext.shape(P.a, f, shown);
        const items = all[0..@min(all.len, cells)];
        if (items.len == 0) return;
        const free = cells - items.len;
        const first: usize = switch (look.para.h_align) {
            .right, .radix => free,
            .center => free / 2,
            else => 0,
        };
        const lh = f.lineHeights()[0];
        const top = switch (look.para.v_align) {
            .top => inner.y,
            .middle => inner.y + (inner.h - lh) / 2,
            .bottom => inner.y + inner.h - lh,
        };
        const base = top + lh - f.descent();
        const xs = try P.a.alloc(f64, items.len);
        for (items, xs, 0..) |it, *x, k| x.* = cw * (@as(f64, @floatFromInt(first + k)) + 0.5) - it.adv / 2;
        try P.op("q");
        try P.rectPath(wr);
        try P.op("W n");
        try P.beginText();
        // One glyph at a time: each is placed in its cell.
        for (items, 0..) |_, k| try P.glyphs(items[k .. k + 1], xs[k .. k + 1], wr.x, base);
        try P.op("ET Q");
    }

    fn combEdge(look: *const lay.Look) ?lay.Edge {
        for ([_]?lay.Border{ look.ui_border, look.border }) |b| if (b) |bd| {
            for ([_]usize{ 3, 0, 1, 2 }) |side| {
                const e = bd.edges[side];
                if (e.visible and e.thickness > 0) return e;
            }
        };
        return null;
    }

    /// An unsigned signature field: its widget's border, and the tag
    /// viewers show at its top left corner until it is signed.
    fn signature(P: *Painter, look: *const lay.Look, wr: Rect) Error!void {
        if (look.ui_border) |ub| try P.border(ub, wr);
        const h = @min(14, wr.h * 0.8, wr.w / 2.5);
        if (h < 4) return;
        const w = h * 1.8;
        const x = wr.x + @min(2, wr.w / 20);
        const y = wr.y + @min(2, wr.h / 20);
        try P.op("q");
        // A red tag with a point on the right.
        try P.fillColor(.{ 0.85, 0.11, 0.11 });
        try P.nums(&.{ x, P.py(y) });
        try P.op("m");
        try P.nums(&.{ x + w - h / 2, P.py(y) });
        try P.op("l");
        try P.nums(&.{ x + w, P.py(y + h / 2) });
        try P.op("l");
        try P.nums(&.{ x + w - h / 2, P.py(y + h) });
        try P.op("l");
        try P.nums(&.{ x, P.py(y + h) });
        try P.op("l h f");
        // A white pen nib on it.
        try P.fillColor(.{ 1, 1, 1 });
        const cx = x + w * 0.38;
        const cy = y + h / 2;
        const s = h * 0.32;
        try P.nums(&.{ cx - s, P.py(cy + s) });
        try P.op("m");
        try P.nums(&.{ cx - s * 0.4, P.py(cy - s * 0.2) });
        try P.op("l");
        try P.nums(&.{ cx + s * 0.9, P.py(cy - s * 1.1) });
        try P.op("l");
        try P.nums(&.{ cx + s * 1.3, P.py(cy - s * 0.7) });
        try P.op("l");
        try P.nums(&.{ cx + s * 0.4, P.py(cy + s * 0.6) });
        try P.op("l h f Q");
    }

    /// A list box: its items, one a line, the chosen ones highlighted.
    fn listBox(P: *Painter, n: *const lay.Node, look: *const lay.Look, r: Rect) Error!void {
        const items = n.items();
        if (items.len == 0) return P.text(look.font, look.para, n.text(), r, true, true);
        const row_h = look.font.size * 1.2;
        var para = look.para;
        para.v_align = .middle;
        para.space_above = 0;
        para.space_below = 0;
        var y = r.y;
        for (items) |item| {
            if (y + row_h > r.y + r.h + 0.5) break;
            const row: Rect = .{ .x = r.x, .y = y, .w = r.w, .h = row_h };
            if (chosen(n, item)) {
                try P.op("q");
                try P.fillColor(.{ 0.6, 0.75, 1 });
                try P.rectPath(row);
                try P.op("f Q");
            }
            try P.text(look.font, para, item, row, false, true);
            y += row_h;
        }
    }

    fn chosen(n: *const lay.Node, item: []const u8) bool {
        const v = n.view orelse return false;
        for ([_][]const u8{ v.display, v.value }) |s| {
            var it = std.mem.splitScalar(u8, s, '\n');
            while (it.next()) |ln| if (ln.len > 0 and std.mem.eql(u8, ln, item)) return true;
        }
        return false;
    }

    fn alignX(h: lay.HAlign, r: Rect, w: f64) f64 {
        return switch (h) {
            .center => r.x + (r.w - w) / 2,
            .right, .radix => r.x + r.w - w,
            else => r.x,
        };
    }

    fn alignY(v: lay.VAlign, r: Rect, h: f64) f64 {
        return switch (v) {
            .top => r.y,
            .middle => r.y + (r.h - h) / 2,
            .bottom => r.y + r.h - h,
        };
    }

    fn checkButton(P: *Painter, n: *const lay.Node, look: *const lay.Look, wr: Rect) Error!void {
        const s = @min(look.check.size, @min(wr.w, wr.h));
        if (s <= 0) return;
        const x = alignX(look.para.h_align, wr, s);
        const y = alignY(look.para.v_align, wr, s);
        const sq: Rect = .{ .x = x, .y = y, .w = s, .h = s };
        const round = look.check.round;
        var frame = look.ui_border orelse lay.Border{};
        if (round) frame.radius = s / 2;
        // A check box draws its frame around the box, not the widget.
        frame.inset = .{};
        try P.border(frame, sq);
        if (!n.isOn()) return;
        const mark_size = s * 0.8;
        const ch: u8 = switch (look.check.mark) {
            .check => '4',
            .circle => 'l',
            .cross => '8',
            .diamond => 'u',
            .square => 'n',
            .star => 'H',
        };
        if (look.check.mark == .circle) {
            // A dot in the middle.
            try P.op("q");
            try P.fillColor(look.font.color);
            try P.ellipse(x + s / 2, y + s / 2, s / 4, s / 4);
            try P.op("f Q");
            return;
        }
        const zapf = fontIndex(&std14.zapfdingbats);
        P.used_fonts[zapf] = true;
        const cw = @as(f64, @floatFromInt(std14.zapfdingbats.widths[ch])) * mark_size / 1000;
        try P.op("q BT");
        try P.put("/F{d} ", .{zapf});
        try P.num(mark_size);
        try P.op("Tf");
        try P.fillColor(look.font.color);
        try P.nums(&.{ 1, 0, 0, 1, x + (s - cw) / 2, P.py(y + s / 2 + mark_size * 0.35) });
        try P.op("Tm");
        try P.put("({c}) Tj\nET Q\n", .{ch});
    }

    /// An ellipse path around (cx, cy) (XFA coordinates).
    fn ellipse(P: *Painter, cx: f64, cy: f64, rx: f64, ry: f64) Error!void {
        try P.arcPath(cx, cy, rx, ry, 0, 360, true);
        try P.op("h");
    }

    /// An elliptic arc from `start` degrees through `sweep` degrees
    /// (counterclockwise from 3 o'clock), as Bezier curves.
    fn arcPath(P: *Painter, cx: f64, cy0: f64, rx: f64, ry: f64, start: f64, sweep: f64, move: bool) Error!void {
        const cy = P.py(cy0);
        const total = std.math.clamp(sweep, -360, 360);
        const steps: usize = @intFromFloat(@max(1, @ceil(@abs(total) / 90)));
        const step = std.math.degreesToRadians(total) / @as(f64, @floatFromInt(steps));
        var t0 = std.math.degreesToRadians(@mod(start, 360));
        if (move) {
            try P.nums(&.{ cx + rx * @cos(t0), cy + ry * @sin(t0) });
            try P.op("m");
        }
        for (0..steps) |_| {
            const t1 = t0 + step;
            const k = 4.0 / 3.0 * @tan(step / 4);
            try P.nums(&.{
                cx + rx * (@cos(t0) - k * @sin(t0)), cy + ry * (@sin(t0) + k * @cos(t0)),
                cx + rx * (@cos(t1) + k * @sin(t1)), cy + ry * (@sin(t1) - k * @cos(t1)),
                cx + rx * @cos(t1),                  cy + ry * @sin(t1),
            });
            try P.op("c");
            t0 = t1;
        }
    }

    fn draw(P: *Painter, n: *const lay.Node, r: Rect) Error!void {
        const look = n.look orelse return;
        if (look.border) |bd| try P.border(bd, r);
        const c = r.inset(n.margin);
        switch (look.content) {
            .none => {},
            .text => |t| {
                if (n.rich) |rich| {
                    const tb = try xfatext.layout(P.a, rich, c.w);
                    try P.block(tb, look.para.v_align, c, false);
                } else try P.text(look.font, look.para, t, c, true, false);
            },
            .rect => |rc| try P.border(rc, c),
            .line => |lv| try P.line(lv, c),
            .arc => |ac| try P.arc(ac, c),
            .image => |img| try P.picture(@intFromPtr(look), img, c, look.para),
        }
    }

    fn line(P: *Painter, ln: lay.Line, c: Rect) Error!void {
        const e = ln.edge;
        if (!e.visible or e.thickness <= 0) return;
        var x0 = c.x;
        var y0 = c.y;
        var x1 = c.x + c.w;
        var y1 = c.y + c.h;
        if (c.w <= e.thickness) {
            // Vertical, down the middle.
            x0 = c.x + c.w / 2;
            x1 = x0;
        } else if (c.h <= e.thickness) {
            y0 = c.y + c.h / 2;
            y1 = y0;
        } else if (ln.rising) {
            std.mem.swap(f64, &y0, &y1);
        }
        try P.op("q");
        try P.strokeColor(e.color);
        try P.num(e.thickness);
        try P.op("w");
        try P.dash(e);
        try P.nums(&.{ x0, P.py(y0) });
        try P.op("m");
        try P.nums(&.{ x1, P.py(y1) });
        try P.op("l S Q");
    }

    fn arc(P: *Painter, a: lay.Arc, c: Rect) Error!void {
        var rx = c.w / 2;
        var ry = c.h / 2;
        if (a.circular) {
            rx = @min(rx, ry);
            ry = rx;
        }
        const cx = c.x + c.w / 2;
        const cy = c.y + c.h / 2;
        const full = @abs(a.sweep) >= 360;
        if (a.fill) |f| {
            try P.op("q");
            try P.arcPath(cx, cy, rx, ry, a.start, a.sweep, true);
            try P.op("h W n");
            try P.paintFill(f, .{ .x = cx - rx, .y = cy - ry, .w = 2 * rx, .h = 2 * ry });
            try P.op("Q");
        }
        if (!a.edge.visible or a.edge.thickness <= 0) return;
        try P.op("q");
        try P.strokeColor(a.edge.color);
        try P.num(a.edge.thickness);
        try P.op("w");
        try P.dash(a.edge);
        try P.arcPath(cx, cy, rx, ry, a.start, a.sweep, true);
        try P.op(if (full) "h S Q" else "S Q");
    }

    // Images

    /// An embedded image in `c`, sized by its aspect.
    /// An image in `c`; `key` is what holds it (for the image cache).
    fn picture(P: *Painter, key: usize, img: lay.Image, c: Rect, para: lay.Para) Error!void {
        const emb = (try P.embed(key, img)) orelse return;
        const iw = @as(f64, @floatFromInt(emb.width)) * 72 / @max(1, emb.dpi_x);
        const ih = @as(f64, @floatFromInt(emb.height)) * 72 / @max(1, emb.dpi_y);
        if (iw <= 0 or ih <= 0 or c.w <= 0 or c.h <= 0) return;
        var w = iw;
        var h = ih;
        switch (img.aspect) {
            .fit => {
                const s = @min(c.w / iw, c.h / ih);
                w = iw * s;
                h = ih * s;
            },
            .width => {
                w = c.w;
                h = ih * c.w / iw;
            },
            .height => {
                h = c.h;
                w = iw * c.h / ih;
            },
            .none => {
                w = c.w;
                h = c.h;
            },
            .actual => {},
        }
        const x = alignX(para.h_align, c, w);
        const y = alignY(para.v_align, c, h);
        const name = P.used_images.items.len;
        try P.used_images.append(P.a, emb.ref);
        try P.op("q");
        try P.rectPath(c);
        try P.op("W n");
        try P.nums(&.{ w, 0, 0, h, x, P.py(y + h) });
        try P.put("cm /Im{d} Do Q\n", .{name});
    }

    /// The image of a look, embedded once; null when it cannot be read.
    fn embed(P: *Painter, key: usize, img: lay.Image) Error!?image.EmbeddedImage {
        if (img.href) |href| {
            const emb = P.res.named.get(href) orelse blk: {
                const e = try P.embedBytes(try P.hrefBytes(href));
                try P.res.named.put(P.a, href, e);
                break :blk e;
            };
            // An href that names nothing readable falls back to the data.
            if (emb != null) return emb;
        }
        if (P.res.images.get(key)) |e| return e;
        const emb = try P.embedBytes(try P.inlineBytes(img));
        try P.res.images.put(P.a, key, emb);
        return emb;
    }

    fn embedBytes(P: *Painter, bytes: ?[]const u8) Error!?image.EmbeddedImage {
        const b = bytes orelse return null;
        return image.embedImage(P.res.doc, b, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }

    /// The image the element holds: base64, or its bytes as they are.
    fn inlineBytes(P: *Painter, img: lay.Image) Error!?[]const u8 {
        if (img.data.len == 0 or img.data.len > max_image_text) return null;
        if (!img.base64) return img.data;
        return decodeBase64(P.a, img.data);
    }

    /// The image an href names: one the PDF holds by that name, a data:
    /// URI, or a file next to the PDF. Nothing from the network.
    fn hrefBytes(P: *Painter, href0: []const u8) Error!?[]const u8 {
        const href = std.mem.trim(u8, href0, " \t\r\n");
        if (href.len == 0 or href.len > max_image_text) return null;
        if (try P.pdfImage(href)) |b| return b;
        if (std.ascii.startsWithIgnoreCase(href, "data:")) return dataUri(P.a, href[5..]);
        return P.fileImage(href);
    }

    /// An image of the /XFAImages name tree (streams of image files).
    fn pdfImage(P: *Painter, href: []const u8) Error!?[]const u8 {
        const doc = P.res.doc;
        const st = (try namedImage(doc, href)) orelse return null;
        return doc.decodeStream(st) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }

    /// A file named by a relative path (no absolute paths, no "..", no
    /// URL schemes): one given for the form, else under the PDF's
    /// directory by its real path.
    fn fileImage(P: *Painter, href: []const u8) Error!?[]const u8 {
        const path = (try localImagePath(P.a, href)) orelse return null;
        if (P.res.opts.images) |im| if (try im.readFn(im.ctx, P.a, path)) |b| return b;
        const dir = P.res.opts.base_dir orelse return null;
        const io = P.res.opts.io orelse return null;
        return readContained(io, dir, path, P.a, max_image_text) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }

    // Barcodes

    /// A barcode field: its value as bars (or modules), and the text the
    /// symbology prints with them.
    fn barcodeField(P: *Painter, n: *const lay.Node, look: *const lay.Look, bc: lay.Barcode, r: Rect) Error!void {
        const v = n.view orelse return;
        var data: []const u8 = v.value;
        if (data.len == 0 or r.w <= 0 or r.h <= 0) return;
        if (bc.compress) data = try filters.flateEncode(P.a, data, .default);
        const sym = barcode.encode(P.a, bc.kind, data, bc.opts) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        try P.op("q");
        try P.rectPath(r);
        try P.op("W n");
        try P.fillColor(look.font.color);
        switch (sym) {
            .linear => |lin| try P.linearBarcode(look, bc, lin, r),
            .matrix => |m| try P.matrixBarcode(look, bc, m, r),
            .stacked => |st| try P.stackedBarcode(look, bc, st, r),
            .postal => |p| try P.postalBarcode(look, bc, p, r),
            .maxicode => |m| try P.maxiCode(look, m, r),
        }
        try P.op("Q");
    }

    fn linearBarcode(P: *Painter, look: *const lay.Look, bc: lay.Barcode, lin: barcode.Linear, whole: Rect) Error!void {
        const modules = lin.modules();
        if (modules <= 0) return;
        const f = &look.font;
        var r = whole;
        var lo: f64 = 0;
        var hi: f64 = modules;
        for (lin.text) |seg| {
            lo = @min(lo, seg.start);
            hi = @max(hi, seg.end);
        }
        var mw = bc.module_width orelse 0.25 * mm;
        if ((hi - lo) * mw > r.w) mw = r.w / (hi - lo);
        const show_text = bc.text_location != .none and lin.text.len > 0;
        // Aligned with its text, which may be wider than the bars (GS1
        // element strings), as far as the field allows.
        var left = lo * mw;
        var right = hi * mw;
        if (show_text) for (lin.text) |seg| {
            const c = (seg.start + seg.end) / 2 * mw;
            const half = f.width(seg.text) / 2;
            left = @min(left, c - half);
            right = @max(right, c + half);
        };
        // The bars stay inside the field.
        const x0 = std.math.clamp(alignX(look.para.h_align, r, right - left) - left, r.x - lo * mw, @max(r.x - lo * mw, r.x + r.w - hi * mw));
        const th = if (show_text) f.ascent() + f.descent() else 0;
        const above = bc.text_location == .above or bc.text_location == .above_embedded;
        const embedded = bc.text_location == .below_embedded or bc.text_location == .above_embedded;
        // Bars: the whole height, less the text's and a gap of a fifth of
        // its size (unless the text is embedded in them). With a
        // moduleHeight the bars are that high and, with their text, take
        // the part of the field vAlign says (XFA 3.3 example 12.21); the
        // Facing Identification Marks have a fixed height.
        const gap = if (show_text and !embedded) f.size / 5 else 0;
        if (bc.module_height) |mh| if (bc.kind != .fim) {
            const h = @min(r.h, mh + if (show_text and !embedded) th + gap else 0);
            r = .{ .x = r.x, .y = alignY(look.para.v_align, r, h), .w = r.w, .h = h };
        };
        var bar_top = r.y;
        var bar_bottom = r.y + r.h;
        if (show_text and !embedded) {
            if (above) bar_top += th + gap else bar_bottom -= th + gap;
        }
        const guard_bottom = if (show_text and !embedded and !above) @min(r.y + r.h, bar_bottom + gap + th / 2) else bar_bottom;
        var x = x0;
        var bar: usize = 0;
        for (lin.widths, 0..) |wd, i| {
            const w = wd * mw;
            if (i % 2 == 0) {
                const guard = bar < lin.guard.len and lin.guard[bar];
                var top = bar_top;
                if (lin.addon) |first| if (bar >= first) {
                    top = @max(top, r.y + th + gap);
                };
                const bottom = if (guard) guard_bottom else bar_bottom;
                if (bottom > top) try P.rectPath(.{ .x = x, .y = top, .w = w, .h = bottom - top });
                bar += 1;
            }
            x += w;
        }
        try P.op("f");
        if (!show_text) return;
        for (lin.text) |seg| {
            const tw = f.width(seg.text);
            const cx = x0 + (seg.start + seg.end) / 2 * mw;
            const base = if (seg.above or above) r.y + f.ascent() else r.y + r.h - f.descent();
            if (embedded) {
                // The text knocks the bars out behind it.
                try P.op("q 1 1 1 rg");
                try P.rectPath(.{ .x = cx - tw / 2 - mw, .y = base - f.ascent(), .w = tw + 2 * mw, .h = th });
                try P.op("f Q");
            }
            try P.text(f.*, .{}, seg.text, .{ .x = cx - tw / 2, .y = base - f.ascent() - (f.lineHeights()[0] - th), .w = tw + 1, .h = f.lineHeights()[0] }, false, false);
            try P.fillColor(f.color);
        }
    }

    fn matrixBarcode(P: *Painter, look: *const lay.Look, bc: lay.Barcode, m: barcode.Matrix, r: Rect) Error!void {
        if (m.width == 0 or m.height == 0) return;
        const cols: f64 = @floatFromInt(m.width);
        const rows: f64 = @floatFromInt(m.height * @max(1, m.row_height));
        // The symbol fills the widget (its modules square, or PDF417's
        // rows moduleHeight high), never larger than moduleWidth says.
        var mod = @min(r.w / cols, r.h / rows);
        if (bc.module_width) |mw| if (mw < mod) {
            mod = mw;
        };
        var row_h = mod * @as(f64, @floatFromInt(@max(1, m.row_height)));
        if (bc.module_height) |mh| if (m.row_height > 1) {
            row_h = @min(mh, r.h / @as(f64, @floatFromInt(m.height)));
        };
        const w = cols * mod;
        const h = row_h * @as(f64, @floatFromInt(m.height));
        const x0 = alignX(look.para.h_align, r, w);
        const y0 = alignY(look.para.v_align, r, h);
        for (0..m.height) |yi| {
            var xi: usize = 0;
            while (xi < m.width) {
                if (!m.at(xi, yi)) {
                    xi += 1;
                    continue;
                }
                var end = xi;
                while (end < m.width and m.at(end, yi)) end += 1;
                try P.rectPath(.{ .x = x0 + @as(f64, @floatFromInt(xi)) * mod, .y = y0 + @as(f64, @floatFromInt(yi)) * row_h, .w = @as(f64, @floatFromInt(end - xi)) * mod, .h = row_h });
                xi = end;
            }
        }
        try P.op("f");
    }

    /// Rows of bars and separators: modules moduleWidth wide (0.25 mm by
    /// default, narrower to fit), separators a module high, and rows of
    /// bars sharing the rest of the field's height (as linear symbols'
    /// bars do) or moduleHeight high.
    fn stackedBarcode(P: *Painter, look: *const lay.Look, bc: lay.Barcode, st: barcode.Stacked, r: Rect) Error!void {
        if (st.width == 0 or st.rows.len == 0) return;
        const cols: f64 = @floatFromInt(st.width);
        var seps: f64 = 0;
        var bars: f64 = 0;
        var tallest: f64 = 0;
        for (st.rows) |row| {
            if (row.bars) {
                bars += row.height;
                tallest = @max(tallest, row.height);
            } else seps += row.height;
        }
        if (bars <= 0) return;
        const mw = @min(bc.module_width orelse 0.25 * mm, r.w / cols, r.h / (seps + bars));
        // Points per module of a bar row's height.
        const room = (r.h - seps * mw) / bars;
        const k = if (bc.module_height) |mh| @min(mh / tallest, room) else room;
        const x0 = alignX(look.para.h_align, r, cols * mw);
        var y = alignY(look.para.v_align, r, seps * mw + bars * k);
        for (st.rows) |row| {
            const h = @as(f64, row.height) * (if (row.bars) k else mw);
            var xi: usize = 0;
            while (xi < row.dark.len) {
                if (!row.dark[xi]) {
                    xi += 1;
                    continue;
                }
                var end = xi;
                while (end < row.dark.len and row.dark[end]) end += 1;
                try P.rectPath(.{ .x = x0 + @as(f64, @floatFromInt(xi)) * mw, .y = y, .w = @as(f64, @floatFromInt(end - xi)) * mw, .h = h });
                xi = end;
            }
            y += h;
        }
        try P.op("f");
    }

    /// MaxiCode: hexagons 0.88 mm across their flats (ISO/IEC 16023's
    /// nominal size, which XFA fixes; smaller only to fit the field), odd
    /// rows offset half a module, and the bullseye of three dark rings.
    fn maxiCode(P: *Painter, look: *const lay.Look, m: *const barcode.maxicode.Modules, r: Rect) Error!void {
        const s3: f64 = @sqrt(3.0);
        const cols: f64 = barcode.maxicode.columns;
        // Rows are s3 / 2 modules apart; a hexagon is 2 / s3 high.
        const rows_h: f64 = (barcode.maxicode.rows - 1) * s3 / 2 + 2 / s3;
        const x = @min(0.88 * mm, r.w / cols, r.h / rows_h);
        const x0 = alignX(look.para.h_align, r, cols * x);
        const y0 = alignY(look.para.v_align, r, rows_h * x);
        const v = 2 / s3 * x;
        for (0..barcode.maxicode.rows) |row| {
            const odd = row % 2 == 1;
            const cy = y0 + (@as(f64, @floatFromInt(row)) * s3 / 2 + 1 / s3) * x;
            for (0..@as(usize, if (odd) barcode.maxicode.columns - 1 else barcode.maxicode.columns)) |col| {
                if (!m[row * barcode.maxicode.columns + col]) continue;
                const cx = x0 + (@as(f64, @floatFromInt(col)) + @as(f64, if (odd) 1 else 0.5)) * x;
                try P.nums(&.{ cx, P.py(cy - v / 2) });
                try P.op("m");
                for ([_][2]f64{ .{ 0.5, -0.25 }, .{ 0.5, 0.25 }, .{ 0, 0.5 }, .{ -0.5, 0.25 }, .{ -0.5, -0.25 } }) |d| {
                    try P.nums(&.{ cx + d[0] * x, P.py(cy + d[1] * v) });
                    try P.op("l");
                }
                try P.op("h");
            }
        }
        try P.op("f");
        // The bullseye, 9 modules across, centred 14.5 modules from the
        // left: three dark rings round a light centre a hexagon high, the
        // rings and gaps between equally wide.
        const cx = x0 + 14.5 * x;
        const cy = y0 + rows_h * x / 2;
        const step = (9 - 2 / s3) / 10 * x;
        for (0..6) |i| {
            const rad = 4.5 * x - @as(f64, @floatFromInt(i)) * step;
            try P.ellipse(cx, cy, rad, rad);
        }
        try P.op("f*");
    }

    fn postalBarcode(P: *Painter, look: *const lay.Look, bc: lay.Barcode, p: barcode.Postal, r: Rect) Error!void {
        if (p.bars.len == 0) return;
        const f = &look.font;
        const show_text = bc.text_location != .none and p.text.len > 0;
        const th = if (show_text) f.ascent() + f.descent() else 0;
        const modules: f64 = @floatFromInt(p.bars.len * 2 - 1);
        var mw = bc.module_width orelse 0.5 * mm;
        if (modules * mw > r.w) mw = r.w / modules;
        const x0 = alignX(look.para.h_align, r, modules * mw);
        const above = bc.text_location == .above or bc.text_location == .above_embedded;
        const top = if (above) r.y + th else r.y;
        const hgt = @max(0, r.h - th);
        for (p.bars, 0..) |b, i| {
            const x = x0 + @as(f64, @floatFromInt(i * 2)) * mw;
            const y0 = top + @as(f64, b.top) * hgt;
            const y1 = top + @as(f64, b.bottom) * hgt;
            if (y1 > y0) try P.rectPath(.{ .x = x, .y = y0, .w = mw, .h = y1 - y0 });
        }
        try P.op("f");
        if (show_text) {
            const tr: Rect = .{ .x = x0, .y = if (above) r.y else r.y + r.h - th, .w = modules * mw, .h = th };
            try P.text(f.*, .{ .h_align = .center }, p.text, tr, false, false);
        }
    }
};

/// Underlines, line-throughs, overlines and tab leaders of a line of
/// glyphs placed at `x0 + xs[i]`.
fn decorations(a: Allocator, out: *std.ArrayList(Deco), items: []const xfatext.Item, xs: []const f64, x0: f64, base: f64) Error!void {
    const Kind = enum { under, strike, over };
    for ([_]Kind{ .under, .strike, .over }) |kind| {
        var i: usize = 0;
        while (i < items.len) {
            const f = items[i].font;
            const level: u2, const word: bool = switch (kind) {
                .under => .{ f.underline, f.underline_word },
                .strike => .{ f.line_through, f.line_through_word },
                .over => .{ f.overline, f.overline_word },
            };
            if (level == 0 or items[i].kind == .tab or (word and items[i].kind == .space)) {
                i += 1;
                continue;
            }
            var j = i;
            var last = i;
            while (j < items.len and items[j].font == f and items[j].kind != .tab and !(word and items[j].kind == .space)) : (j += 1) {
                if (items[j].kind == .glyph) last = j;
            }
            const d = f.decorations();
            const shift = f.baseline_shift;
            const xa = x0 + xs[i];
            const xb = x0 + xs[last] + items[last].adv - f.letter_spacing;
            const pos, const thick = switch (kind) {
                .under => .{ d.under, d.thick },
                .strike => .{ d.strike, d.strike_thick },
                .over => .{ d.over, d.thick },
            };
            const y = base - shift - pos;
            try out.append(a, .{ .x0 = xa, .x1 = xb, .y = y, .thick = thick, .color = f.color });
            if (level > 1) {
                const gap = 2 * thick;
                const y2 = switch (kind) {
                    .under => y + gap,
                    .strike => y - gap,
                    .over => y - gap,
                };
                try out.append(a, .{ .x0 = xa, .x1 = xb, .y = y2, .thick = thick, .color = f.color });
            }
            i = j;
        }
    }
    for (items, xs) |it, x| {
        if (it.kind != .tab or it.leader == .none or it.adv <= 0) continue;
        const f = it.font;
        const d = f.decorations();
        if (it.leader == .dot) {
            try out.append(a, .{ .x0 = x0 + x + f.size * 0.2, .x1 = x0 + x + it.adv - f.size * 0.2, .y = base - f.size * 0.05, .thick = @max(0.5, f.size * 0.1), .color = f.color, .dots = true });
        } else {
            try out.append(a, .{ .x0 = x0 + x, .x1 = x0 + x + it.adv, .y = base - d.under, .thick = d.thick, .color = f.color });
        }
    }
}

fn numArray(a: Allocator, vs: []const f64) Error!Object {
    const arr = try a.create(object.Array);
    arr.* = .empty;
    for (vs) |v| try arr.append(a, Object.num(@round(v * 10000) / 10000));
    return .{ .array = arr };
}

fn decodeBase64(a: Allocator, text: []const u8) Error!?[]const u8 {
    const dec = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const buf = try a.alloc(u8, text.len);
    const len = dec.decode(buf, text) catch return null;
    return buf[0..len];
}

/// The bytes of a data: URI (after "data:"): base64 or percent-encoded.
fn dataUri(a: Allocator, rest: []const u8) Error!?[]const u8 {
    const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return null;
    const meta = rest[0..comma];
    const body = rest[comma + 1 ..];
    if (std.ascii.endsWithIgnoreCase(meta, ";base64")) return decodeBase64(a, body);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] == '%' and i + 2 < body.len) {
            if (std.fmt.parseInt(u8, body[i + 1 .. i + 3], 16)) |b| {
                try out.append(a, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(a, body[i]);
    }
    return out.items;
}

/// The stream of the /XFAImages name tree that `href` names.
fn namedImage(doc: *Document, href: []const u8) Error!?*object.Stream {
    const cat = try doc.catalog();
    const names = (try doc.getDict(cat, "Names")) orelse return null;
    const tree = (try doc.getDict(names, "XFAImages")) orelse return null;
    const v = (try nametree.lookupName(doc, tree, href)) orelse return null;
    return switch (try doc.resolve(v)) {
        .stream => |st| st,
        else => null,
    };
}

/// The relative path an image href names a local file by: without
/// "file:", backslashes as "/". Null for URLs, absolute paths, paths
/// with "..", and empty ones.
pub fn localImagePath(a: Allocator, href0: []const u8) Allocator.Error!?[]const u8 {
    var href = std.mem.trim(u8, href0, " \t\r\n");
    if (std.ascii.startsWithIgnoreCase(href, "file:")) href = href[5..];
    if (!safeRelative(href)) return null;
    const path = try a.dupe(u8, href);
    for (path) |*ch| if (ch.* == '\\') {
        ch.* = '/';
    };
    return path;
}

pub const ReadError = error{ NotFound, TooLarge, Outside } || Allocator.Error;

/// Read file `sub_path` under `dir`, at most `limit` bytes. Only regular
/// files are read, and only when their real path (links followed, as the
/// opened file has it) is under the directory's real path: a link that
/// leads out of the directory gives error.Outside, as does a system that
/// cannot tell the real path.
pub fn readContained(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, a: Allocator, limit: usize) ReadError![]u8 {
    var file = try openContained(io, dir, sub_path, a, limit);
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var r = file.reader(io, &buf);
    return r.interface.allocRemaining(a, .limited(limit + 1)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => error.NotFound,
    };
}

fn openContained(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, a: Allocator, limit: usize) ReadError!std.Io.File {
    // Checked before opening: opening a FIFO could wait for a writer.
    const st = dir.statFile(io, sub_path, .{}) catch return error.NotFound;
    if (st.kind != .file) return error.NotFound;
    if (st.size > limit) return error.TooLarge;
    var file = dir.openFile(io, sub_path, .{}) catch return error.NotFound;
    errdefer file.close(io);
    const fst = file.stat(io) catch return error.NotFound;
    if (fst.kind != .file) return error.NotFound;
    if (fst.size > limit) return error.TooLarge;
    // On the real path of the file opened: no race with a link changed
    // in between.
    const max = std.Io.Dir.max_path_bytes;
    const buf = try a.alloc(u8, 2 * max);
    defer a.free(buf);
    const dir_real = buf[0 .. dir.realPath(io, buf[0..max]) catch return error.Outside];
    const file_real = buf[max..][0 .. file.realPath(io, buf[max..]) catch return error.Outside];
    if (!within(dir_real, file_real)) return error.Outside;
    return file;
}

/// Is real path `p` under directory `dir` (both absolute, as the system
/// gives them; case-insensitive on Windows)?
fn within(dir: []const u8, p: []const u8) bool {
    const windows = @import("builtin").os.tag == .windows;
    if (p.len <= dir.len) return false;
    const head = p[0..dir.len];
    if (!(if (windows) std.ascii.eqlIgnoreCase(head, dir) else std.mem.eql(u8, head, dir))) return false;
    const sep = struct {
        fn is(c: u8) bool {
            return c == '/' or (windows and c == '\\');
        }
    }.is;
    // "/r" holds "/r/x" but not "/rx"; a root of "/" holds everything.
    return (dir.len > 0 and sep(dir[dir.len - 1])) or sep(p[dir.len]);
}

/// Most hrefs missingImages lists.
pub const max_missing_images = 64;

/// The images the form names by href that cannot be drawn because
/// nothing can be read for them: in its template (draws, fields' default
/// values), then those of image fields bound to data (the data element's
/// href, or content that names a file), in document order. Listed are
/// relative paths (as localImagePath gives them) that the PDF does not
/// hold and that are neither given (opts.images) nor under opts.base_dir,
/// and hrefs that are not local files (URLs, absolute paths), as written.
/// Memory belongs to `a` (an arena).
pub fn missingImages(doc: *Document, a: Allocator, opts: Options) Error![]const []const u8 {
    const view = (try xfa.formView(doc, a, .{ .scripts = false, .now = opts.now })) orelse return &.{};
    var m: Missing = .{ .doc = doc, .a = a, .opts = opts };
    // The template's image elements.
    var stack: std.ArrayList(*const xml.Node) = .empty;
    try stack.append(a, view.template);
    while (stack.pop()) |n| {
        m.visited += 1;
        if (m.visited > 1_000_000 or m.out.items.len >= max_missing_images) break;
        var i = n.children.items.len;
        while (i > 0) {
            i -= 1;
            const c = n.children.items[i];
            if (c.isElement()) try stack.append(a, c);
        }
        if (std.mem.eql(u8, n.localName(), "image")) if (n.attr("href")) |href| try m.check(href);
    }
    // Image fields' data.
    try m.data(view.root, 0);
    return m.out.items;
}

const Missing = struct {
    doc: *Document,
    a: Allocator,
    opts: Options,
    out: std.ArrayList([]const u8) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    visited: usize = 0,

    fn data(m: *Missing, v: *const xfa.ViewNode, depth: usize) Error!void {
        m.visited += 1;
        if (depth > 256 or m.visited > 1_000_000 or m.out.items.len >= max_missing_images) return;
        if (v.image_data) |el| if (try lay.dataImage(m.a, el, .fit)) |img| if (img.href) |href| try m.check(href);
        for (v.children) |c| try m.data(c, depth + 1);
    }

    fn check(m: *Missing, href0: []const u8) Error!void {
        const a = m.a;
        const href = std.mem.trim(u8, href0, " \t\r\n");
        if (href.len == 0 or href.len > 4096 or std.ascii.startsWithIgnoreCase(href, "data:")) return;
        if (m.out.items.len >= max_missing_images) return;
        if ((try m.seen.getOrPut(a, href)).found_existing) return;
        if (try namedImage(m.doc, href) != null) return;
        const path = (try localImagePath(a, href)) orelse return m.out.append(a, href);
        if (m.opts.images) |im| if (im.hasFn(im.ctx, path)) return;
        if (m.opts.base_dir) |dir| if (m.opts.io) |io| {
            if (openContained(io, dir, path, a, max_image_text)) |f| {
                f.close(io);
                return;
            } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        };
        try m.out.append(a, path);
    }
};

/// A path that stays inside the directory it is relative to.
fn safeRelative(path: []const u8) bool {
    if (path.len == 0 or path.len > 1024) return false;
    if (path[0] == '/' or path[0] == '\\') return false;
    if (std.mem.indexOfScalar(u8, path, ':') != null) return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..")) return false;
    return true;
}

// Tests

const testing = std.testing;

fn openFixture(gpa: Allocator, name: []const u8) !*Document {
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/xfa", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    const bytes = dir.readFileAlloc(io, name, gpa, .unlimited) catch return error.SkipZigTest;
    defer gpa.free(bytes);
    return Document.open(gpa, bytes, .{});
}

const interp = @import("render/interp.zig");

/// The fixture `name` drawn, saved and opened again.
fn drawnFixture(name: []const u8, opts: Options) !*Document {
    const gpa = testing.allocator;
    const doc = try openFixture(gpa, name);
    defer doc.deinit();
    _ = (try drawForm(doc, gpa, opts)) orelse return error.NoXfa;
    const bytes = try @import("writer.zig").saveToBytes(doc, gpa, .{});
    defer gpa.free(bytes);
    return Document.open(gpa, bytes, .{});
}

fn pageText(doc: *Document, page: usize) ![]u8 {
    return @import("text.zig").extractPage(doc, testing.allocator, page);
}

test "drawn pages replace the placeholder, without the XFA" {
    const doc = try drawnFixture("dynamic.pdf", .{});
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 1), try doc.pageCount());
    const cat = try doc.catalog();
    try testing.expect(cat.get("NeedsRendering") == null);
    try testing.expect(cat.get("AcroForm") == null);
    const t = try pageText(doc, 0);
    defer testing.allocator.free(t);
    try testing.expect(std.mem.indexOf(u8, t, "Please wait") == null);
    try testing.expect(std.mem.indexOf(u8, t, "Full name") != null);
    try testing.expect(std.mem.indexOf(u8, t, "Languages") != null);
}

test "flow fixture: pages, master content and values" {
    const doc = try drawnFixture("layout-flow.pdf", .{});
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 3), try doc.pageCount());
    const first = try pageText(doc, 0);
    defer testing.allocator.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "Layout fixture") != null);
    try testing.expect(std.mem.indexOf(u8, first, "Cell 5") != null);
    try testing.expect(std.mem.indexOf(u8, first, "Continued") == null);
    const last = try pageText(doc, 2);
    defer testing.allocator.free(last);
    try testing.expect(std.mem.indexOf(u8, last, "Continued") != null);
    try testing.expect(std.mem.indexOf(u8, last, "Notes start a new page.") != null);
    // Hidden and invisible fields are not drawn.
    try testing.expect(std.mem.indexOf(u8, last, "Hidden") == null);
    try testing.expect(std.mem.indexOf(u8, last, "Invisible") == null);
    try testing.expect(std.mem.indexOf(u8, last, "Last") != null);
}

fn expectPixel(bm: anytype, x: usize, y: usize, want: [3]u8, tol: u8) !void {
    const p = bm.data[(y * bm.width() + x) * 4 ..][0..3];
    for (want, p) |w, g| if (@abs(@as(i32, w) - @as(i32, g)) > tol) {
        std.debug.print("pixel ({d},{d}): want {any}, got {any}\n", .{ x, y, want, p.* });
        return error.TestUnexpectedResult;
    };
}

test "draws fixture: shapes, image, values and marks" {
    const gpa = testing.allocator;
    const doc = try drawnFixture("layout-draws.pdf", .{});
    defer doc.deinit();
    const t = try pageText(doc, 0);
    defer gpa.free(t);
    for ([_][]const u8{ "Draws and fields", "First bold paragraph.", "Second paragraph.", "Right aligned", "Ada Lovelace", "Nairobi", "KE-01", "multi-line", "Kenya", "*******", "Go", "Medium" }) |want| {
        if (std.mem.indexOf(u8, t, want) == null) {
            std.debug.print("missing '{s}' in:\n{s}\n", .{ want, t });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.indexOf(u8, t, "hunter2") == null);

    var r = interp.Renderer.init(gpa, doc, .{});
    defer r.deinit();
    var bm = try r.renderPage(0);
    defer bm.deinit(gpa);
    // The content area starts at (36, 36). Box: yellow, blue round edge.
    try expectPixel(&bm, 108, 115, .{ 255, 255, 0 }, 2);
    try expectPixel(&bm, 36, 115, .{ 0, 0, 255 }, 40);
    // Its corner is round: outside the curve stays white.
    try expectPixel(&bm, 36, 80, .{ 255, 255, 255 }, 2);
    // Diagonal: red through the middle, white off the line.
    try expectPixel(&bm, 230, 115, .{ 255, 0, 0 }, 90);
    try expectPixel(&bm, 210, 100, .{ 255, 255, 255 }, 2);
    // Circle: light green inside, white at the corners of its box.
    try expectPixel(&bm, 316, 115, .{ 200, 255, 200 }, 2);
    try expectPixel(&bm, 284, 82, .{ 255, 255, 255 }, 2);
    // Logo: the checker board, red at the top left, blue at the top right.
    try expectPixel(&bm, 380, 95, .{ 255, 0, 0 }, 2);
    try expectPixel(&bm, 420, 95, .{ 0, 0, 255 }, 2);
    try expectPixel(&bm, 380, 135, .{ 0, 0, 255 }, 2);
    // Framed: its grey fill.
    try expectPixel(&bm, 400, 210, .{ 230, 230, 230 }, 2);
    // The selected radio button has a dot, the others none.
    try expectPixel(&bm, 113, 387, .{ 0, 0, 0 }, 60);
    try expectPixel(&bm, 41, 387, .{ 255, 255, 255 }, 2);
    // The button's fill.
    try expectPixel(&bm, 60, 430, .{ 212, 208, 200 }, 2);
}

/// Whether a pixel near (x, y) is dark.
fn inkNear(bm: anytype, x: usize, y: usize, r: usize) bool {
    for (y -| r..y + r + 1) |yy| for (x -| r..x + r + 1) |xx| {
        if (xx >= bm.width() or yy >= bm.data.len / 4 / bm.width()) continue;
        const p = bm.data[(yy * bm.width() + xx) * 4 ..][0..3];
        if (@as(u32, p[0]) + p[1] + p[2] < 3 * 140) return true;
    };
    return false;
}

test "rotate fixture: turned content is drawn turned" {
    const gpa = testing.allocator;
    const doc = try drawnFixture("layout-rotate.pdf", .{});
    defer doc.deinit();
    var r = interp.Renderer.init(gpa, doc, .{ .scale = 2 });
    defer r.deinit();
    var bm = try r.renderPage(0);
    defer bm.deinit(gpa);
    // D90 (1 x 0.5in, middleCenter at (216, 252) on the page) turned a
    // quarter: its border runs down x = 198 and x = 234, from y = 216 to 288.
    try testing.expect(inkNear(&bm, 396, 500, 2));
    try testing.expect(inkNear(&bm, 468, 540, 2));
    // Unturned its top edge would run along y = 234 from x = 180.
    try testing.expect(!inkNear(&bm, 370, 468, 3));
}

test "split fixture: each part draws its own lines" {
    const gpa = testing.allocator;
    const doc = try drawnFixture("layout-split.pdf", .{});
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 13), try doc.pageCount());
    const t = try pageText(doc, 2);
    defer gpa.free(t);
    // Remarks is split after its sixth line: each line drawn once.
    for ([_][]const u8{ "Remark line 1", "Remark line 6", "Remark line 7", "Remark line 8" }) |want|
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, t, want));
    const first = try pageText(doc, 0);
    defer gpa.free(first);
    // Story2's second paragraph is on the next page.
    try testing.expect(std.mem.indexOf(u8, first, "This second paragraph") != null);
    const second = try pageText(doc, 1);
    defer gpa.free(second);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, second, "This second paragraph"));
    try testing.expect(std.mem.indexOf(u8, second, "The layout processor splits") == null);
}

test "hostile forms draw or fail cleanly" {
    const gpa = testing.allocator;
    // A deep nest of subforms.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendSlice(gpa, "<subform name=\"f\">");
    for (0..120) |_| try deep.appendSlice(gpa, "<subform layout=\"tb\">");
    try deep.appendSlice(gpa, "<field name=\"X\" w=\"1in\" h=\"1in\"/>");
    for (0..121) |_| try deep.appendSlice(gpa, "</subform>");
    const templates = [_][]const u8{
        deep.items,
        // Huge sizes and nonsense numbers.
        "<subform name=\"f\" layout=\"tb\"><field name=\"X\" w=\"1e9in\" h=\"-5in\" minH=\"nan\" maxW=\"inf\"><font size=\"99999pt\"/><value><text>x</text></value></field>" ++
            "<draw name=\"A\" w=\"1in\" h=\"1in\"><value><arc sweepAngle=\"1e300\" startAngle=\"-1e300\"/></value></draw>" ++
            "<draw name=\"I\" w=\"1in\" h=\"1in\"><value><image>!!notbase64!!</image></value></draw>" ++
            "<draw name=\"J\" w=\"1in\" h=\"1in\"><value><image>iVBORw0KGgo=</image></value></draw></subform>",
        // Page areas that are never usable, and breaks in a circle.
        "<subform name=\"f\" layout=\"tb\"><pageSet><pageArea name=\"A\"><occur max=\"0\"/><contentArea w=\"0\" h=\"0\"/></pageArea></pageSet>" ++
            "<subform layout=\"tb\"><breakBefore targetType=\"contentArea\" startNew=\"1\"/><breakAfter targetType=\"pageArea\" startNew=\"1\"/><field name=\"X\" h=\"1in\"/></subform></subform>",
    };
    for (templates) |tmpl| {
        const doc = try openTemplate(gpa, tmpl);
        defer doc.deinit();
        if (drawForm(doc, gpa, .{ .max_pages = 100 })) |res| {
            try testing.expect(res.?.pages >= 1 and res.?.pages <= 100);
            try testing.expect(try doc.pageCount() == res.?.pages);
            const bytes = try @import("writer.zig").saveToBytes(doc, gpa, .{});
            gpa.free(bytes);
        } else |err| switch (err) {
            error.TooComplex => {},
            else => return err,
        }
    }
}

test "text fixture: fonts, Unicode, rich text, comb and signature" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sf = try xfafont.testFonts(arena.allocator());
    const doc = try drawnFixture("layout-text.pdf", .{ .std_fonts = sf });
    defer doc.deinit();
    const t = try pageText(doc, 0);
    defer gpa.free(t);
    for ([_][]const u8{
        "Helvetica AVATAR",                                          "Times bold italic",                                                "Arial from the PDF",                                                       "Myriad Pro bold",
        "\u{2714}\u{2718}\u{2605}\u{260E}",                          "\u{0395}\u{03BB}\u{03BB}\u{03B7}\u{03BD}\u{03B9}\u{03BA}\u{03AC}", "\u{041A}\u{0438}\u{0440}\u{0438}\u{043B}\u{043B}\u{0438}\u{0446}\u{0430}", "\u{20AC}\u{2030}",
        "\u{4E2D}",                                                  "judges my vow.",                                                   "Spread all of these lines",                                                "1234.75",
        "L e t t e r s p a c i n g",                                 "Dear Ada Lovelace, this is bold, italic, red and Times",           "E = mc2 and H2O.",                                                         "Total 42.00",
        "A rich default value in blue.",                             "K E 1 2 3",                                                        "4 7 1 1",                                                                  "Sign here",
        // Symbol's "abgdp": the Greek it shows.
        "\u{03B1}\u{03B2}\u{03B3}\u{03B4}\u{03C0} \u{2211}\u{221E}",
    }) |want| {
        if (std.mem.indexOf(u8, t, want) == null) {
            std.debug.print("missing '{s}' in:\n{s}\n", .{ want, t });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.indexOfScalar(u8, t, '?') == null);

    // Text is drawn with Type0 fonts that carry a ToUnicode CMap: subsets
    // of the bundled fonts (CID-keyed CFF), and the PDF's own Arial reused
    // as it is (TrueType).
    const res = (try doc.getDict(try doc.pageDict(0), "Resources")).?;
    const fonts = (try doc.getDict(res, "Font")).?;
    var subsets: usize = 0;
    var reused: usize = 0;
    for (fonts.entries.items) |e| {
        const f = (try doc.resolveDict(e.value)).?;
        const sub = (try doc.getName(f, "Subtype")).?;
        if (!std.mem.eql(u8, sub, "Type0")) continue;
        try testing.expect(f.get("ToUnicode") != null);
        try testing.expectEqualStrings("Identity-H", (try doc.getName(f, "Encoding")).?);
        const desc = (try doc.getArray(f, "DescendantFonts")).?;
        const cid = (try doc.resolveDict(desc.items[0])).?;
        try testing.expect(cid.get("W") != null);
        const fd = (try doc.getDict(cid, "FontDescriptor")).?;
        if (fd.get("FontFile3") != null) {
            subsets += 1;
            try testing.expectEqual(@as(usize, 7), std.mem.indexOfScalar(u8, (try doc.getName(f, "BaseFont")).?, '+').? + 1);
        }
        if (fd.get("FontFile2") != null) {
            reused += 1;
            try testing.expectEqualStrings("Arial", (try doc.getName(f, "BaseFont")).?);
            try testing.expectEqualStrings("CIDFontType2", (try doc.getName(cid, "Subtype")).?);
        }
    }
    try testing.expect(subsets >= 4);
    try testing.expectEqual(@as(usize, 1), reused);

    var r = interp.Renderer.init(gpa, doc, .{ .std_fonts = sf });
    defer r.deinit();
    var bm = try r.renderPage(0);
    defer bm.deinit(gpa);
    // Code: eight comb cells 21.6pt wide from x = 36; the last three are
    // empty, with their dividers drawn.
    try expectDark(&bm, 186, 189, 545);
    try expectDark(&bm, 164, 167, 545);
    try expectPixel(&bm, 176, 545, .{ 255, 255, 255 }, 2);
    try expectPixel(&bm, 198, 545, .{ 255, 255, 255 }, 2);
    // Signature: the red tag at the top left of the unsigned field.
    try expectPixel(&bm, 408, 534, .{ 220, 30, 30 }, 50);
    try expectPixel(&bm, 500, 550, .{ 255, 255, 255 }, 2);
}

test "fills fixture: gradients, patterns, stipple and images by href" {
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/xfa", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    for ([_]bool{ true, false }) |with_dir| {
        const doc = try drawnFixture("layout-fills.pdf", if (with_dir) .{ .base_dir = dir, .io = io } else .{});
        defer doc.deinit();
        var r = interp.Renderer.init(gpa, doc, .{});
        defer r.deinit();
        var bm = try r.renderPage(0);
        defer bm.deinit(gpa);
        // Linear: from the fill colour (white) to the gradient's.
        try expectPixel(&bm, 40, 97, .{ 255, 255, 255 }, 15);
        try expectPixel(&bm, 154, 97, .{ 0, 0, 255 }, 15);
        try expectPixel(&bm, 177, 97, .{ 0, 0, 255 }, 15);
        try expectPixel(&bm, 291, 97, .{ 255, 255, 255 }, 15);
        try expectPixel(&bm, 370, 68, .{ 0, 160, 0 }, 20);
        try expectPixel(&bm, 370, 126, .{ 255, 255, 255 }, 15);
        // Radial: white in the middle to red at the edge, and the reverse.
        try expectPixel(&bm, 97, 169, .{ 255, 255, 255 }, 5);
        try expectPixel(&bm, 39, 140, .{ 200, 0, 0 }, 25);
        try expectPixel(&bm, 234, 169, .{ 200, 0, 0 }, 5);
        try expectPixel(&bm, 176, 140, .{ 255, 255, 255 }, 25);
        // The oval: a radial fill clipped to the arc.
        try expectPixel(&bm, 234, 313, .{ 255, 255, 0 }, 5);
        try expectPixel(&bm, 175, 283, .{ 255, 255, 255 }, 2);
        // Horizontal hatching: lines on white; stipple: 30% black.
        const hatch = meanRed(&bm, 313, 213, 428, 270);
        try testing.expect(hatch > 150 and hatch < 240);
        const stipple = meanRed(&bm, 40, 285, 155, 342);
        try testing.expect(stipple > 155 and stipple < 200);
        // Images, 72pt boxes from x = 36 every 75.6pt at y = 367.2: a data:
        // URI, an image of the PDF, a file next to it (only with the
        // directory), GIF, BMP and TIFF data, and an http href (never fetched).
        const top = 385;
        try expectPixel(&bm, 54, top, .{ 255, 0, 0 }, 2);
        try expectPixel(&bm, 90, top, .{ 0, 0, 255 }, 2);
        try expectPixel(&bm, 129, top, .{ 255, 0, 0 }, 2);
        try expectPixel(&bm, 205, top, if (with_dir) .{ 0, 128, 255 } else .{ 255, 255, 255 }, 2);
        try expectPixel(&bm, 280, top, .{ 255, 128, 0 }, 2);
        try expectPixel(&bm, 316, top, .{ 255, 255, 255 }, 2);
        try expectPixel(&bm, 392, top, .{ 0, 192, 0 }, 2);
        try expectPixel(&bm, 432, top, .{ 128, 0, 128 }, 2);
        try expectPixel(&bm, 543, 403, .{ 255, 255, 255 }, 2);
    }
}

test "barcodes fixture: every type draws its bars" {
    const gpa = testing.allocator;
    const doc = try drawnFixture("layout-barcodes.pdf", .{});
    defer doc.deinit();
    var r = interp.Renderer.init(gpa, doc, .{});
    defer r.deinit();
    var bm = try r.renderPage(0);
    defer bm.deinit(gpa);
    // Eighteen fields, three to a row 2.5in apart, rows 1.6in apart from
    // (0.5in, 0.9in), each under a 0.2in caption: linear ones 2.3 x 1.1in,
    // QR Code, Data Matrix and Aztec 1.4in square, PDF417 3in wide, and
    // the Intelligent Mail barcode 0.5in high.
    for (0..18) |i| {
        const x: usize = @intFromFloat(72 * (0.5 + 2.5 * @as(f64, @floatFromInt(i % 3))));
        const y: usize = @intFromFloat(72 * (0.9 + 1.6 * @as(f64, @floatFromInt(i / 3))));
        const square = i == 12 or i == 13 or i == 15;
        const w: usize = if (i == 14) 216 else if (square) 100 else 165;
        const h: usize = if (square) 100 else if (i == 17) 36 else 79;
        // Bars or modules across the symbol's middle row.
        var changes: usize = 0;
        var dark = false;
        const row = if (i == 17) y + 20 else y + h / 3;
        for (x..x + w) |px| {
            const d = bm.data[(row * bm.width() + px) * 4] < 128;
            if (d != dark) changes += 1;
            dark = d;
        }
        // The square symbols have fewer, larger modules in a row.
        if (changes < @as(usize, if (square) 4 else 12)) {
            std.debug.print("barcode {d}: {d} changes in its row\n", .{ i, changes });
            return error.TestUnexpectedResult;
        }
    }
}

test "barcodes 2 fixture: stacked rows, moduleHeight and MaxiCode" {
    const gpa = testing.allocator;
    const doc = try drawnFixture("layout-barcodes2.pdf", .{});
    defer doc.deinit();
    // At 4 pixels a point.
    var r = interp.Renderer.init(gpa, doc, .{ .scale = 4 });
    defer r.deinit();
    var bm = try r.renderPage(0);
    defer bm.deinit(gpa);
    const Px = struct {
        bm: *const @TypeOf(bm),
        fn dark(p: @This(), x: f64, y: f64) bool {
            const xi: usize = @intFromFloat(x * 4);
            const yi: usize = @intFromFloat(y * 4);
            return p.bm.data[(yi * p.bm.width() + xi) * 4] < 128;
        }
        fn changes(p: @This(), x0: f64, x1: f64, y: f64) usize {
            var n: usize = 0;
            var d = false;
            var x = x0;
            while (x < x1) : (x += 0.25) {
                if (p.dark(x, y) != d) n += 1;
                d = p.dark(x, y);
            }
            return n;
        }
    };
    const px: Px = .{ .bm = &bm };
    // Code 49 at (0.5in, 1.1in) under its caption: five rows of bars
    // with bars between, filling the field's 0.9in.
    try testing.expect(px.changes(36, 36 + 52, 72 * 1.1 + 20) >= 12);
    try testing.expect(px.changes(36, 36 + 52, 72 * 1.1 + 62) >= 12);
    try testing.expect(px.dark(36 + 10, 72 * 2.0 - 0.5));
    // The codabar with moduleHeight 0.4in at (5.5in, 2.7in): bars that
    // high, its text under them, and nothing further down the field.
    try testing.expect(px.changes(396, 396 + 100, 72 * 2.7 + 14) >= 12);
    for (0..100) |i| try testing.expect(!px.dark(396 + @as(f64, @floatFromInt(i)), 72 * 3.45));
    // MaxiCode at (0.5in, 4.3in): its bullseye 14.5 modules of 0.88mm
    // from the left, halfway down the symbol: a light centre, dark,
    // light and dark rings.
    const x = 0.88 * mm;
    const cx = 36 + 14.5 * x;
    const s3: f64 = @sqrt(3.0);
    const cy = 72 * 4.3 + (32 * s3 / 2 + 2 / s3) * x / 2;
    try testing.expect(!px.dark(cx, cy));
    try testing.expect(px.dark(cx + 1.0 * x, cy));
    try testing.expect(!px.dark(cx + 1.75 * x, cy));
    try testing.expect(px.dark(cx + 2.55 * x, cy));
    try testing.expect(px.dark(cx, cy + 4.1 * x));
    // Hexagons around it.
    try testing.expect(px.changes(36, 36 + 30 * x, 72 * 4.3 + 4) >= 8);
}

test "image files are read under the directory by their real paths" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pdfdir/img");
    try tmp.dir.writeFile(io, .{ .sub_path = "pdfdir/img/logo.png", .data = "PNG!" });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.png", .data = "outside" });
    var dir = try tmp.dir.openDir(io, "pdfdir", .{});
    defer dir.close(io);
    try testing.expectEqualStrings("PNG!", try readContained(io, dir, "img/logo.png", a, 100));
    try testing.expectError(error.TooLarge, readContained(io, dir, "img/logo.png", a, 3));
    try testing.expectError(error.NotFound, readContained(io, dir, "img", a, 100));
    try testing.expectError(error.NotFound, readContained(io, dir, "none.png", a, 100));
    // A link inside the directory to a file outside it is not followed
    // out; one to a file inside is.
    const linked = blk: {
        dir.symLink(io, "../secret.png", "out.png", .{}) catch break :blk false;
        dir.symLink(io, "img/logo.png", "in.png", .{}) catch break :blk false;
        dir.symLink(io, "..", "up", .{ .is_directory = true }) catch break :blk false;
        break :blk true;
    };
    if (linked) {
        try testing.expectError(error.Outside, readContained(io, dir, "out.png", a, 100));
        try testing.expectError(error.Outside, readContained(io, dir, "up/secret.png", a, 100));
        try testing.expectEqualStrings("PNG!", try readContained(io, dir, "in.png", a, 100));
    }
    try testing.expect(within("/r", "/r/x"));
    try testing.expect(!within("/r", "/rx"));
    try testing.expect(!within("/r", "/r"));
    try testing.expect(within("/", "/x"));
    try testing.expectEqualStrings("img/logo.png", (try localImagePath(a, " file:img\\logo.png ")).?);
    try testing.expect(try localImagePath(a, "file:///etc/passwd") == null);
    try testing.expect(try localImagePath(a, "http://example.org/a.png") == null);
}

test "missing images: what neither the PDF, the uploads nor the directory has" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try openFixture(gpa, "layout-fills.pdf");
    defer doc.deinit();
    // No directory: the file, and the URL (as written).
    const none = try missingImages(doc, a, .{});
    try testing.expectEqual(@as(usize, 2), none.len);
    try testing.expectEqualStrings("layout-fills-image.png", none[0]);
    try testing.expectEqualStrings("http://example.org/never-fetched.png", none[1]);
    // The PDF's directory has the file.
    var dir = try std.Io.Dir.cwd().openDir(io, "tests/fixtures/xfa", .{});
    defer dir.close(io);
    const with_dir = try missingImages(doc, a, .{ .base_dir = dir, .io = io });
    try testing.expectEqual(@as(usize, 1), with_dir.len);
    // An upload stands in for it, and is drawn.
    const Up = struct {
        bytes: []const u8,
        fn read(ctx: *anyopaque, al: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
            const u: *@This() = @ptrCast(@alignCast(ctx));
            return if (std.mem.eql(u8, path, "layout-fills-image.png")) try al.dupe(u8, u.bytes) else null;
        }
        fn has(_: *anyopaque, path: []const u8) bool {
            return std.mem.eql(u8, path, "layout-fills-image.png");
        }
    };
    var up: Up = .{ .bytes = try dir.readFileAlloc(io, "layout-fills-image.png", a, .limited(1 << 20)) };
    const images: Images = .{ .ctx = &up, .readFn = Up.read, .hasFn = Up.has };
    const uploaded = try missingImages(doc, a, .{ .images = &images });
    try testing.expectEqual(@as(usize, 1), uploaded.len);
    try testing.expectEqualStrings("http://example.org/never-fetched.png", uploaded[0]);
    const drawn = try drawnFixture("layout-fills.pdf", .{ .images = &images });
    defer drawn.deinit();
    const with_upload = try drawnFixture("layout-fills.pdf", .{ .base_dir = dir, .io = io });
    defer with_upload.deinit();
    var r1 = interp.Renderer.init(gpa, drawn, .{});
    defer r1.deinit();
    var b1 = try r1.renderPage(0);
    defer b1.deinit(gpa);
    var r2 = interp.Renderer.init(gpa, with_upload, .{});
    defer r2.deinit();
    var b2 = try r2.renderPage(0);
    defer b2.deinit(gpa);
    try testing.expectEqualSlices(u8, b2.data, b1.data);
}

/// An XFA-only document of an XDP template and datasets.
fn xdpDoc(gpa: Allocator, template: []const u8, datasets: []const u8) !*Document {
    const doc = try Document.create(gpa);
    errdefer doc.deinit();
    const a = doc.allocator();
    const page = try Object.newDict(a);
    try page.dict.put(a, "MediaBox", try Object.rect(a, .{ 0, 0, 612, 792 }));
    try doc.setPages(&.{try doc.add(page)});
    const af = try Dict.create(a);
    try af.put(a, "Fields", try Object.newArray(a, &.{}));
    const xdp = try std.mem.concat(a, u8, &.{ "<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\"><template xmlns=\"http://www.xfa.org/schema/xfa-template/3.3/\">", template, "</template>", datasets, "</xdp:xdp>" });
    try af.put(a, "XFA", .{ .ref = try doc.addStream(null, xdp) });
    try (try doc.catalog()).put(a, "AcroForm", .{ .dict = af });
    return doc;
}

test "image fields bound to data: drawn from it, its hrefs listed when missing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const png = try std.Io.Dir.cwd().readFileAlloc(io, "tests/fixtures/xfa/layout-fills-image.png", a, .limited(1 << 20));
    const b64 = try a.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    _ = std.base64.standard.Encoder.encode(b64, png);
    const template =
        \\<subform name="form1" layout="tb"><pageSet><pageArea name="P"><contentArea x="0in" y="0in" w="8.5in" h="11in"/>
        \\<medium stock="letter" short="8.5in" long="11in"/></pageArea></pageSet>
        \\<field name="Photo" w="1in" h="1in"><ui><imageEdit/></ui></field>
        \\<field name="Shot" w="1in" h="1in"><ui><imageEdit/></ui></field>
        \\<field name="Inline" w="1in" h="1in"><ui><imageEdit/></ui></field>
        \\<field name="Empty" w="1in" h="1in"><ui><imageEdit/></ui><value><image href="default.png"/></value></field>
        \\</subform>
    ;
    const datasets = try std.mem.concat(a, u8, &.{
        "<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data><form1>",
        "<Photo xfa:contentType=\"image/png\" href=\"pic.png\"/><Shot>shot.png</Shot>",
        "<Inline xfa:contentType=\"image/png\">",
        b64,
        "</Inline><Empty/></form1></xfa:data></xfa:datasets>",
    });
    const Up = struct {
        bytes: []const u8,
        fn read(ctx: *anyopaque, al: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
            const u: *@This() = @ptrCast(@alignCast(ctx));
            return if (std.mem.eql(u8, path, "pic.png")) try al.dupe(u8, u.bytes) else null;
        }
        fn has(_: *anyopaque, path: []const u8) bool {
            return std.mem.eql(u8, path, "pic.png");
        }
    };
    var up: Up = .{ .bytes = png };
    const images: Images = .{ .ctx = &up, .readFn = Up.read, .hasFn = Up.has };
    for ([_]bool{ false, true }) |uploaded| {
        const doc = try xdpDoc(gpa, template, datasets);
        defer doc.deinit();
        const opts: Options = if (uploaded) .{ .images = &images } else .{};
        const missing = try missingImages(doc, a, opts);
        if (uploaded) {
            try testing.expectEqual(@as(usize, 2), missing.len);
            try testing.expectEqualStrings("default.png", missing[0]);
            try testing.expectEqualStrings("shot.png", missing[1]);
        } else {
            try testing.expectEqual(@as(usize, 3), missing.len);
            try testing.expectEqualStrings("default.png", missing[0]);
            try testing.expectEqualStrings("pic.png", missing[1]);
            try testing.expectEqualStrings("shot.png", missing[2]);
        }
        _ = (try drawForm(doc, gpa, opts)) orelse return error.NoXfa;
        var r = interp.Renderer.init(gpa, doc, .{});
        defer r.deinit();
        var bm = try r.renderPage(0);
        defer bm.deinit(gpa);
        // Inline: the data's image; Photo: the upload for its href.
        try expectPixel(&bm, 36, 180, .{ 0, 128, 255 }, 3);
        if (uploaded) try expectPixel(&bm, 36, 36, .{ 0, 128, 255 }, 3) else try expectPixel(&bm, 36, 36, .{ 255, 255, 255 }, 3);
        try expectPixel(&bm, 36, 108, .{ 255, 255, 255 }, 3);
    }
}

test "image hrefs stay in the PDF's directory and read data: URIs" {
    try testing.expect(safeRelative("logo.png"));
    try testing.expect(safeRelative("img/logo.png"));
    try testing.expect(!safeRelative("../logo.png"));
    try testing.expect(!safeRelative("img/../../logo.png"));
    try testing.expect(!safeRelative("/etc/passwd"));
    try testing.expect(!safeRelative("C:\\logo.png"));
    try testing.expect(!safeRelative("http://example.org/a.png"));
    try testing.expect(!safeRelative(""));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("hi!", (try dataUri(a, "text/plain;base64,aGkh")).?);
    try testing.expectEqualStrings("a b", (try dataUri(a, "text/plain,a%20b")).?);
    try testing.expect((try dataUri(a, "no comma")) == null);
}

fn expectDark(bm: anytype, x0: usize, x1: usize, y: usize) !void {
    for (x0..x1 + 1) |x| if (bm.data[(y * bm.width() + x) * 4] < 128) return;
    std.debug.print("nothing dark at y {d} from x {d} to {d}\n", .{ y, x0, x1 });
    return error.TestUnexpectedResult;
}

fn meanRed(bm: anytype, x0: usize, y0: usize, x1: usize, y1: usize) f64 {
    var sum: f64 = 0;
    for (y0..y1) |y| for (x0..x1) |x| {
        sum += @floatFromInt(bm.data[(y * bm.width() + x) * 4]);
    };
    return sum / @as(f64, @floatFromInt((x1 - x0) * (y1 - y0)));
}

/// An XFA-only document of a template body.
fn openTemplate(gpa: Allocator, body: []const u8) !*Document {
    const doc = try Document.create(gpa);
    errdefer doc.deinit();
    const a = doc.allocator();
    const page = try Object.newDict(a);
    try page.dict.put(a, "MediaBox", try Object.rect(a, .{ 0, 0, 612, 792 }));
    try doc.setPages(&.{try doc.add(page)});
    const af = try Dict.create(a);
    try af.put(a, "Fields", try Object.newArray(a, &.{}));
    const xdp = try std.mem.concat(a, u8, &.{ "<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\"><template xmlns=\"http://www.xfa.org/schema/xfa-template/3.3/\">", body, "</template></xdp:xdp>" });
    try af.put(a, "XFA", .{ .ref = try doc.addStream(null, xdp) });
    try (try doc.catalog()).put(a, "AcroForm", .{ .dict = af });
    return doc;
}
