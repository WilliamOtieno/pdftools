//! The pages of an XFA-only form as ordinary PDF pages: the form merged
//! with its data (xfa.formView, after the scripts that run when it
//! opens) is laid out (xfalayout.zig) and drawn as page content, and the
//! XFA is removed. `pdftools render` draws such a form this way, and
//! `pdftools flatten` writes it.
//!
//! Drawn: borders (edges, round corners, solid fills; gradients as their
//! first colour), captions, values (text in the Standard 14 fonts,
//! wrapped to the field), check box and radio button marks, choice list
//! text, button captions, and the text, rectangle, line, arc and image
//! (embedded PNG or JPEG) draws. Fields are drawn as they look, not as
//! form fields. Turned content is drawn turned (a cm about its top left
//! corner); a field or draw split over content areas draws its lines in
//! each part, clipped to it, with its border around each part unless the
//! border's break is open (then, as for containers, the part above has
//! no bottom edge and the part below no top edge).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const xfa = @import("xfa.zig");
const lay = @import("xfalayout.zig");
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
    const view = (try xfa.formView(doc, a, .{ .scripts = opts.scripts, .now = opts.now, .gpa = gpa })) orelse return null;
    const laid = try lay.layout(a, view, .{ .max_pages = opts.max_pages });
    var res: Resources = .{ .doc = doc };
    const refs = try a.alloc(Ref, laid.pages.len);
    for (laid.pages, refs) |p, *r| r.* = try paintPage(a, &res, p);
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
    fonts: [std14.all.len]?Ref = @splat(null),
    /// Images by the look that holds them (null: not decodable).
    images: std.AutoHashMapUnmanaged(*const lay.Look, ?image.EmbeddedImage) = .empty,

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
    if (font_dict) |fd| try resources.put(da, "Font", .{ .dict = fd });
    if (P.used_images.items.len > 0) {
        const xd = try Dict.create(da);
        for (P.used_images.items, 0..) |ref, i| try xd.put(da, try std.fmt.allocPrint(da, "Im{d}", .{i}), .{ .ref = ref });
        try resources.put(da, "XObject", .{ .dict = xd });
    }
    const page = try Dict.create(da);
    try page.put(da, "Type", .{ .name = "Page" });
    try page.put(da, "MediaBox", try Object.rect(da, .{ 0, 0, p.w, p.h }));
    try page.put(da, "Resources", .{ .dict = resources });
    try page.put(da, "Contents", .{ .ref = contents });
    return doc.add(.{ .dict = page });
}

const Painter = struct {
    a: Allocator,
    res: *Resources,
    w: *Writer,
    page_h: f64,
    used_fonts: [std14.all.len]bool = @splat(false),
    used_images: std.ArrayList(Ref) = .empty,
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

    /// A border (or a rectangle draw) around `r0`: its fill, then its edges.
    fn border(P: *Painter, bd: lay.Border, r0: Rect) Error!void {
        const r = r0.inset(bd.inset);
        if (bd.fill) |f| {
            try P.op("q");
            try P.fillColor(f.color);
            try P.roundRectPath(r, bd.radius);
            try P.op("f Q");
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

    fn useFont(P: *Painter, f: lay.Font) Error!void {
        const i = fontIndex(f.metrics);
        P.used_fonts[i] = true;
        try P.put("/F{d} ", .{i});
        try P.num(f.size);
        try P.op("Tf");
    }

    /// Text in `r`, aligned by its paragraph; wrapped to its width unless
    /// `wrap` is false; clipped to `r` when `clip`.
    fn text(P: *Painter, font: lay.Font, para: lay.Para, s: []const u8, r: Rect, wrap: bool, clip: bool) Error!void {
        if (s.len == 0) return;
        const block = try lay.layoutText(P.a, font, para, s, if (wrap) r.w else null);
        if (block.lines.len == 0) return;
        const top = switch (para.v_align) {
            .top => r.y,
            .middle => r.y + (r.h - block.h) / 2,
            .bottom => r.y + r.h - block.h,
        };
        try P.op("q");
        if (clip) {
            try P.rectPath(r);
            try P.op("W n");
        }
        try P.op("BT");
        try P.useFont(font);
        try P.fillColor(font.color);
        var y = top + para.space_above;
        const desc = font.descent();
        var marks: std.ArrayList([3]f64) = .empty;
        for (block.lines) |ln| {
            const avail = r.w - ln.x - para.margin_right;
            const dx = switch (para.h_align) {
                .left => 0,
                .center => (avail - ln.width) / 2,
                .right => avail - ln.width,
            };
            const x = r.x + ln.x + dx;
            const base = y + ln.h - desc;
            y += ln.h;
            if (P.shown) |band| if (y - ln.h < band[0] - 0.01 or y > band[1] + 0.01) continue;
            if (ln.text.len == 0) continue;
            try P.nums(&.{ 1, 0, 0, 1, x, P.py(base) });
            try P.op("Tm");
            object.writeString(P.w, ln.text, false) catch return error.OutOfMemory;
            try P.op(" Tj");
            if (font.underline > 0 or font.line_through > 0) try marks.append(P.a, .{ x, base, ln.width });
        }
        try P.op("ET");
        if (marks.items.len > 0) {
            try P.strokeColor(font.color);
            try P.num(@max(0.5, font.size / 20));
            try P.op("w");
            for (marks.items) |mk| {
                if (font.underline > 0) try P.hline(mk[0], mk[1] + font.size * 0.12, mk[2]);
                if (font.underline > 1) try P.hline(mk[0], mk[1] + font.size * 0.22, mk[2]);
                if (font.line_through > 0) try P.hline(mk[0], mk[1] - font.size * 0.28, mk[2]);
            }
            try P.op("S");
        }
        try P.op("Q");
    }

    fn hline(P: *Painter, x: f64, y: f64, w: f64) Error!void {
        try P.nums(&.{ x, P.py(y) });
        try P.op("m");
        try P.nums(&.{ x + w, P.py(y) });
        try P.op("l");
    }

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

    fn field(P: *Painter, n: *const lay.Node, r: Rect) Error!void {
        const look = n.look orelse return;
        if (look.border) |bd| try P.border(bd, r);
        const regions = try lay.fieldRegions(P.a, n, r.inset(n.margin));
        const wr = regions.widget;
        if (look.ui != .button) if (regions.caption) |cr| {
            const cap = look.caption.?;
            try P.text(cap.font, cap.para, cap.text, cr.inset(cap.margin), true, false);
        };
        switch (look.ui) {
            .button => {
                if (look.ui_border) |ub| try P.border(ub, wr);
                if (regions.caption) |cr| {
                    const cap = look.caption.?;
                    try P.text(cap.font, cap.para, cap.text, cr.inset(cap.margin), true, true);
                }
            },
            .check, .radio => try P.checkButton(n, look, wr),
            .list => {
                if (look.ui_border) |ub| try P.border(ub, wr);
                try P.listBox(n, look, wr.inset(look.ui_margin));
            },
            .image => {
                if (look.ui_border) |ub| try P.border(ub, wr);
                if (look.content == .image) try P.picture(look, look.content.image, wr.inset(look.ui_margin), look.para);
            },
            else => {
                if (look.ui_border) |ub| try P.border(ub, wr);
                var shown = n.text();
                if (look.ui == .password) {
                    const stars = try P.a.alloc(u8, @min(std.unicode.utf8CountCodepoints(shown) catch shown.len, lay.max_text));
                    @memset(stars, '*');
                    shown = stars;
                }
                const inner = wr.inset(look.ui_margin);
                try P.text(look.font, look.para, shown, inner, look.multi_line, true);
            },
        }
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

    fn checkButton(P: *Painter, n: *const lay.Node, look: *const lay.Look, wr: Rect) Error!void {
        const s = @min(look.check.size, @min(wr.w, wr.h));
        if (s <= 0) return;
        const x = switch (look.para.h_align) {
            .left => wr.x,
            .center => wr.x + (wr.w - s) / 2,
            .right => wr.x + wr.w - s,
        };
        const y = switch (look.para.v_align) {
            .top => wr.y,
            .middle => wr.y + (wr.h - s) / 2,
            .bottom => wr.y + wr.h - s,
        };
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
            .text => |t| try P.text(look.font, look.para, t, c, true, false),
            .rect => |rc| try P.border(rc, c),
            .line => |lv| try P.line(lv, c),
            .arc => |ac| try P.arc(ac, c),
            .image => |img| try P.picture(look, img, c, look.para),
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
            try P.fillColor(f.color);
            try P.arcPath(cx, cy, rx, ry, a.start, a.sweep, true);
            try P.op("h f Q");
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

    /// An embedded image in `c`, sized by its aspect.
    fn picture(P: *Painter, look: *const lay.Look, img: lay.Image, c: Rect, para: lay.Para) Error!void {
        const emb = (try P.embed(look, img.data)) orelse return;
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
        const x = switch (para.h_align) {
            .left => c.x,
            .center => c.x + (c.w - w) / 2,
            .right => c.x + c.w - w,
        };
        const y = switch (para.v_align) {
            .top => c.y,
            .middle => c.y + (c.h - h) / 2,
            .bottom => c.y + c.h - h,
        };
        const name = P.used_images.items.len;
        try P.used_images.append(P.a, emb.ref);
        try P.op("q");
        try P.rectPath(c);
        try P.op("W n");
        try P.nums(&.{ w, 0, 0, h, x, P.py(y + h) });
        try P.put("cm /Im{d} Do Q\n", .{name});
    }

    /// The image of a look, embedded once; null when it cannot be read.
    fn embed(P: *Painter, look: *const lay.Look, data: []const u8) Error!?image.EmbeddedImage {
        if (P.res.images.get(look)) |e| return e;
        const emb: ?image.EmbeddedImage = blk: {
            if (data.len > max_image_text) break :blk null;
            const dec = std.base64.standard.decoderWithIgnore(" \t\r\n");
            const buf = try P.a.alloc(u8, data.len);
            const len = dec.decode(buf, data) catch break :blk null;
            break :blk image.embedImage(P.res.doc, buf[0..len], .{}) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        };
        try P.res.images.put(P.a, look, emb);
        return emb;
    }
};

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
