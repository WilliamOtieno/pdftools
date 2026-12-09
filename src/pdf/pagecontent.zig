//! The page content model: what a page's own content stream draws, as
//! objects that can be listed, deleted, moved and scaled, and text lines
//! that can be retyped.
//!
//! The content (a /Contents array counts as one stream) is interpreted
//! with its graphics and text state. Each painting operator becomes a
//! unit: a path (its construction operators and the painting operator), an
//! image (XObject or inline), a form XObject (opaque: its own content is
//! not edited), a shading, or a text run (one text-showing operator).
//! Clipping-only paths are not units. Units are grouped into objects: a
//! top-level marked-content sequence that paints more than once is one
//! object, then a top-level q..Q block that does; wrappers covering more
//! than half the page are looked into instead. The other units are objects
//! of their own, except text runs, which join into lines (same text object,
//! baseline, font, size and colour, close together).
//!
//! Bounding boxes are in default user space, like annotation rectangles:
//! paths by their transformed points (plus half the line width when
//! stroked), images by the unit square, forms by /BBox and /Matrix, text by
//! advance x font ascent/descent; all cut to the clipping path's box.
//!
//! Edits rewrite the content as one new stream (the old streams, which other
//! pages may share, are left alone):
//!  - delete removes painting operators and replaces text by
//!    advance-preserving `[n] TJ`, so the text after it stays put;
//!  - transform wraps operators in `q X cm ... Q` and re-applies the state
//!    they changed. Runs in a text object that also shows other text are
//!    blanked and drawn again, with their full state, after it;
//!  - set_text retypes a line in its own font when it can draw every
//!    character, else in the matching standard 14 font, horizontally
//!    scaled so that the original text would have kept its width.
//!
//! Object and line ids are indices: they are valid for one version of the
//! document.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const object = @import("object.zig");
const Object = object.Object;
const Dict = object.Dict;
const content = @import("content.zig");
const text = @import("text.zig");
const std14 = @import("std14.zig");
const font_mod = @import("render/font.zig");
const color = @import("render/color.zig");
const geom = @import("render/geom.zig");
const Matrix = geom.Matrix;
const Rect = geom.Rect;
const Writer = std.Io.Writer;

const none = std.math.maxInt(u32);

/// Limits on what a page may hold to be listed or edited.
pub const max_ops = 1 << 20;
pub const max_units = 1 << 17;
pub const max_content_bytes = 64 << 20;
const max_q_depth = 1 << 12;
/// Marked-content and q..Q nesting levels that grouping looks into.
const max_container_depth = 64;
const max_run_text = 16 << 10;
/// ExtGState operators remembered per graphics state.
const max_gs = 8;

const everywhere: Rect = .{ .x0 = -std.math.inf(f64), .y0 = -std.math.inf(f64), .x1 = std.math.inf(f64), .y1 = std.math.inf(f64) };

pub const Kind = enum { text, path, image, form, shading, group };

const UnitKind = enum { path, image, form, shading, text };

/// A byte range of the content.
const Slice = struct {
    start: u32 = 0,
    end: u32 = 0,

    fn isEmpty(s: Slice) bool {
        return s.end <= s.start;
    }
};

const Paint = struct {
    /// The CS/cs operator in effect (empty after a device colour operator).
    space: Slice = .{},
    /// The last colour operator.
    value: Slice = .{},
    cs: *const color.ColorSpace = &color.ColorSpace.gray,
    rgb: ?[3]f32 = .{ 0, 0, 0 },
};

const GState = struct {
    ctm: Matrix = .identity,
    ctm_id: u32 = 0,
    clip: Rect = everywhere,
    line_width: f64 = 1,
    fill: Paint = .{},
    stroke: Paint = .{},
    gs: [max_gs]Slice = @splat(.{}),
    gs_n: u8 = 0,
    font: ?*FontInfo = null,
    font_name: []const u8 = "",
    font_size: f64 = 0,
    tc: f64 = 0,
    tw: f64 = 0,
    th: f64 = 1,
    tl: f64 = 0,
    ts: f64 = 0,
    tr: u8 = 0,
};

const OpKind = enum(u8) { other, q, Q, cm, gstate, gs, color, text_state, text_pos, bt, et, show, path, paint, clip, xobject, inline_image, shading, mc_begin, mc_end };

const op_kinds = std.StaticStringMap(OpKind).initComptime(.{
    .{ "q", .q },             .{ "Q", .Q },           .{ "cm", .cm },
    .{ "w", .gstate },        .{ "J", .gstate },      .{ "j", .gstate },
    .{ "M", .gstate },        .{ "d", .gstate },      .{ "ri", .gstate },
    .{ "i", .gstate },        .{ "gs", .gs },         .{ "CS", .color },
    .{ "cs", .color },        .{ "SC", .color },      .{ "SCN", .color },
    .{ "sc", .color },        .{ "scn", .color },     .{ "G", .color },
    .{ "g", .color },         .{ "RG", .color },      .{ "rg", .color },
    .{ "K", .color },         .{ "k", .color },       .{ "Tc", .text_state },
    .{ "Tw", .text_state },   .{ "Tz", .text_state }, .{ "TL", .text_state },
    .{ "Tf", .text_state },   .{ "Tr", .text_state }, .{ "Ts", .text_state },
    .{ "Td", .text_pos },     .{ "TD", .text_pos },   .{ "Tm", .text_pos },
    .{ "T*", .text_pos },     .{ "BT", .bt },         .{ "ET", .et },
    .{ "Tj", .show },         .{ "TJ", .show },       .{ "'", .show },
    .{ "\"", .show },         .{ "m", .path },        .{ "l", .path },
    .{ "c", .path },          .{ "v", .path },        .{ "y", .path },
    .{ "h", .path },          .{ "re", .path },       .{ "S", .paint },
    .{ "s", .paint },         .{ "f", .paint },       .{ "F", .paint },
    .{ "f*", .paint },        .{ "B", .paint },       .{ "B*", .paint },
    .{ "b", .paint },         .{ "b*", .paint },      .{ "n", .paint },
    .{ "W", .clip },          .{ "W*", .clip },       .{ "Do", .xobject },
    .{ "BI", .inline_image }, .{ "sh", .shading },    .{ "BMC", .mc_begin },
    .{ "BDC", .mc_begin },    .{ "EMC", .mc_end },
});

const OpRec = struct {
    start: u32,
    end: u32,
    kind: OpKind,
    /// The other operator of a q/Q or BT/ET pair, or of a marked-content
    /// sequence whose inside is q..Q and BT..ET balanced.
    match: u32 = none,
    /// Innermost open q and marked-content operators, and the open BT.
    q_parent: u32 = none,
    mc_parent: u32 = none,
    bt: u32 = none,
    /// The unit this operator paints or builds.
    unit: u32 = none,
    /// The CTM before the operator (index into `Page.ctms`).
    ctm: u32 = 0,
};

/// A q..Q block or marked-content sequence, for grouping.
const Container = struct { parent: u32, depth: u32 };

const Run = struct {
    /// The state the text is shown with (after the effects of ' and ").
    gs: GState,
    /// Text matrix at the start of the run.
    tm: Matrix,
    /// Advance in text space, TJ adjustments included.
    adv: [2]f64 = .{ 0, 0 },
    /// Advance up to the end of the last glyph (trailing TJ spacing left out).
    ink_end: f64 = 0,
    /// Advance where the first glyph starts (null: no glyphs).
    ink_start: ?f64 = null,
    text: []const u8 = "",
    vertical: bool = false,
    /// Shows something other than spaces.
    inked: bool = false,

    fn trm(r: *const Run) Matrix {
        return r.tm.mul(r.gs.ctm);
    }
};

const Unit = struct {
    kind: UnitKind,
    first: u32,
    last: u32,
    bbox: Rect,
    visible: bool,
    run: ?*Run = null,
    /// Innermost marked-content and q..Q containers.
    mc: u32 = none,
    q: u32 = none,
    group: u32 = none,
    line: u32 = none,
};

pub const Line = struct {
    id: u32,
    object: u32 = none,
    runs: []const u32,
    text: []const u8,
    /// Font resource name and base font.
    font: []const u8,
    base_font: []const u8,
    /// Em size in default user space.
    size: f64,
    color: ?[3]f32,
    /// Baseline start and the unit vector of the writing direction.
    origin: [2]f64,
    dir: [2]f64,
    bbox: Rect,
    /// Distance from the line's start to its end, in the first run's text
    /// space.
    extent: f64,
    visible: bool,
    /// Why the text cannot be retyped (null: it can).
    readonly: ?[]const u8,
    /// The line's own font can draw any printable ASCII text.
    full_font: bool = false,
};

pub const Obj = struct {
    id: u32,
    kind: Kind,
    bbox: Rect,
    units: []const u32,
    /// Visible lines among the units.
    lines: []const u32,
};

const FontInfo = struct {
    dict: *Dict,
    tf: *text.Font,
    base: []const u8 = "",
    type3: bool = false,
    embedded: bool = false,
    asc: f64 = 0.8,
    desc: f64 = -0.2,
    flags: i64 = 0,
    italic_angle: f64 = 0,
    stem_v: f64 = 0,
    weight: f64 = 0,
    /// Codes this page shows with the font: (len << 32) | code.
    shown: std.AutoHashMapUnmanaged(u64, void) = .empty,
    rf: ?*font_mod.Font = null,
    rf_loaded: bool = false,
    rev: ?std.AutoHashMapUnmanaged(u21, text.Font.CodeLen) = null,
    full: ?bool = null,
};

pub const Page = struct {
    gpa: Allocator,
    arena_state: std.heap.ArenaAllocator,
    doc: *Document,
    index: usize,
    /// The decoded content, /Contents arrays joined by newlines.
    data: []const u8 = "",
    resources: ?*Dict = null,
    crop: Rect = .empty,
    ops: []OpRec = &.{},
    ctms: []Matrix = &.{},
    units: []Unit = &.{},
    mcs: []Container = &.{},
    qcs: []Container = &.{},
    lines: []Line = &.{},
    objects: []Obj = &.{},
    end_ctm: Matrix = .identity,
    /// A stream of /Contents could not be decoded: listing works, edits
    /// are refused.
    lossy: bool = false,
    /// Interpretation stopped at a syntax error; the rest is kept as is.
    syntax_error: bool = false,
    fonts: text.Fonts,
    font_infos: std.AutoHashMapUnmanaged(usize, *FontInfo) = .empty,
    loader: font_mod.Loader,
    /// Why the last edit was refused.
    message: []const u8 = "",

    pub fn deinit(p: *Page) void {
        p.fonts.deinit();
        p.arena_state.deinit();
        p.gpa.destroy(p);
    }

    fn arena(p: *Page) Allocator {
        return p.arena_state.allocator();
    }

    fn refuse(p: *Page, comptime fmt: []const u8, args: anytype) error{Refused} {
        p.message = std.fmt.allocPrint(p.arena(), fmt, args) catch "the edit is not possible";
        return error.Refused;
    }

    fn slice(p: *const Page, s: Slice) []const u8 {
        return p.data[s.start..s.end];
    }

    fn opBytes(p: *const Page, k: u32) []const u8 {
        return p.data[p.ops[k].start..p.ops[k].end];
    }

    /// The operator name (the last token of the operator's bytes).
    fn opName(p: *const Page, k: u32) []const u8 {
        const b = p.opBytes(k);
        var i = b.len;
        while (i > 0 and object.isRegularChar(b[i - 1])) i -= 1;
        return b[i..];
    }

    fn lineFor(p: *const Page, u: u32) ?*const Line {
        const l = p.units[u].line;
        return if (l == none) null else &p.lines[l];
    }
};

fn ignoreWarning(_: *anyopaque, _: []const u8) void {}

/// Interpret page `page_index` (zero-based). Fails with TooComplex beyond
/// the limits above.
pub fn analyze(gpa: Allocator, doc: *Document, page_index: usize) !*Page {
    const p = try gpa.create(Page);
    p.* = .{ .gpa = gpa, .arena_state = .init(gpa), .doc = doc, .index = page_index, .fonts = .init(doc, gpa), .loader = undefined };
    errdefer p.deinit();
    p.loader = .{ .doc = doc, .arena = p.arena(), .std_fonts = null, .warn = .{ .ctx = p, .warnFn = ignoreWarning } };
    const pd = try doc.pageDict(page_index);
    if (try doc.pageAttr(pd, "Resources")) |r| p.resources = try doc.resolveDict(r);
    const cb = try doc.pageCropBox(pd);
    p.crop = .{ .x0 = @min(cb[0], cb[2]), .y0 = @min(cb[1], cb[3]), .x1 = @max(cb[0], cb[2]), .y1 = @max(cb[1], cb[3]) };
    try loadContent(p, pd);
    var pass: Pass = .{ .p = p, .a = p.arena() };
    try pass.run();
    try group(p);
    try makeLines(p);
    try makeObjects(p);
    return p;
}

fn loadContent(p: *Page, pd: *Dict) !void {
    const doc = p.doc;
    const c = (try doc.getObj(pd, "Contents")) orelse return;
    switch (c) {
        .stream => |s| p.data = doc.decodeStream(s) catch blk: {
            p.lossy = true;
            break :blk "";
        },
        .array => |arr| {
            var out: std.ArrayList(u8) = .empty;
            for (arr.items) |item| {
                const s = (try doc.resolve(item)).asStream() orelse continue;
                const data = doc.decodeStream(s) catch {
                    p.lossy = true;
                    continue;
                };
                if (out.items.len + data.len + 1 > max_content_bytes) return error.TooComplex;
                try out.appendSlice(p.arena(), data);
                try out.append(p.arena(), '\n');
            }
            p.data = out.items;
        },
        else => {},
    }
    if (p.data.len > max_content_bytes) return error.TooComplex;
}

// Interpretation

const Pass = struct {
    p: *Page,
    a: Allocator,
    ops: std.ArrayList(OpRec) = .empty,
    ctms: std.ArrayList(Matrix) = .empty,
    units: std.ArrayList(Unit) = .empty,
    mcs: std.ArrayList(Container) = .empty,
    qcs: std.ArrayList(Container) = .empty,
    gs: GState = .{},
    stack: std.ArrayList(GState) = .empty,
    /// Open q operators and their containers.
    q_stack: std.ArrayList(u32) = .empty,
    qc_stack: std.ArrayList(u32) = .empty,
    mc_stack: std.ArrayList(McOpen) = .empty,
    bt: u32 = none,
    tm: Matrix = .identity,
    tlm: Matrix = .identity,
    path_first: u32 = none,
    path_box: Rect = .empty,
    path_clip: bool = false,

    const McOpen = struct {
        op: u32,
        container: u32,
        q_depth: u32,
        min_q: u32,
        bt: u32,
        et_seen: bool = false,
        tracked: bool,
    };

    fn run(ps: *Pass) !void {
        const p = ps.p;
        try ps.ctms.append(ps.a, .identity);
        var it = content.Iterator.init(ps.a, p.data);
        while (true) {
            const op = it.next() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    p.syntax_error = true;
                    break;
                },
            } orelse break;
            if (ps.ops.items.len >= max_ops) return error.TooComplex;
            try ps.step(op);
        }
        p.ops = ps.ops.items;
        p.ctms = ps.ctms.items;
        p.units = ps.units.items;
        p.mcs = ps.mcs.items;
        p.qcs = ps.qcs.items;
        p.end_ctm = ps.gs.ctm;
    }

    fn top(list: []const u32) u32 {
        return if (list.len > 0) list[list.len - 1] else none;
    }

    fn step(ps: *Pass, op: content.Op) !void {
        const idx: u32 = @intCast(ps.ops.items.len);
        const kind = op_kinds.get(op.name) orelse .other;
        try ps.ops.append(ps.a, .{
            .start = @intCast(op.start),
            .end = @intCast(op.end),
            .kind = kind,
            .q_parent = top(ps.q_stack.items),
            .mc_parent = if (ps.mc_stack.items.len > 0) ps.mc_stack.items[ps.mc_stack.items.len - 1].op else none,
            .bt = if (kind == .bt) none else ps.bt,
            .ctm = ps.gs.ctm_id,
        });
        const name = op.name;
        switch (kind) {
            .q => {
                if (ps.q_stack.items.len >= max_q_depth) return error.TooComplex;
                try ps.stack.append(ps.a, ps.gs);
                try ps.q_stack.append(ps.a, idx);
                const parent = top(ps.qc_stack.items);
                if (ps.qc_stack.items.len < max_container_depth) {
                    try ps.qcs.append(ps.a, .{ .parent = parent, .depth = @intCast(ps.qc_stack.items.len) });
                    try ps.qc_stack.append(ps.a, @intCast(ps.qcs.items.len - 1));
                } else try ps.qc_stack.append(ps.a, parent);
            },
            .Q => if (ps.q_stack.pop()) |o| {
                _ = ps.qc_stack.pop();
                ps.ops.items[o].match = idx;
                ps.ops.items[idx].match = o;
                ps.gs = ps.stack.pop().?;
                const depth: u32 = @intCast(ps.q_stack.items.len);
                for (ps.mc_stack.items[0..@min(ps.mc_stack.items.len, max_container_depth)]) |*m| m.min_q = @min(m.min_q, depth);
            },
            .cm => if (op.nums(6)) |v| {
                const m = Matrix.fromArray(v);
                if (m.isFinite()) {
                    ps.gs.ctm = m.mul(ps.gs.ctm);
                    try ps.ctms.append(ps.a, ps.gs.ctm);
                    ps.gs.ctm_id = @intCast(ps.ctms.items.len - 1);
                }
            },
            .gstate => if (std.mem.eql(u8, name, "w") and op.operands.len > 0) {
                ps.gs.line_width = @abs(op.num(op.operands.len - 1));
            },
            .gs => {
                const s: Slice = .{ .start = @intCast(op.start), .end = @intCast(op.end) };
                if (ps.gs.gs_n < max_gs) {
                    ps.gs.gs[ps.gs.gs_n] = s;
                    ps.gs.gs_n += 1;
                } else {
                    std.mem.copyForwards(Slice, ps.gs.gs[0 .. max_gs - 1], ps.gs.gs[1..]);
                    ps.gs.gs[max_gs - 1] = s;
                }
            },
            .color => try ps.setColor(op),
            .text_state => ps.textState(op),
            .bt => {
                ps.bt = idx;
                ps.tm = .identity;
                ps.tlm = .identity;
            },
            .et => if (ps.bt != none) {
                ps.ops.items[ps.bt].match = idx;
                ps.ops.items[idx].match = ps.bt;
                for (ps.mc_stack.items[0..@min(ps.mc_stack.items.len, max_container_depth)]) |*m| {
                    if (m.bt == ps.bt) m.et_seen = true;
                }
                ps.bt = none;
            },
            .text_pos => ps.textPos(op),
            .show => try ps.show(idx, op),
            .path => {
                ps.beginPath(idx);
                const m = ps.gs.ctm;
                var pts: [6]f64 = undefined;
                var n: usize = 0;
                if (name.len == 1) switch (name[0]) {
                    'm', 'l' => if (op.nums(2)) |v| {
                        @memcpy(pts[0..2], &v);
                        n = 2;
                    },
                    'c' => if (op.nums(6)) |v| {
                        pts = v;
                        n = 6;
                    },
                    'v', 'y' => if (op.nums(4)) |v| {
                        @memcpy(pts[0..4], &v);
                        n = 4;
                    },
                    else => {},
                } else if (op.nums(4)) |v| { // re
                    for ([_][2]f64{ .{ v[0], v[1] }, .{ v[0] + v[2], v[1] }, .{ v[0], v[1] + v[3] }, .{ v[0] + v[2], v[1] + v[3] } }) |c| {
                        const q = m.apply(c[0], c[1]);
                        ps.path_box.add(q.x, q.y);
                    }
                }
                var i: usize = 0;
                while (i + 1 < n) : (i += 2) {
                    const q = m.apply(pts[i], pts[i + 1]);
                    if (std.math.isFinite(q.x) and std.math.isFinite(q.y)) ps.path_box.add(q.x, q.y);
                }
            },
            .clip => {
                ps.beginPath(idx);
                ps.path_clip = true;
            },
            .paint => try ps.paint(idx, name),
            .xobject => try ps.xobject(idx, op),
            .inline_image => _ = try ps.addUnit(.{ .kind = .image, .first = idx, .last = idx, .bbox = unitSquare(ps.gs.ctm), .visible = true }),
            .shading => {
                const box = ps.gs.clip.intersect(ps.p.crop);
                _ = try ps.addUnit(.{ .kind = .shading, .first = idx, .last = idx, .bbox = box, .visible = true });
            },
            .mc_begin => {
                const depth = ps.mc_stack.items.len;
                const parent = if (depth > 0) ps.mc_stack.items[depth - 1].container else none;
                var container = parent;
                if (depth < max_container_depth) {
                    try ps.mcs.append(ps.a, .{ .parent = parent, .depth = @intCast(depth) });
                    container = @intCast(ps.mcs.items.len - 1);
                }
                const qd: u32 = @intCast(ps.q_stack.items.len);
                try ps.mc_stack.append(ps.a, .{ .op = idx, .container = container, .q_depth = qd, .min_q = qd, .bt = ps.bt, .tracked = depth < max_container_depth });
            },
            .mc_end => if (ps.mc_stack.pop()) |m| {
                const balanced = m.tracked and m.min_q >= m.q_depth and ps.q_stack.items.len == m.q_depth and ps.bt == m.bt and !m.et_seen;
                if (balanced) {
                    ps.ops.items[m.op].match = idx;
                    ps.ops.items[idx].match = m.op;
                }
            },
            .other => {},
        }
    }

    fn beginPath(ps: *Pass, idx: u32) void {
        if (ps.path_first != none) return;
        ps.path_first = idx;
        ps.path_box = .empty;
        ps.path_clip = false;
    }

    fn paint(ps: *Pass, idx: u32, name: []const u8) !void {
        const first = if (ps.path_first != none) ps.path_first else idx;
        const box = if (ps.path_first != none) ps.path_box else Rect.empty;
        const clip = ps.path_first != none and ps.path_clip;
        ps.path_first = none;
        const has_points = box.x0 <= box.x1 and box.y0 <= box.y1;
        if (!std.mem.eql(u8, name, "n") and has_points) {
            var b = box;
            const stroked = switch (name[0]) {
                'S', 's', 'B', 'b' => true,
                else => false,
            };
            if (stroked) {
                const lw = ps.gs.line_width;
                const pad = if (lw > 0) lw / 2 * ps.gs.ctm.maxScale() else 0.5;
                if (std.math.isFinite(pad)) {
                    b.x0 -= pad;
                    b.y0 -= pad;
                    b.x1 += pad;
                    b.y1 += pad;
                }
            }
            const u = try ps.addUnit(.{ .kind = .path, .first = first, .last = idx, .bbox = b, .visible = true });
            for (ps.ops.items[first .. idx + 1]) |*r| switch (r.kind) {
                .path, .clip, .paint => r.unit = u,
                else => {},
            };
        }
        if (clip) ps.gs.clip = ps.gs.clip.intersect(box);
    }

    fn addUnit(ps: *Pass, u_in: Unit) !u32 {
        if (ps.units.items.len >= max_units) return error.TooComplex;
        var u = u_in;
        u.mc = if (ps.mc_stack.items.len > 0) ps.mc_stack.items[ps.mc_stack.items.len - 1].container else none;
        u.q = top(ps.qc_stack.items);
        const clipped = u.bbox.intersect(ps.gs.clip).intersect(ps.p.crop);
        if (clipped.isEmpty() or !finiteRect(clipped)) {
            u.visible = false;
        } else u.bbox = clipped;
        const idx: u32 = @intCast(ps.units.items.len);
        try ps.units.append(ps.a, u);
        ps.ops.items[u.last].unit = idx;
        return idx;
    }

    fn setColor(ps: *Pass, op: content.Op) !void {
        const name = op.name;
        const s: Slice = .{ .start = @intCast(op.start), .end = @intCast(op.end) };
        const stroke = std.ascii.isUpper(name[0]);
        const pt = if (stroke) &ps.gs.stroke else &ps.gs.fill;
        var comps: [color.max_components]f32 = @splat(0);
        var n: usize = 0;
        for (op.operands) |o| {
            if (o.asNumber()) |v| {
                if (n < comps.len) comps[n] = @floatCast(std.math.clamp(v, -1e6, 1e6));
                n += 1;
            }
        }
        switch (name[name.len - 1]) {
            'S', 's' => if (name.len == 2) { // CS cs
                const o = if (op.operands.len > 0) op.operands[op.operands.len - 1] else return;
                pt.cs = color.load(ps.p.doc, ps.a, o, ps.p.resources) catch &color.ColorSpace.gray;
                pt.space = s;
                pt.value = .{};
                var init: [color.max_components]f32 = @splat(0);
                pt.cs.initialColor(&init);
                pt.rgb = if (pt.cs.family == .pattern) null else pt.cs.toRgb(init[0..]);
                return;
            },
            else => {},
        }
        pt.value = s;
        if (std.mem.eql(u8, name, "G") or std.mem.eql(u8, name, "g")) {
            pt.cs = &color.ColorSpace.gray;
            pt.space = .{};
            pt.rgb = .{ comps[0], comps[0], comps[0] };
        } else if (std.mem.eql(u8, name, "RG") or std.mem.eql(u8, name, "rg")) {
            pt.cs = &color.ColorSpace.rgb;
            pt.space = .{};
            pt.rgb = .{ comps[0], comps[1], comps[2] };
        } else if (std.mem.eql(u8, name, "K") or std.mem.eql(u8, name, "k")) {
            pt.cs = &color.ColorSpace.cmyk;
            pt.space = .{};
            pt.rgb = color.cmykToRgb(comps[0], comps[1], comps[2], comps[3]);
        } else if (pt.cs.family == .pattern) {
            pt.rgb = null;
        } else {
            pt.rgb = pt.cs.toRgb(comps[0..std.math.clamp(pt.cs.n, 1, comps.len)]);
        }
        if (pt.rgb) |*c| for (c) |*v| {
            v.* = if (std.math.isFinite(v.*)) std.math.clamp(v.*, 0, 1) else 0;
        };
    }

    fn textState(ps: *Pass, op: content.Op) void {
        const name = op.name;
        const n = op.operands.len;
        if (n == 0) return;
        const v = op.num(n - 1);
        const fin = std.math.isFinite(v);
        switch (name[1]) {
            'f' => if (n >= 2) {
                ps.gs.font_size = if (fin) v else 0;
                if (op.operands[n - 2].asName()) |fname| {
                    ps.gs.font_name = fname;
                    ps.gs.font = fontInfo(ps.p, fname) catch null;
                }
            },
            'c' => ps.gs.tc = if (fin) v else 0,
            'w' => ps.gs.tw = if (fin) v else 0,
            'z' => ps.gs.th = if (fin) v / 100 else 1,
            'L' => ps.gs.tl = if (fin) v else 0,
            's' => ps.gs.ts = if (fin) v else 0,
            'r' => ps.gs.tr = @intFromFloat(std.math.clamp(if (fin) v else 0, 0, 7)),
            else => {},
        }
    }

    fn textPos(ps: *Pass, op: content.Op) void {
        const name = op.name;
        switch (name[1]) {
            'd', 'D' => if (op.nums(2)) |v| {
                if (!std.math.isFinite(v[0]) or !std.math.isFinite(v[1])) return;
                if (name[1] == 'D') ps.gs.tl = -v[1];
                ps.tlm = Matrix.translate(v[0], v[1]).mul(ps.tlm);
                ps.tm = ps.tlm;
            },
            'm' => if (op.nums(6)) |v| {
                const m = Matrix.fromArray(v);
                if (!m.isFinite()) return;
                ps.tlm = m;
                ps.tm = m;
            },
            '*' => ps.nextLine(),
            else => {},
        }
    }

    fn nextLine(ps: *Pass) void {
        ps.tlm = Matrix.translate(0, -ps.gs.tl).mul(ps.tlm);
        ps.tm = ps.tlm;
    }

    fn show(ps: *Pass, idx: u32, op: content.Op) !void {
        const name = op.name;
        const n = op.operands.len;
        if (name[0] == '"' and n >= 3) {
            const aw = op.num(n - 3);
            const ac = op.num(n - 2);
            ps.gs.tw = if (std.math.isFinite(aw)) aw else 0;
            ps.gs.tc = if (std.math.isFinite(ac)) ac else 0;
        }
        if (name[0] == '"' or name[0] == '\'') ps.nextLine();
        const r = try ps.a.create(Run);
        r.* = .{ .gs = ps.gs, .tm = ps.tm };
        var txt: std.ArrayList(u8) = .empty;
        const fi = ps.gs.font;
        if (n > 0) if (fi) |f| {
            r.vertical = f.tf.vertical;
            var gap: f64 = 0;
            switch (op.operands[n - 1]) {
                .string => |s| try ps.showString(r, f, s.bytes, &txt, &gap),
                .array => |arr| for (arr.items) |item| switch (item) {
                    .string => |s| try ps.showString(r, f, s.bytes, &txt, &gap),
                    .integer, .real => {
                        const adj = -(item.asNumber() orelse 0) / 1000 * r.gs.font_size;
                        if (!std.math.isFinite(adj)) continue;
                        if (r.vertical) {
                            ps.tm = Matrix.translate(0, adj).mul(ps.tm);
                            r.adv[1] += adj;
                        } else {
                            const tx = adj * r.gs.th;
                            ps.tm = Matrix.translate(tx, 0).mul(ps.tm);
                            r.adv[0] += tx;
                            gap += tx;
                        }
                    },
                    else => {},
                },
                else => {},
            }
        };
        r.text = txt.items;
        // Box: advance x (descent..ascent), rise included.
        var box: Rect = undefined;
        const fs = r.gs.font_size;
        if (fi) |f| {
            const em = f.tf.em;
            if (r.vertical) {
                box = .{ .x0 = -0.5 * @abs(fs) * em, .x1 = 0.5 * @abs(fs) * em, .y0 = @min(0, r.adv[1]), .y1 = @max(0, r.adv[1]) };
            } else {
                const lo = f.desc * fs * em;
                const hi = f.asc * fs * em;
                const s = r.ink_start orelse 0;
                box = .{ .x0 = @min(s, r.ink_end), .x1 = @max(s, r.ink_end), .y0 = r.gs.ts + @min(lo, hi), .y1 = r.gs.ts + @max(lo, hi) };
            }
        } else box = .empty;
        const page_box = if (box.isEmpty()) Rect.empty else box.transform(r.trm());
        const mode = r.gs.tr;
        const visible = fi != null and r.inked and mode != 3 and mode != 7 and !page_box.isEmpty();
        _ = try ps.addUnit(.{ .kind = .text, .first = idx, .last = idx, .bbox = page_box, .visible = visible, .run = r });
    }

    fn showString(ps: *Pass, r: *Run, f: *FontInfo, bytes: []const u8, txt: *std.ArrayList(u8), gap: *f64) !void {
        const tf = f.tf;
        const fs = r.gs.font_size;
        var buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < bytes.len) {
            const len = tf.codeLength(bytes[i..]);
            const end = @min(bytes.len, i + len);
            const code = beCode(bytes[i..end]);
            const l: u8 = @intCast(end - i);
            i = end;
            const uni = tf.toUnicode(code, l, &buf);
            const w: f64 = tf.width(code, l, uni);
            const space_code = l == 1 and code == 32;
            const spacing = r.gs.tc + (if (space_code) r.gs.tw else 0);
            if (f.shown.count() < 1 << 16) try f.shown.put(ps.a, (@as(u64, l) << 32) | code, {});
            const blank = space_code or isBlank(uni);
            if (!blank) r.inked = true;
            // Text: a space where the run jumps ahead by more than 0.15 em.
            if (txt.items.len < max_run_text) {
                if (gap.* > 0.15 * @abs(fs * r.gs.th) and txt.items.len > 0 and txt.items[txt.items.len - 1] != ' ' and !blank) try txt.append(ps.a, ' ');
                if (uni.len > 0) {
                    try txt.appendSlice(ps.a, uni);
                } else if (space_code) {
                    try txt.append(ps.a, ' ');
                } else try txt.appendSlice(ps.a, "\u{FFFD}");
            }
            gap.* = 0;
            if (r.vertical) {
                var ty = -tf.vAdvance(code, l) * fs + spacing;
                if (ty > 0) ty = -ty;
                if (!std.math.isFinite(ty)) ty = 0;
                ps.tm = Matrix.translate(0, ty).mul(ps.tm);
                r.adv[1] += ty;
            } else {
                if (r.ink_start == null) r.ink_start = r.adv[0];
                var tx = (w * fs + spacing) * r.gs.th;
                if (!std.math.isFinite(tx)) tx = 0;
                ps.tm = Matrix.translate(tx, 0).mul(ps.tm);
                r.adv[0] += tx;
                r.ink_end = r.adv[0];
            }
        }
    }

    fn xobject(ps: *Pass, idx: u32, op: content.Op) !void {
        const doc = ps.p.doc;
        if (op.operands.len == 0) return;
        const xname = op.operands[op.operands.len - 1].asName() orelse return;
        const res = ps.p.resources orelse return;
        const xd = (try doc.getDict(res, "XObject")) orelse return;
        const s = (try doc.getStream(xd, xname)) orelse return;
        const subtype = (try doc.getName(s.dict, "Subtype")) orelse "";
        if (std.mem.eql(u8, subtype, "Image")) {
            _ = try ps.addUnit(.{ .kind = .image, .first = idx, .last = idx, .bbox = unitSquare(ps.gs.ctm), .visible = true });
        } else if (std.mem.eql(u8, subtype, "Form")) {
            const bb = (try doc.getRect(s.dict, "BBox")) orelse return;
            var m: Matrix = .identity;
            if (try doc.getArray(s.dict, "Matrix")) |arr| if (arr.items.len >= 6) {
                var v: [6]f64 = undefined;
                for (0..6) |i| v[i] = (try doc.resolve(arr.items[i])).asNumber() orelse 0;
                const mm = Matrix.fromArray(v);
                if (mm.isFinite()) m = mm;
            };
            const box = (Rect{ .x0 = bb[0], .y0 = bb[1], .x1 = bb[2], .y1 = bb[3] }).transform(m.mul(ps.gs.ctm));
            _ = try ps.addUnit(.{ .kind = .form, .first = idx, .last = idx, .bbox = box, .visible = true });
        }
    }
};

fn finiteRect(r: Rect) bool {
    return std.math.isFinite(r.x0) and std.math.isFinite(r.y0) and std.math.isFinite(r.x1) and std.math.isFinite(r.y1);
}

fn unitSquare(m: Matrix) Rect {
    return (Rect{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 }).transform(m);
}

fn beCode(b: []const u8) u32 {
    var c: u32 = 0;
    for (b) |x| c = (c << 8) | x;
    return c;
}

fn isBlank(s: []const u8) bool {
    for (s) |c| if (c != ' ' and c != '\t' and c != '\n' and c != '\r' and c != 0xC2 and c != 0xA0) return false;
    return true;
}

// Fonts

fn fontInfo(p: *Page, name: []const u8) !?*FontInfo {
    const doc = p.doc;
    const res = p.resources orelse return null;
    const fonts = (try doc.getDict(res, "Font")) orelse return null;
    const fd = (try doc.getDict(fonts, name)) orelse return null;
    if (p.font_infos.get(@intFromPtr(fd))) |fi| return fi;
    const tf = p.fonts.get(fd) orelse return error.OutOfMemory;
    const fi = try p.arena().create(FontInfo);
    fi.* = .{ .dict = fd, .tf = tf };
    describeFont(doc, fi) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
    try p.font_infos.put(p.arena(), @intFromPtr(fd), fi);
    return fi;
}

fn describeFont(doc: *Document, fi: *FontInfo) !void {
    const d = fi.dict;
    fi.base = std14.stripSubset((try doc.getName(d, "BaseFont")) orelse "");
    const subtype = (try doc.getName(d, "Subtype")) orelse "Type1";
    fi.type3 = std.mem.eql(u8, subtype, "Type3");
    var desc = try doc.getDict(d, "FontDescriptor");
    if (std.mem.eql(u8, subtype, "Type0")) {
        if (try doc.getArray(d, "DescendantFonts")) |arr| if (arr.items.len > 0) {
            if (try doc.resolveDict(arr.items[0])) |cf| desc = try doc.getDict(cf, "FontDescriptor");
        };
    }
    const metrics = std14.lookup(fi.base);
    if (metrics) |m| {
        fi.asc = @as(f64, @floatFromInt(m.ascent)) / 1000;
        fi.desc = @as(f64, @floatFromInt(m.descent)) / 1000;
    }
    if (desc) |fd| {
        fi.flags = (try doc.getInt(fd, "Flags")) orelse 0;
        fi.italic_angle = (try doc.getNumber(fd, "ItalicAngle")) orelse 0;
        fi.stem_v = (try doc.getNumber(fd, "StemV")) orelse 0;
        fi.weight = (try doc.getNumber(fd, "FontWeight")) orelse 0;
        fi.embedded = fd.contains("FontFile") or fd.contains("FontFile2") or fd.contains("FontFile3");
        const asc = ((try doc.getNumber(fd, "Ascent")) orelse 0) / 1000;
        const dsc = ((try doc.getNumber(fd, "Descent")) orelse 0) / 1000;
        if (asc > 0.2 and asc < 2) fi.asc = asc;
        if (dsc < 0 and dsc > -1) fi.desc = dsc;
    }
}

/// The renderer's view of the font (glyph programs), loaded on demand.
fn renderFont(p: *Page, fi: *FontInfo) ?*font_mod.Font {
    if (!fi.rf_loaded) {
        fi.rf_loaded = true;
        fi.rf = p.loader.load(fi.dict) catch null;
    }
    return fi.rf;
}

fn reverseMap(p: *Page, fi: *FontInfo) !*std.AutoHashMapUnmanaged(u21, text.Font.CodeLen) {
    if (fi.rev == null) {
        var m: std.AutoHashMapUnmanaged(u21, text.Font.CodeLen) = .empty;
        try fi.tf.unicodeCodes(p.arena(), &m, 1 << 17);
        // Unicode CMaps: the codes are UTF-16 units.
        if (fi.tf.unicode_codes) {
            for (0x20..0x7F) |cp| {
                const gop = try m.getOrPut(p.arena(), @intCast(cp));
                if (!gop.found_existing) gop.value_ptr.* = .{ .code = @intCast(cp), .len = 2 };
            }
        }
        fi.rev = m;
    }
    return &fi.rev.?;
}

/// Whether the font can draw code `c` (showing `cp`) as the page's viewers
/// would: its width is known and, for an embedded font, the program has an
/// outline for it (or, if the program cannot be read, the page shows the
/// code already).
fn canDraw(p: *Page, fi: *FontInfo, c: text.Font.CodeLen, cp: u21) bool {
    const tf = fi.tf;
    if (fi.type3 or tf.vertical) return false;
    if (tf.kind == .simple) {
        const code: u8 = @truncate(c.code);
        if (!tf.has_width[code] and tf.metrics == null) return false;
    }
    if (!fi.embedded) return true;
    const key = (@as(u64, c.len) << 32) | c.code;
    const rf = renderFont(p, fi) orelse return fi.shown.contains(key);
    if (rf.prog.* == .none) return fi.shown.contains(key);
    const rc: font_mod.Code = .{ .code = c.code, .len = c.len };
    if (!rf.hasGlyph(rc)) return false;
    if (cp == ' ' or cp == 0xA0) return true;
    const g = rf.glyph(rc) catch return false;
    return g.path != null;
}

fn fullFont(p: *Page, fi: *FontInfo) bool {
    if (fi.full) |v| return v;
    var ok = !fi.type3 and !fi.tf.vertical;
    if (ok) {
        const rev = reverseMap(p, fi) catch return false;
        for (0x20..0x7F) |cp| {
            const c = rev.get(@intCast(cp)) orelse {
                ok = false;
                break;
            };
            if (!canDraw(p, fi, c, @intCast(cp))) {
                ok = false;
                break;
            }
        }
    }
    fi.full = ok;
    return ok;
}

/// The standard 14 font closest to a font: Times for serif designs,
/// Courier for fixed-pitch ones, Helvetica otherwise, in bold and italic
/// as the name and descriptor say.
fn standardFont(fi: *const FontInfo) []const u8 {
    var buf: [128]u8 = undefined;
    const n = @min(buf.len, fi.base.len);
    const lower = std.ascii.lowerString(buf[0..n], fi.base[0..n]);
    const has = struct {
        fn f(s: []const u8, w: []const u8) bool {
            return std.mem.indexOf(u8, s, w) != null;
        }
    }.f;
    const bold = has(lower, "bold") or has(lower, "black") or has(lower, "heavy") or has(lower, "semibold") or
        has(lower, "demi") or has(lower, "blk") or (fi.flags & (1 << 18)) != 0 or fi.stem_v > 110 or fi.weight >= 600;
    const italic = has(lower, "italic") or has(lower, "oblique") or (fi.flags & (1 << 6)) != 0 or @abs(fi.italic_angle) > 1;
    const fixed = (fi.flags & 1) != 0 or has(lower, "courier") or has(lower, "mono") or has(lower, "consol");
    const style: usize = @as(usize, @intFromBool(bold)) + 2 * @as(usize, @intFromBool(italic));
    if (fixed) return ([_][]const u8{ "Courier", "Courier-Bold", "Courier-Oblique", "Courier-BoldOblique" })[style];
    if (font_mod.isSerif(lower, fi.flags)) return ([_][]const u8{ "Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic" })[style];
    return ([_][]const u8{ "Helvetica", "Helvetica-Bold", "Helvetica-Oblique", "Helvetica-BoldOblique" })[style];
}

// Grouping

fn ancestorAt(cs: []const Container, c: u32, depth: u32) u32 {
    var k = c;
    while (k != none and cs[k].depth > depth) k = cs[k].parent;
    return if (k != none and cs[k].depth == depth) k else none;
}

fn group(p: *Page) !void {
    const a = p.arena();
    const area = (p.crop.x1 - p.crop.x0) * (p.crop.y1 - p.crop.y0);
    var g: Grouper = .{ .p = p, .limit = if (area > 0) area / 2 else std.math.inf(f64) };
    var list: std.ArrayList(u32) = .empty;
    for (0..p.units.len) |i| try list.append(a, @intCast(i));
    try g.partition(list.items, .mc, 0);
    list.clearRetainingCapacity();
    for (p.units, 0..) |u, i| if (u.group == none) try list.append(a, @intCast(i));
    try g.partition(list.items, .q, 0);
}

const Grouper = struct {
    p: *Page,
    limit: f64,
    next: u32 = 0,

    const Which = enum { mc, q };

    fn container(g: *Grouper, which: Which, u: u32, depth: u32) u32 {
        const unit = g.p.units[u];
        return switch (which) {
            .mc => ancestorAt(g.p.mcs, unit.mc, depth),
            .q => ancestorAt(g.p.qcs, unit.q, depth),
        };
    }

    /// Split `units` into runs inside the same container at `depth` and
    /// try each as a group.
    fn partition(g: *Grouper, units: []const u32, which: Which, depth: u32) anyerror!void {
        var i: usize = 0;
        while (i < units.len) {
            const c = g.container(which, units[i], depth);
            var j = i + 1;
            while (j < units.len and g.container(which, units[j], depth) == c) j += 1;
            if (c != none) try g.consider(units[i..j], which, depth);
            i = j;
        }
    }

    fn consider(g: *Grouper, units: []const u32, which: Which, depth: u32) !void {
        if (units.len < 2) return;
        var box: Rect = .empty;
        for (units) |u| if (g.p.units[u].visible) {
            const b = g.p.units[u].bbox;
            box.add(b.x0, b.y0);
            box.add(b.x1, b.y1);
        };
        const big = !box.isEmpty() and (box.x1 - box.x0) * (box.y1 - box.y0) > g.limit;
        if (big) {
            if (depth + 1 < max_container_depth) try g.partition(units, which, depth + 1);
            return;
        }
        for (units) |u| g.p.units[u].group = g.next;
        g.next += 1;
    }
};

// Lines

fn approxEq(x: f64, y: f64, tol: f64) bool {
    return @abs(x - y) <= tol;
}

fn sameColor(x: ?[3]f32, y: ?[3]f32) bool {
    if (x == null or y == null) return x == null and y == null;
    for (0..3) |i| if (@abs(x.?[i] - y.?[i]) > 0.002) return false;
    return true;
}

fn textColor(r: *const Run) ?[3]f32 {
    return if (r.gs.tr == 1 or r.gs.tr == 5) r.gs.stroke.rgb else r.gs.fill.rgb;
}

/// Where run `b` starts, in the text space of run `a`, when both lie on
/// one baseline in the same orientation.
fn relativeStart(a: *const Run, b: *const Run) ?geom.Point {
    const ma = a.trm();
    const mb = b.trm();
    const scale = @max(@abs(ma.a) + @abs(ma.b) + @abs(ma.c) + @abs(ma.d), 1e-9);
    const tol = scale * 1e-3;
    if (!approxEq(ma.a, mb.a, tol) or !approxEq(ma.b, mb.b, tol) or !approxEq(ma.c, mb.c, tol) or !approxEq(ma.d, mb.d, tol)) return null;
    const inv = ma.invert() orelse return null;
    return inv.apply(mb.e, mb.f);
}

fn canJoin(p: *const Page, x: u32, y: u32) bool {
    if (y != x + 1) return false;
    const ux = p.units[x];
    const uy = p.units[y];
    if (ux.kind != .text or uy.kind != .text or ux.group != uy.group) return false;
    const bt = p.ops[ux.last].bt;
    if (bt == none or p.ops[uy.last].bt != bt) return false;
    const a = ux.run.?;
    const b = uy.run.?;
    if (a.vertical or b.vertical or a.gs.font == null or a.gs.font != b.gs.font) return false;
    if (!std.mem.eql(u8, a.gs.font_name, b.gs.font_name)) return false;
    const fs = a.gs.font_size;
    if (fs == 0 or !approxEq(fs, b.gs.font_size, @abs(fs) * 1e-4) or !approxEq(a.gs.th, b.gs.th, 1e-4)) return false;
    if (a.gs.tr != b.gs.tr or !approxEq(a.gs.ts, b.gs.ts, @abs(fs) * 1e-3)) return false;
    if (!sameColor(textColor(a), textColor(b))) return false;
    const pt = relativeStart(a, b) orelse return false;
    const em = @abs(fs * a.gs.th);
    const gap = pt.x - a.ink_end;
    return @abs(pt.y) <= 0.1 * @abs(fs) and gap >= -0.3 * em and gap <= 1.0 * em;
}

fn makeLines(p: *Page) !void {
    const a = p.arena();
    var lines: std.ArrayList(Line) = .empty;
    var runs: std.ArrayList(u32) = .empty;
    for (p.units, 0..) |u, i| {
        if (u.kind != .text) continue;
        const idx: u32 = @intCast(i);
        if (runs.items.len > 0 and !canJoin(p, runs.items[runs.items.len - 1], idx)) {
            try finishLine(p, &lines, try runs.toOwnedSlice(a));
        }
        try runs.append(a, idx);
    }
    if (runs.items.len > 0) try finishLine(p, &lines, try runs.toOwnedSlice(a));
    p.lines = lines.items;
}

fn finishLine(p: *Page, lines: *std.ArrayList(Line), runs: []const u32) !void {
    const a = p.arena();
    const id: u32 = @intCast(lines.items.len);
    const first = p.units[runs[0]].run.?;
    const m = first.trm();
    var txt: std.ArrayList(u8) = .empty;
    var box: Rect = .empty;
    var visible = false;
    var prev: ?*const Run = null;
    for (runs) |ri| {
        const u = &p.units[ri];
        u.line = id;
        const r = u.run.?;
        if (u.visible) visible = true;
        if (!u.bbox.isEmpty() and finiteRect(u.bbox)) {
            box.add(u.bbox.x0, u.bbox.y0);
            box.add(u.bbox.x1, u.bbox.y1);
        }
        if (prev) |pr| if (relativeStart(pr, r)) |pt| {
            const gap = pt.x - pr.ink_end;
            const ends_blank = txt.items.len == 0 or txt.items[txt.items.len - 1] == ' ';
            const starts_blank = r.text.len == 0 or r.text[0] == ' ';
            if (gap > 0.15 * @abs(pr.gs.font_size * pr.gs.th) and !ends_blank and !starts_blank) try txt.append(a, ' ');
        };
        if (txt.items.len < max_run_text) try txt.appendSlice(a, r.text);
        prev = r;
    }
    const last = p.units[runs[runs.len - 1]].run.?;
    var extent = first.adv[0];
    if (m.invert()) |inv| {
        const e = last.trm().apply(last.ink_end, 0);
        extent = inv.apply(e.x, e.y).x;
    }
    const fi = first.gs.font;
    const em = if (fi) |f| f.tf.em else 1;
    const up = m.applyVec(0, 1);
    const along = m.applyVec(1, 0);
    const along_len = @sqrt(along.x * along.x + along.y * along.y);
    const origin = m.apply(0, first.gs.ts);
    const fs = first.gs.font_size;
    var readonly: ?[]const u8 = null;
    if (fi == null) {
        readonly = "the text has no font";
    } else if (fi.?.type3) {
        readonly = "text in Type 3 fonts cannot be retyped";
    } else if (first.vertical) {
        readonly = "vertical text cannot be retyped";
    } else if (first.gs.tr >= 4) {
        readonly = "clipping text cannot be retyped";
    } else if (@abs(fs * first.gs.th) < 1e-9 or along_len < 1e-9) {
        readonly = "the text has no size";
    }
    try lines.append(a, .{
        .id = id,
        .runs = runs,
        .text = std.mem.trim(u8, txt.items, " "),
        .font = first.gs.font_name,
        .base_font = if (fi) |f| f.base else "",
        .size = @abs(fs) * em * @sqrt(up.x * up.x + up.y * up.y),
        .color = textColor(first),
        .origin = .{ origin.x, origin.y },
        .dir = if (along_len > 0) .{ along.x / along_len, along.y / along_len } else .{ 1, 0 },
        .bbox = box,
        .extent = extent,
        .visible = visible,
        .readonly = readonly,
    });
}

// Objects

fn makeObjects(p: *Page) !void {
    const a = p.arena();
    var objs: std.ArrayList(Obj) = .empty;
    // Members of each group, in painting order.
    var n_groups: u32 = 0;
    for (p.units) |u| if (u.group != none) {
        n_groups = @max(n_groups, u.group + 1);
    };
    const members_of = try a.alloc(std.ArrayList(u32), n_groups);
    @memset(members_of, .empty);
    for (p.units, 0..) |u, i| if (u.group != none) try members_of[u.group].append(a, @intCast(i));
    const group_done = try a.alloc(bool, n_groups);
    @memset(group_done, false);
    var line_done: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (p.units, 0..) |u, i| {
        const ui: u32 = @intCast(i);
        if (u.group != none) {
            if (group_done[u.group]) continue;
            group_done[u.group] = true;
            const members = members_of[u.group];
            var lines: std.ArrayList(u32) = .empty;
            var box: Rect = .empty;
            var all_text = true;
            var any_visible = false;
            for (members.items) |k| {
                const v = p.units[k];
                if (v.kind != .text) all_text = false;
                if (v.visible) {
                    any_visible = true;
                    box.add(v.bbox.x0, v.bbox.y0);
                    box.add(v.bbox.x1, v.bbox.y1);
                }
                if (v.line != none and p.lines[v.line].visible and (lines.items.len == 0 or lines.items[lines.items.len - 1] != v.line)) try lines.append(a, v.line);
            }
            if (!any_visible) continue;
            try addObject(p, &objs, if (all_text) .text else .group, box, members.items, lines.items);
        } else if (u.kind == .text) {
            if (u.line == none or (try line_done.getOrPut(a, u.line)).found_existing) continue;
            const l = &p.lines[u.line];
            if (!l.visible) continue;
            try addObject(p, &objs, .text, l.bbox, l.runs, try a.dupe(u32, &.{u.line}));
        } else if (u.visible) {
            const kind: Kind = switch (u.kind) {
                .path => .path,
                .image => .image,
                .form => .form,
                .shading => .shading,
                .text => unreachable,
            };
            try addObject(p, &objs, kind, u.bbox, try a.dupe(u32, &.{ui}), &.{});
        }
    }
    p.objects = objs.items;
}

fn addObject(p: *Page, objs: *std.ArrayList(Obj), kind: Kind, bbox: Rect, units: []const u32, lines: []const u32) !void {
    const id: u32 = @intCast(objs.items.len);
    for (lines) |l| p.lines[l].object = id;
    try objs.append(p.arena(), .{ .id = id, .kind = kind, .bbox = bbox, .units = units, .lines = lines });
}

// Listing

fn round3(v: f64) f64 {
    return if (std.math.isFinite(v)) @round(v * 1000) / 1000 else 0;
}

fn writeRect(jw: *std.json.Stringify, r: Rect) !void {
    try jw.write([4]f64{ round3(r.x0), round3(r.y0), round3(r.x1), round3(r.y1) });
}

/// The objects as a JSON array: {id, kind, bbox, lines?}.
pub fn writeObjects(p: *Page, jw: *std.json.Stringify) !void {
    try jw.beginArray();
    for (p.objects) |o| {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.print("\"o{d}\"", .{o.id});
        try jw.objectField("kind");
        try jw.write(@tagName(o.kind));
        try jw.objectField("bbox");
        try writeRect(jw, o.bbox);
        if (o.lines.len > 0) {
            try jw.objectField("lines");
            try jw.beginArray();
            for (o.lines) |li| try writeLine(p, jw, &p.lines[li]);
            try jw.endArray();
        }
        try jw.endObject();
    }
    try jw.endArray();
}

fn writeLine(p: *Page, jw: *std.json.Stringify, l: *Line) !void {
    if (l.readonly == null) {
        if (p.units[l.runs[0]].run.?.gs.font) |fi| l.full_font = fullFont(p, fi);
    }
    try jw.beginObject();
    try jw.objectField("id");
    try jw.print("\"l{d}\"", .{l.id});
    try jw.objectField("text");
    try jw.write(validUtf8(p.arena(), l.text));
    try jw.objectField("font");
    try jw.write(validUtf8(p.arena(), l.font));
    try jw.objectField("base_font");
    try jw.write(validUtf8(p.arena(), l.base_font));
    try jw.objectField("size");
    try jw.write(round3(l.size));
    try jw.objectField("color");
    if (l.color) |c| {
        try jw.write([3]f64{ round3(c[0]), round3(c[1]), round3(c[2]) });
    } else try jw.write(null);
    try jw.objectField("origin");
    try jw.write([2]f64{ round3(l.origin[0]), round3(l.origin[1]) });
    try jw.objectField("dir");
    try jw.write([2]f64{ round3(l.dir[0]), round3(l.dir[1]) });
    try jw.objectField("bbox");
    try writeRect(jw, l.bbox);
    try jw.objectField("editable");
    try jw.write(l.readonly == null);
    if (l.readonly) |why| {
        try jw.objectField("reason");
        try jw.write(why);
    }
    try jw.objectField("full_font");
    try jw.write(l.full_font);
    try jw.endObject();
}

fn validUtf8(a: Allocator, s: []const u8) []const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| out.append(a, if (c < 0x80) c else '?') catch return "";
    return out.items;
}

/// A plain-text listing, one object per line (for the CLI).
pub fn writeText(p: *Page, w: *Writer) !void {
    for (p.objects) |o| {
        try w.print("o{d} {s} [{d:.1} {d:.1} {d:.1} {d:.1}]", .{ o.id, @tagName(o.kind), round3(o.bbox.x0), round3(o.bbox.y0), round3(o.bbox.x1), round3(o.bbox.y1) });
        if (o.kind != .text and o.lines.len > 0) try w.print(" {d} line(s)", .{o.lines.len});
        try w.writeByte('\n');
        for (o.lines) |li| {
            const l = &p.lines[li];
            try w.print("  l{d} {s} {d:.1}pt: {s}\n", .{ l.id, l.base_font, round3(l.size), l.text });
        }
    }
}

// Editing

pub const SetTextOptions = struct {
    /// New em size in default user space.
    size: ?f64 = null,
    /// New fill colour, RGB in 0..1.
    color: ?[3]f64 = null,
};

pub const SetTextResult = struct {
    /// The standard font used instead of the line's own, if any.
    fallback: ?[]const u8 = null,
};

/// The units selected by object ("o<N>") and line ("l<N>") ids.
fn select(p: *Page, ids: []const []const u8) ![]bool {
    const sel = try p.arena().alloc(bool, p.units.len);
    @memset(sel, false);
    if (ids.len == 0) return p.refuse("no objects given", .{});
    for (ids) |id| {
        const units = try unitsOf(p, id);
        for (units) |u| sel[u] = true;
    }
    return sel;
}

fn unitsOf(p: *Page, id: []const u8) ![]const u32 {
    if (parseId(id, 'o', p.objects.len)) |n| return p.objects[n].units;
    if (parseId(id, 'l', p.lines.len)) |n| return p.lines[n].runs;
    return p.refuse("unknown object '{s}' (the page may have changed; reload)", .{id});
}

fn parseId(id: []const u8, prefix: u8, count: usize) ?u32 {
    if (id.len < 2 or id[0] != prefix) return null;
    const n = std.fmt.parseInt(u32, id[1..], 10) catch return null;
    return if (n < count) n else null;
}

fn lineById(p: *Page, id: []const u8) !*Line {
    if (parseId(id, 'l', p.lines.len)) |n| return &p.lines[n];
    if (parseId(id, 'o', p.objects.len)) |n| {
        const o = p.objects[n];
        if (o.lines.len == 1 and o.kind == .text) return &p.lines[o.lines[0]];
        return p.refuse("object '{s}' is not a single line of text", .{id});
    }
    return p.refuse("unknown line '{s}' (the page may have changed; reload)", .{id});
}

fn checkEditable(p: *Page) !void {
    if (p.lossy) return p.refuse("part of the page content cannot be decoded", .{});
}

const Edit = struct { start: u32, end: u32, text: []const u8, seq: u32 };

const Rewriter = struct {
    p: *Page,
    edits: std.ArrayList(Edit) = .empty,
    /// Text drawn again after text objects (or at the end): by position.
    after: std.AutoArrayHashMapUnmanaged(u32, std.ArrayList(u8)) = .empty,

    fn a(rw: *Rewriter) Allocator {
        return rw.p.arena();
    }

    fn add(rw: *Rewriter, start: u32, end: u32, txt: []const u8) !void {
        try rw.edits.append(rw.a(), .{ .start = start, .end = end, .text = txt, .seq = @intCast(rw.edits.items.len) });
    }

    fn replaceOp(rw: *Rewriter, k: u32, txt: []const u8) !void {
        const r = rw.p.ops[k];
        try rw.add(r.start, r.end, txt);
    }

    fn insertBefore(rw: *Rewriter, k: u32, txt: []const u8) !void {
        const s = rw.p.ops[k].start;
        try rw.add(s, s, txt);
    }

    fn insertAfter(rw: *Rewriter, k: u32, txt: []const u8) !void {
        const e = rw.p.ops[k].end;
        try rw.add(e, e, txt);
    }

    /// The new content.
    fn build(rw: *Rewriter, out_alloc: Allocator) ![]u8 {
        var it = rw.after.iterator();
        while (it.next()) |e| try rw.add(e.key_ptr.*, e.key_ptr.*, e.value_ptr.items);
        const Ctx = struct {
            fn lt(_: void, x: Edit, y: Edit) bool {
                if (x.start != y.start) return x.start < y.start;
                const xi = x.end == x.start;
                const yi = y.end == y.start;
                if (xi != yi) return xi;
                return x.seq < y.seq;
            }
        };
        std.mem.sort(Edit, rw.edits.items, {}, Ctx.lt);
        const data = rw.p.data;
        var out: std.ArrayList(u8) = .empty;
        var pos: u32 = 0;
        for (rw.edits.items) |e| {
            if (e.start < pos) {
                if (e.end <= pos and e.start == e.end) {
                    try out.appendSlice(out_alloc, e.text);
                    continue;
                }
                return error.OverlappingEdits;
            }
            try out.appendSlice(out_alloc, data[pos..e.start]);
            if (e.text.len > 0) {
                if (out.items.len > 0 and !isSpace(out.items[out.items.len - 1])) try out.append(out_alloc, '\n');
                try out.appendSlice(out_alloc, e.text);
                try out.append(out_alloc, '\n');
            } else if (e.end > e.start) try out.append(out_alloc, ' ');
            pos = e.end;
        }
        try out.appendSlice(out_alloc, data[pos..]);
        return out.items;
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\r' or c == '\t';
}

fn writeMatrix(w: *Writer, m: Matrix) !void {
    for ([_]f64{ m.a, m.b, m.c, m.d, m.e, m.f }) |v| {
        try object.writeReal(w, v);
        try w.writeByte(' ');
    }
}

fn writeNum(w: *Writer, v: f64) !void {
    try object.writeReal(w, v);
}

/// Replace the page's content with `data` in a new stream.
fn commit(p: *Page, data: []const u8) !void {
    const doc = p.doc;
    const owned = try doc.allocator().dupe(u8, data);
    const ref = try doc.addStream(null, owned);
    const pd = try doc.pageDict(p.index);
    try pd.put(doc.allocator(), "Contents", .{ .ref = ref });
}

fn finish(p: *Page, rw: *Rewriter) !void {
    var tmp: std.heap.ArenaAllocator = .init(p.gpa);
    defer tmp.deinit();
    const data = try rw.build(tmp.allocator());
    try commit(p, data);
}

/// Delete objects and lines.
pub fn delete(p: *Page, ids: []const []const u8) !void {
    try checkEditable(p);
    const sel = try select(p, ids);
    var rw: Rewriter = .{ .p = p };
    for (sel, 0..) |s, i| if (s) try deleteUnit(&rw, @intCast(i));
    try finish(p, &rw);
}

fn deleteUnit(rw: *Rewriter, u: u32) !void {
    const p = rw.p;
    const unit = p.units[u];
    switch (unit.kind) {
        .path => {
            var clip = false;
            for (p.ops[unit.first .. unit.last + 1]) |r| {
                if (r.kind == .clip and r.unit == u) clip = true;
            }
            if (clip) return rw.replaceOp(unit.last, "n");
            var k = unit.first;
            while (k <= unit.last) : (k += 1) {
                if (p.ops[k].unit == u) try rw.replaceOp(k, "");
            }
        },
        .image, .form, .shading => try rw.replaceOp(unit.last, ""),
        .text => try rw.replaceOp(unit.last, try blankShow(p, u, "")),
    }
}

/// A text-showing operator that shows nothing and moves as `u` did,
/// with `show` (an already advance-correct TJ) in place of the blank.
fn blankShow(p: *Page, u: u32, show: []const u8) ![]const u8 {
    const r = p.units[u].run.?;
    const name = p.opName(p.units[u].last);
    var aw: Writer.Allocating = .init(p.arena());
    const w = &aw.writer;
    if (name.len > 0 and name[0] == '"') {
        try writeNum(w, r.gs.tw);
        try w.writeAll(" Tw ");
        try writeNum(w, r.gs.tc);
        try w.writeAll(" Tc T*\n");
    } else if (name.len > 0 and name[0] == '\'') {
        try w.writeAll("T*\n");
    }
    if (show.len > 0) {
        try w.writeAll(show);
    } else {
        const fs = r.gs.font_size;
        const adv = if (r.vertical) r.adv[1] else r.adv[0];
        if (@abs(adv) > 1e-9) {
            const unit = if (r.vertical) fs else fs * r.gs.th;
            if (@abs(unit) < 1e-12 or !std.math.isFinite(unit)) return p.refuse("text drawn at size 0 cannot be removed without moving the text after it", .{});
            try w.writeByte('[');
            try writeNum(w, round3(-adv * 1000 / unit));
            try w.writeAll("] TJ");
        }
    }
    return aw.written();
}

/// Move, scale or otherwise transform objects and lines by `m`, a matrix
/// in default user space ([a b c d e f], row vectors: x' = a x + c y + e).
pub fn transform(p: *Page, ids: []const []const u8, m6: [6]f64) !void {
    try checkEditable(p);
    const d = Matrix.fromArray(m6);
    if (!d.isFinite() or @abs(d.det()) < 1e-9) return p.refuse("the matrix must be invertible", .{});
    const sel = try select(p, ids);
    var rw: Rewriter = .{ .p = p };
    var t: Transformer = .{ .rw = &rw, .sel = sel, .d = d };
    // Each run of selected units with nothing else painted in between is
    // transformed on its own, in the largest blocks around it that paint
    // nothing else.
    var i: usize = 0;
    var any = false;
    while (i < sel.len) {
        if (!sel[i]) {
            i += 1;
            continue;
        }
        var j = i;
        var lo: u32 = none;
        var hi: u32 = 0;
        while (j < sel.len and sel[j]) : (j += 1) {
            lo = @min(lo, p.units[j].first);
            hi = @max(hi, p.units[j].last);
        }
        const range = t.expand(lo, hi);
        try t.walk(range[0], range[1]);
        any = true;
        i = j;
    }
    if (!any) return p.refuse("nothing to transform", .{});
    try finish(p, &rw);
}

const Transformer = struct {
    rw: *Rewriter,
    sel: []const bool,
    d: Matrix,

    const Count = struct { own: usize = 0, foreign: usize = 0 };

    /// Units painted by operators lo..hi.
    fn count(t: *Transformer, lo: u32, hi: u32) Count {
        const units = t.rw.p.units;
        var c: Count = .{};
        // Units are in painting order: find the first that ends at or after lo.
        var l: usize = 0;
        var h: usize = units.len;
        while (l < h) {
            const mid = (l + h) / 2;
            if (units[mid].last < lo) l = mid + 1 else h = mid;
        }
        var i = l;
        while (i < units.len and units[i].last <= hi) : (i += 1) {
            if (t.sel[i]) c.own += 1 else c.foreign += 1;
        }
        return c;
    }

    /// Grow the range to the q..Q blocks, text objects and marked-content
    /// sequences around it that paint nothing else.
    fn expand(t: *Transformer, lo_in: u32, hi_in: u32) [2]u32 {
        const ops = t.rw.p.ops;
        var lo = lo_in;
        var hi = hi_in;
        while (true) {
            var best: u32 = none;
            for ([_]u32{ ops[lo].q_parent, ops[lo].bt, ops[lo].mc_parent }) |c| {
                if (c == none or c >= lo or ops[c].match == none or ops[c].match <= hi) continue;
                if (best == none or c > best) best = c;
            }
            if (best == none) break;
            if (t.count(best, ops[best].match).foreign > 0) break;
            lo = best;
            hi = ops[best].match;
        }
        return .{ lo, hi };
    }

    const Seg = struct {
        start: u32 = none,
        last_own: u32 = none,

        fn add(s: *Seg, k: u32) void {
            if (s.start == none) s.start = k;
        }
    };

    fn walk(t: *Transformer, lo: u32, hi: u32) anyerror!void {
        const p = t.rw.p;
        const ops = p.ops;
        var seg: Seg = .{};
        var i = lo;
        while (i <= hi) {
            const r = ops[i];
            if (r.bt != none and r.kind != .bt) {
                // Inside a text object opened before the range.
                try t.flush(&seg);
                const et = ops[r.bt].match;
                const e = if (et != none and et <= hi) et else hi + 1;
                if (e > i) try t.insideText(i, e - 1, r.bt);
                i = e;
                if (i <= hi and ops[i].kind == .et) i += 1;
                continue;
            }
            switch (r.kind) {
                .q, .bt, .mc_begin => if (r.match != none and r.match <= hi) {
                    const c = t.count(i, r.match);
                    if (c.foreign == 0) {
                        seg.add(i);
                        if (c.own > 0) seg.last_own = r.match;
                    } else {
                        try t.flush(&seg);
                        if (c.own > 0) {
                            if (r.kind == .bt) {
                                try t.insideText(i + 1, r.match - 1, i);
                            } else if (r.match > i + 1) try t.walk(i + 1, r.match - 1);
                        }
                    }
                    i = r.match + 1;
                    continue;
                } else {
                    try t.flush(&seg);
                    if (r.kind == .bt) {
                        // A text object that does not end in the range.
                        if (i < hi) try t.insideText(i + 1, hi, i);
                        return;
                    }
                },
                .Q, .et, .mc_end => try t.flush(&seg),
                else => if (r.unit != none and !t.sel[r.unit]) {
                    try t.flush(&seg);
                } else {
                    seg.add(i);
                    if (r.unit != none) seg.last_own = i;
                },
            }
            i += 1;
        }
        try t.flush(&seg);
    }

    /// Wrap the operators of a segment that paint something selected.
    fn flush(t: *Transformer, seg: *Seg) !void {
        defer seg.* = .{};
        if (seg.last_own == none) return;
        const p = t.rw.p;
        const s = seg.start;
        const e = seg.last_own;
        const c = p.ctms[p.ops[s].ctm];
        const cinv = c.invert() orelse return p.refuse("content drawn with a degenerate matrix cannot be transformed", .{});
        const x = c.mul(t.d).mul(cinv);
        var aw: Writer.Allocating = .init(p.arena());
        try aw.writer.writeAll("q ");
        try writeMatrix(&aw.writer, x);
        try aw.writer.writeAll("cm");
        try t.rw.insertBefore(s, aw.written());
        var tail: Writer.Allocating = .init(p.arena());
        try tail.writer.writeAll("Q");
        try replay(p, s, e, &tail.writer);
        try t.rw.insertAfter(e, tail.written());
    }

    /// Selected text inside a text object (whose BT is `bt`) that also
    /// shows other text: blank it and draw it again after the object.
    fn insideText(t: *Transformer, lo: u32, hi: u32, bt: u32) !void {
        const p = t.rw.p;
        var k = lo;
        while (k <= hi) : (k += 1) {
            const r = p.ops[k];
            if (r.unit == none or !t.sel[r.unit] or p.units[r.unit].last != k) continue;
            const u = p.units[r.unit];
            if (u.kind != .text) return p.refuse("graphics inside a text object cannot be transformed", .{});
            const run = u.run.?;
            if (run.gs.tr >= 4) return p.refuse("clipping text cannot be transformed", .{});
            try t.rw.replaceOp(k, try blankShow(p, r.unit, ""));
            if (run.gs.font == null or run.gs.font_name.len == 0) continue;
            const et = p.ops[bt].match;
            const pos = if (et != none) p.ops[et].end else @as(u32, @intCast(p.data.len));
            const c_et = if (et != none) p.ctms[p.ops[et].ctm] else p.end_ctm;
            const inv = c_et.invert() orelse return p.refuse("content drawn with a degenerate matrix cannot be transformed", .{});
            const tm = run.tm.mul(run.gs.ctm).mul(t.d).mul(inv);
            const gop = try t.rw.after.getOrPut(p.arena(), pos);
            if (!gop.found_existing) {
                gop.value_ptr.* = .empty;
                if (et == none) try gop.value_ptr.appendSlice(p.arena(), "ET\n");
            }
            var aw: Writer.Allocating = .fromArrayList(p.arena(), gop.value_ptr);
            try redraw(p, r.unit, tm, &aw.writer);
            gop.value_ptr.* = aw.toArrayList();
        }
    }
};

/// Re-apply, after `Q`, the state that operators s..e (a balanced
/// sequence) changed: graphics and text state operators, clipping paths,
/// and the state set inside text objects.
fn replay(p: *Page, s: u32, e: u32, w: *Writer) !void {
    var k = s;
    while (k <= e) {
        const r = p.ops[k];
        switch (r.kind) {
            .q => if (r.match != none and r.match <= e) {
                k = r.match + 1;
                continue;
            },
            .bt => if (r.match != none and r.match <= e) {
                var j = k + 1;
                while (j < r.match) : (j += 1) switch (p.ops[j].kind) {
                    .gstate, .gs, .color, .text_state => try writeOp(p, j, w),
                    else => {},
                };
                k = r.match + 1;
                continue;
            },
            .cm, .gstate, .gs, .color, .text_state => try writeOp(p, k, w),
            .path, .clip => {
                var j = k;
                while (j <= e and (p.ops[j].kind == .path or p.ops[j].kind == .clip)) j += 1;
                var clip = false;
                for (p.ops[k..j]) |o| clip = clip or o.kind == .clip;
                if (clip) {
                    for (k..j) |x| try writeOp(p, @intCast(x), w);
                    try w.writeAll("\nn");
                }
                k = if (j <= e and p.ops[j].kind == .paint) j + 1 else j;
                continue;
            },
            else => {},
        }
        k += 1;
    }
}

fn writeOp(p: *Page, k: u32, w: *Writer) !void {
    try w.writeByte('\n');
    try w.writeAll(p.opBytes(k));
}

fn writeSlice(p: *Page, s: Slice, w: *Writer) !void {
    if (s.isEmpty()) return;
    try w.writeByte('\n');
    try w.writeAll(p.slice(s));
}

fn writePaint(p: *Page, pt: Paint, stroke: bool, w: *Writer) !void {
    if (pt.space.isEmpty() and pt.value.isEmpty()) {
        try w.writeAll(if (stroke) "\n0 G" else "\n0 g");
        return;
    }
    try writeSlice(p, pt.space, w);
    try writeSlice(p, pt.value, w);
}

/// Draw text unit `u` on its own with text matrix `tm`: q, its colour and
/// graphics state, BT, its text state, the text, ET, Q.
fn redraw(p: *Page, u: u32, tm: Matrix, w: *Writer) !void {
    const r = p.units[u].run.?;
    const g = r.gs;
    try w.writeAll("q");
    for (g.gs[0..g.gs_n]) |s| try writeSlice(p, s, w);
    try writePaint(p, g.fill, false, w);
    if (g.tr == 1 or g.tr == 2 or g.tr == 5 or g.tr == 6) {
        try writePaint(p, g.stroke, true, w);
        try w.writeByte('\n');
        try writeNum(w, g.line_width);
        try w.writeAll(" w");
    }
    try w.writeAll("\nBT\n");
    try object.writeName(w, g.font_name);
    try w.writeByte(' ');
    try writeNum(w, g.font_size);
    try w.writeAll(" Tf ");
    try writeTextState(w, g);
    try w.writeByte('\n');
    try writeMatrix(w, tm);
    try w.writeAll("Tm\n");
    try writeShowOperands(p, p.units[u].last, w);
    try w.writeAll("\nET\nQ\n");
}

fn writeTextState(w: *Writer, g: GState) !void {
    try writeNum(w, g.tc);
    try w.writeAll(" Tc ");
    try writeNum(w, g.tw);
    try w.writeAll(" Tw ");
    try writeNum(w, g.th * 100);
    try w.writeAll(" Tz ");
    try writeNum(w, g.tl);
    try w.writeAll(" TL ");
    try writeNum(w, g.ts);
    try w.writeAll(" Ts ");
    try w.print("{d} Tr", .{g.tr});
}

/// A text-showing operator as Tj or TJ (' and " lose their line move).
fn writeShowOperands(p: *Page, k: u32, w: *Writer) !void {
    const name = p.opName(k);
    if (std.mem.eql(u8, name, "Tj") or std.mem.eql(u8, name, "TJ")) return w.writeAll(p.opBytes(k));
    var it = content.Iterator.init(p.arena(), p.opBytes(k));
    const op = (it.next() catch null) orelse return;
    if (op.operands.len == 0) return;
    try object.serialize(w, op.operands[op.operands.len - 1], .{});
    try w.writeAll(" Tj");
}

// Retyping

/// Replace the text of a line. The new text starts where the line starts,
/// in its font, size and colour unless `opts` say otherwise; text after the
/// line in the same text object does not move.
pub fn setText(p: *Page, id: []const u8, new_text: []const u8, opts: SetTextOptions) !SetTextResult {
    try checkEditable(p);
    const line = try lineById(p, id);
    if (line.readonly) |why| return p.refuse("{s}", .{why});
    if (!std.unicode.utf8ValidateSlice(new_text)) return p.refuse("the text is not valid UTF-8", .{});
    const a = p.arena();
    const r1u = line.runs[0];
    const r1 = p.units[r1u].run.?;
    const fi = r1.gs.font.?;
    const g = r1.gs;
    var rw: Rewriter = .{ .p = p };
    var result: SetTextResult = .{};

    // Blank every run but the first.
    for (line.runs[1..]) |u| try rw.replaceOp(p.units[u].last, try blankShow(p, u, ""));

    var txt: std.ArrayList(u21) = .empty;
    var view = std.unicode.Utf8View.initUnchecked(new_text);
    var cps = view.iterator();
    while (cps.nextCodepoint()) |cp| try txt.append(a, if (cp < 0x20 or cp == 0x7F) ' ' else cp);
    if (txt.items.len == 0 or (opts.size != null and opts.size.? <= 0)) {
        try rw.replaceOp(p.units[r1u].last, try blankShow(p, r1u, ""));
        try finish(p, &rw);
        return result;
    }

    var fs = g.font_size;
    if (opts.size) |s| {
        if (!std.math.isFinite(s) or line.size <= 0) return p.refuse("invalid font size", .{});
        fs = g.font_size * s / line.size;
    }
    var th = g.th;
    var font_name = g.font_name;
    var codes: std.ArrayList(u8) = .empty;
    var width: f64 = 0;
    var hex = false;

    // The line's own font, if it can draw every character.
    var own = true;
    {
        const rev = try reverseMap(p, fi);
        var buf: [64]u8 = undefined;
        for (txt.items) |cp| {
            const c = rev.get(cp) orelse {
                own = false;
                break;
            };
            if (!canDraw(p, fi, c, cp)) {
                own = false;
                break;
            }
            var k: u8 = c.len;
            while (k > 0) : (k -= 1) try codes.append(a, @truncate(c.code >> @intCast(8 * (k - 1))));
            const uni = fi.tf.toUnicode(c.code, c.len, &buf);
            const space = c.len == 1 and c.code == 32;
            width += fi.tf.width(c.code, c.len, uni) * fs + g.tc + (if (space) g.tw else 0);
        }
        hex = fi.tf.kind == .type0;
    }
    if (!own) {
        const std_name = standardFont(fi);
        const m = std14.lookup(std_name).?;
        codes.clearRetainingCapacity();
        width = 0;
        hex = false;
        for (txt.items) |cp| {
            const code = std14.unicodeToWinAnsi(cp) orelse {
                var b: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &b) catch 0;
                return p.refuse("'{s}' (U+{X:0>4}) is not in the line's font and the standard fonts cannot write it", .{ b[0..n], cp });
            };
            try codes.append(a, code);
            width += @as(f64, @floatFromInt(m.widths[code])) / 1000 * fs + g.tc + (if (code == 32) g.tw else 0);
        }
        // Scale so the original text in the new font would have kept the
        // line's width.
        var orig: f64 = 0;
        var ov = std.unicode.Utf8View.initUnchecked(line.text);
        var oi = ov.iterator();
        while (oi.nextCodepoint()) |cp| {
            const code = std14.unicodeToWinAnsi(cp) orelse continue;
            orig += (@as(f64, @floatFromInt(m.widths[code])) / 1000 * g.font_size + g.tc + (if (code == 32) g.tw else 0)) * g.th;
        }
        if (orig > 1e-9 and line.extent > 1e-9) th = g.th * std.math.clamp(line.extent / orig, 0.5, 2.0);
        font_name = try addStandardFont(p, std_name);
        result.fallback = std_name;
    }
    width *= th;
    const unit = fs * th;
    if (@abs(unit) < 1e-12) return p.refuse("the text has no size", .{});

    var aw: Writer.Allocating = .init(a);
    const w = &aw.writer;
    const font_changed = !own or fs != g.font_size;
    if (font_changed) {
        try object.writeName(w, font_name);
        try w.writeByte(' ');
        try writeNum(w, fs);
        try w.writeAll(" Tf\n");
    }
    if (th != g.th) {
        try writeNum(w, th * 100);
        try w.writeAll(" Tz\n");
    }
    const stroke_mode = g.tr == 1 or g.tr == 2 or g.tr == 5 or g.tr == 6;
    if (opts.color) |c| {
        for (c) |v| {
            try writeNum(w, std.math.clamp(v, 0, 1));
            try w.writeByte(' ');
        }
        try w.writeAll("rg");
        if (stroke_mode) {
            try w.writeByte(' ');
            for (c) |v| {
                try writeNum(w, std.math.clamp(v, 0, 1));
                try w.writeByte(' ');
            }
            try w.writeAll("RG");
        }
        try w.writeByte('\n');
    }
    try w.writeByte('[');
    try object.writeString(w, codes.items, hex);
    try w.writeByte(' ');
    try writeNum(w, round3((width - r1.adv[0]) * 1000 / unit));
    try w.writeAll("] TJ");
    // Restore the state the following content expects.
    if (font_changed) {
        try w.writeByte('\n');
        try object.writeName(w, g.font_name);
        try w.writeByte(' ');
        try writeNum(w, g.font_size);
        try w.writeAll(" Tf");
    }
    if (th != g.th) {
        try w.writeByte('\n');
        try writeNum(w, g.th * 100);
        try w.writeAll(" Tz");
    }
    if (opts.color != null) {
        try writePaint(p, g.fill, false, w);
        if (stroke_mode) try writePaint(p, g.stroke, true, w);
    }
    try rw.replaceOp(p.units[r1u].last, try blankShow(p, r1u, aw.written()));
    try finish(p, &rw);
    return result;
}

/// Add a standard 14 font (WinAnsiEncoding) to the page's resources,
/// copying them first, and return its resource name.
fn addStandardFont(p: *Page, base: []const u8) ![]const u8 {
    const doc = p.doc;
    const da = doc.allocator();
    const pd = try doc.pageDict(p.index);
    const old = if (try doc.pageAttr(pd, "Resources")) |r| try doc.resolveDict(r) else null;
    const res = if (old) |o| try object.cloneDict(da, o) else try Dict.create(da);
    var fonts: *Dict = undefined;
    if (try doc.getDict(res, "Font")) |f| {
        fonts = try object.cloneDict(da, f);
    } else fonts = try Dict.create(da);
    // Reuse a font added before.
    for (fonts.entries.items) |e| {
        const fd = (try doc.resolveDict(e.value)) orelse continue;
        const bf = (try doc.getName(fd, "BaseFont")) orelse continue;
        const enc = (try doc.getName(fd, "Encoding")) orelse continue;
        if (std.mem.eql(u8, bf, base) and std.mem.eql(u8, enc, "WinAnsiEncoding") and !fd.contains("FontDescriptor") and !fd.contains("Widths")) {
            try res.put(da, "Font", .{ .dict = fonts });
            try pd.put(da, "Resources", .{ .dict = res });
            return e.key;
        }
    }
    var name: []const u8 = try std.fmt.allocPrint(da, "PT{s}", .{base});
    var n: u32 = 2;
    while (fonts.contains(name)) : (n += 1) name = try std.fmt.allocPrint(da, "PT{s}{d}", .{ base, n });
    const fd = try Dict.create(da);
    try fd.put(da, "Type", .{ .name = "Font" });
    try fd.put(da, "Subtype", .{ .name = "Type1" });
    try fd.put(da, "BaseFont", .{ .name = try da.dupe(u8, base) });
    try fd.put(da, "Encoding", .{ .name = "WinAnsiEncoding" });
    const ref = try doc.add(.{ .dict = fd });
    try fonts.put(da, name, .{ .ref = ref });
    try res.put(da, "Font", .{ .dict = fonts });
    try pd.put(da, "Resources", .{ .dict = res });
    return name;
}

// Tests

const testing = std.testing;

/// A PDF whose object i+1 is `objs[i]`.
fn testPdf(gpa: Allocator, objs: []const []const u8) !*Document {
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    var offsets: std.ArrayList(usize) = .empty;
    defer offsets.deinit(gpa);
    try w.writeAll("%PDF-1.7\n");
    for (objs, 1..) |o, n| {
        try offsets.append(gpa, w.end);
        try w.print("{d} 0 obj\n{s}\nendobj\n", .{ n, o });
    }
    const xref = w.end;
    try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{objs.len + 1});
    for (offsets.items) |o| try w.print("{d:0>10} 00000 n \n", .{o});
    try w.print("trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ objs.len + 1, xref });
    return Document.open(gpa, aw.written(), .{});
}

fn testStream(a: Allocator, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ data.len, data });
}

const helv = "/F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>";

/// One page: `content` drawn with `resources`, extra objects from 5 on.
fn testPage(gpa: Allocator, content_data: []const u8, resources: []const u8, extra: []const []const u8) !*Document {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var objs: std.ArrayList([]const u8) = .empty;
    try objs.append(a, "<< /Type /Catalog /Pages 2 0 R >>");
    try objs.append(a, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
    try objs.append(a, try std.fmt.allocPrint(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << {s} >> >>", .{resources}));
    try objs.append(a, try testStream(a, content_data));
    try objs.appendSlice(a, extra);
    return testPdf(gpa, objs.items);
}

fn findLine(p: *const Page, txt: []const u8) ?*const Line {
    for (p.lines) |*l| if (std.mem.eql(u8, l.text, txt)) return l;
    return null;
}

fn expectNear(expected: f64, actual: f64) !void {
    try testing.expectApproxEqAbs(expected, actual, 0.01);
}

test "objects: text lines, paths, images, inline images, forms" {
    const gpa = testing.allocator;
    const doc = try testPage(gpa,
        \\BT /F1 12 Tf 72 700 Td (Hello) Tj ( world) Tj 200 0 Td (Far) Tj ET
        \\1 0 0 RG 2 w 100 100 m 200 100 l S
        \\0 0 1 rg 300 300 50 40 re f
        \\0 0 612 792 re W n
        \\q 100 0 0 50 400 500 cm /Im1 Do Q
        \\q 20 0 0 10 50 50 cm BI /W 1 /H 1 /CS /G /BPC 8 ID x EI Q
        \\q 1 0 0 1 10 20 cm /Fm1 Do Q
    , "/Font << " ++ helv ++ " >> /XObject << /Im1 5 0 R /Fm1 6 0 R >>", &.{
        "<< /Type /XObject /Subtype /Image /Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Length 1 >>\nstream\nx\nendstream",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 30 40] /Matrix [2 0 0 2 0 0] /Length 0 >>\nstream\n\nendstream",
    });
    defer doc.deinit();
    const p = try analyze(gpa, doc, 0);
    defer p.deinit();

    try testing.expectEqual(@as(usize, 7), p.objects.len);
    const o = p.objects;
    try testing.expectEqual(Kind.text, o[0].kind);
    try testing.expectEqual(Kind.text, o[1].kind);
    try testing.expectEqual(Kind.path, o[2].kind);
    try testing.expectEqual(Kind.path, o[3].kind);
    try testing.expectEqual(Kind.image, o[4].kind);
    try testing.expectEqual(Kind.image, o[5].kind);
    try testing.expectEqual(Kind.form, o[6].kind);

    const hello = p.lines[o[0].lines[0]];
    try testing.expectEqualStrings("Hello world", hello.text);
    try testing.expectEqualStrings("F1", hello.font);
    try testing.expectEqualStrings("Helvetica", hello.base_font);
    try expectNear(12, hello.size);
    try expectNear(72, hello.origin[0]);
    try expectNear(700, hello.origin[1]);
    try testing.expect(hello.readonly == null);
    try testing.expectEqualStrings("Far", p.lines[o[1].lines[0]].text);
    // Helvetica ascent 718, descent -207.
    try expectNear(700 - 0.207 * 12, o[0].bbox.y0);
    try expectNear(700 + 0.718 * 12, o[0].bbox.y1);

    // Stroked line: half the line width around it.
    try expectNear(99, o[2].bbox.x0);
    try expectNear(99, o[2].bbox.y0);
    try expectNear(201, o[2].bbox.x1);
    try expectNear(101, o[2].bbox.y1);
    try expectNear(300, o[3].bbox.x0);
    try expectNear(340, o[3].bbox.y1);
    try expectNear(400, o[4].bbox.x0);
    try expectNear(550, o[4].bbox.y1);
    try expectNear(70, o[5].bbox.x1);
    try expectNear(60, o[5].bbox.y1);
    try expectNear(10, o[6].bbox.x0);
    try expectNear(70, o[6].bbox.x1);
    try expectNear(100, o[6].bbox.y1);

    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try writeObjects(p, &jw);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"text\":\"Hello world\"") != null);
}

test "objects: marked-content and q..Q groups, page-size wrappers" {
    const gpa = testing.allocator;
    const doc = try testPage(gpa,
        // A logo: its q is closed in the next sequence.
        \\/Artifact <</O /Layout>> BDC q 0 0 612 792 re W n
        \\q 1 0 0 1 100 700 cm 0 0 10 10 re f Q 0 0 1 rg q 120 700 10 10 re f Q EMC
        \\/P <</MCID 0>> BDC Q BT /F1 12 Tf 72 600 Td (Title) Tj ET EMC
        \\q 300 300 m 310 310 l S 320 300 m 330 310 l S Q
        \\q 0 0 612 792 re f 1 g 10 10 20 20 re f Q
        \\/P <</MCID 1>> BDC BT /F1 10 Tf 72 500 Td (Line one) Tj 0 -12 Td (Line two) Tj ET EMC
        \\BT /F1 10 Tf 72 400 Td 3 Tr (Hidden) Tj 0 Tr ( ) Tj ET
    , "/Font << " ++ helv ++ " >>", &.{});
    defer doc.deinit();
    const p = try analyze(gpa, doc, 0);
    defer p.deinit();
    const o = p.objects;
    try testing.expectEqual(@as(usize, 6), o.len);
    try testing.expectEqual(Kind.group, o[0].kind);
    try testing.expectEqual(@as(usize, 2), o[0].units.len);
    try expectNear(100, o[0].bbox.x0);
    try expectNear(130, o[0].bbox.x1);
    try testing.expectEqual(Kind.text, o[1].kind);
    try testing.expectEqualStrings("Title", p.lines[o[1].lines[0]].text);
    try testing.expectEqual(Kind.group, o[2].kind);
    try testing.expectEqual(@as(usize, 2), o[2].units.len);
    // The page-size block is looked into: its two fills stand alone.
    try testing.expectEqual(Kind.path, o[3].kind);
    try testing.expectEqual(Kind.path, o[4].kind);
    try expectNear(10, o[4].bbox.x0);
    try testing.expectEqual(Kind.text, o[5].kind);
    try testing.expectEqual(@as(usize, 2), o[5].lines.len);
    try testing.expectEqualStrings("Line one", p.lines[o[5].lines[0]].text);
    try testing.expectEqualStrings("Line two", p.lines[o[5].lines[1]].text);
    try testing.expectEqual(@as(?[3]f32, .{ 0, 0, 0 }), p.lines[o[5].lines[0]].color);
}

test "objects: bounding boxes are in default user space" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try testPdf(gpa, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /Rotate 90 /MediaBox [100 200 712 992] >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << " ++ helv ++ " >> >> >>",
        try testStream(a, "110 210 20 30 re f BT /F1 10 Tf 0 1 -1 0 300 400 Tm (Up) Tj ET"),
    });
    defer doc.deinit();
    const p = try analyze(gpa, doc, 0);
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.objects.len);
    const r = p.objects[0].bbox;
    try expectNear(110, r.x0);
    try expectNear(210, r.y0);
    try expectNear(130, r.x1);
    try expectNear(240, r.y1);
    const l = p.lines[0];
    try expectNear(300, l.origin[0]);
    try expectNear(400, l.origin[1]);
    try expectNear(0, l.dir[0]);
    try expectNear(1, l.dir[1]);
    try expectNear(10, l.size);
    // Rotated text: the box runs up from the origin.
    try expectNear(400, l.bbox.y0);
    try testing.expect(l.bbox.x1 > 300 and l.bbox.x0 < 300);
}

/// Analyze page 0 again after an edit.
fn reanalyze(doc: *Document) !*Page {
    return analyze(testing.allocator, doc, 0);
}

fn pageContent(doc: *Document, i: usize) ![]const u8 {
    return doc.pageContents(try doc.pageDict(i));
}

test "delete keeps the text after it in place" {
    const gpa = testing.allocator;
    const doc = try testPage(gpa,
        \\BT /F1 12 Tf 72 700 Td [(Left) -20000] TJ (Right) Tj 0 -20 Td (Below) ' ET
        \\0 0 1 rg 100 100 50 50 re f 0 0 612 792 re W n q 10 0 0 10 0 0 cm /Im1 Do Q
    , "/Font << " ++ helv ++ " >> /XObject << /Im1 5 0 R >>", &.{
        "<< /Type /XObject /Subtype /Image /Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Length 1 >>\nstream\nx\nendstream",
    });
    defer doc.deinit();
    const before = try analyze(gpa, doc, 0);
    defer before.deinit();
    const right = findLine(before, "Right").?.*;
    const below = findLine(before, "Below").?.*;
    try testing.expectEqual(@as(usize, 5), before.objects.len);
    try delete(before, &.{ "l0", "o3" });

    const after = try reanalyze(doc);
    defer after.deinit();
    try testing.expect(findLine(after, "Left") == null);
    const r2 = findLine(after, "Right").?;
    try expectNear(right.origin[0], r2.origin[0]);
    try expectNear(right.origin[1], r2.origin[1]);
    try expectNear(below.origin[1], findLine(after, "Below").?.origin[1]);
    // The rectangle is gone, the image and the clip remain.
    try testing.expectEqual(@as(usize, 3), after.objects.len);
    try testing.expectEqual(Kind.image, after.objects[2].kind);
    const data = try pageContent(doc, 0);
    try testing.expect(std.mem.indexOf(u8, data, "W n") != null);
    try testing.expect(std.mem.indexOf(u8, data, "re f") == null);
}

test "transform paths, images and groups; the state after them is kept" {
    const gpa = testing.allocator;
    const doc = try testPage(gpa,
        \\0 0 1 rg 100 100 50 50 re f
        \\q 100 0 0 50 400 500 cm /Im1 Do Q
        \\/Artifact BMC 1 0 0 1 50 0 cm 0 0 10 10 re f 20 0 10 10 re f 1 0 0 rg EMC
        \\0 0 5 5 re f
    , "/XObject << /Im1 5 0 R >>", &.{
        "<< /Type /XObject /Subtype /Image /Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Length 1 >>\nstream\nx\nendstream",
    });
    defer doc.deinit();
    {
        const p = try analyze(gpa, doc, 0);
        defer p.deinit();
        try testing.expectEqual(@as(usize, 4), p.objects.len);
        try testing.expectEqual(Kind.group, p.objects[2].kind);
        try transform(p, &.{ "o0", "o1" }, .{ 1, 0, 0, 1, 10, 20 });
    }
    {
        const p = try reanalyze(doc);
        defer p.deinit();
        try expectNear(110, p.objects[0].bbox.x0);
        try expectNear(120, p.objects[0].bbox.y0);
        try expectNear(410, p.objects[1].bbox.x0);
        try expectNear(570, p.objects[1].bbox.y1);
        try expectNear(50, p.objects[2].bbox.x0);
        try transform(p, &.{"o2"}, .{ 2, 0, 0, 2, 100, 0 });
    }
    const p = try reanalyze(doc);
    defer p.deinit();
    // Scaled by 2 about the origin, then moved right.
    try expectNear(200, p.objects[2].bbox.x0);
    try expectNear(260, p.objects[2].bbox.x1);
    try expectNear(20, p.objects[2].bbox.y1);
    // Drawn after the group with its cm: unchanged, and still red.
    const last = p.objects[3];
    try expectNear(50, last.bbox.x0);
    try expectNear(55, last.bbox.x1);
    const data = try pageContent(doc, 0);
    const q_end = std.mem.lastIndexOf(u8, data, "Q").?;
    try testing.expect(std.mem.indexOf(u8, data[q_end..], "1 0 0 rg") != null);
}

test "transform a text line in the middle of a text object" {
    const gpa = testing.allocator;
    const doc = try testPage(gpa,
        \\BT /F1 12 Tf 0.2 g 72 700 Td (Keep) Tj 0 -20 Td 1 0 0 rg (Move) Tj 0 -20 Td 0 g (After) Tj ET
        \\BT /F1 12 Tf 300 300 Td (Whole) Tj ET
    , "/Font << " ++ helv ++ " >>", &.{});
    defer doc.deinit();
    {
        const p = try analyze(gpa, doc, 0);
        defer p.deinit();
        try testing.expectEqual(@as(usize, 4), p.lines.len);
        try transform(p, &.{ "l1", "l3" }, .{ 1, 0, 0, 1, 100, 10 });
    }
    const p = try reanalyze(doc);
    defer p.deinit();
    const keep = findLine(p, "Keep").?;
    try expectNear(72, keep.origin[0]);
    try expectNear(700, keep.origin[1]);
    const after = findLine(p, "After").?;
    try expectNear(72, after.origin[0]);
    try expectNear(660, after.origin[1]);
    try testing.expectEqual(@as(?[3]f32, .{ 0, 0, 0 }), after.color);
    const moved = findLine(p, "Move").?;
    try expectNear(172, moved.origin[0]);
    try expectNear(690, moved.origin[1]);
    try expectNear(12, moved.size);
    try testing.expectEqual(@as(?[3]f32, .{ 1, 0, 0 }), moved.color);
    const whole = findLine(p, "Whole").?;
    try expectNear(400, whole.origin[0]);
    try expectNear(310, whole.origin[1]);
    // The blanked run keeps its advance: one text object still shows
    // Keep and After, Move is drawn after it.
    const data = try pageContent(doc, 0);
    const et = std.mem.indexOf(u8, data, "ET").?;
    try testing.expect(std.mem.indexOf(u8, data[0..et], "(Move)") == null);
    try testing.expect(std.mem.indexOf(u8, data[et..], "(Move) Tj") != null);
    try testing.expect(std.mem.indexOf(u8, data, "q 1 0 0 1 100 10 cm\nBT /F1 12 Tf 300 300 Td (Whole) Tj ET\nQ") != null);
}

test "set_text in the line's own font keeps what follows in place" {
    const gpa = testing.allocator;
    const doc = try testPage(gpa,
        \\BT /F1 12 Tf 72 700 Td [(Hello) -20000] TJ (Next) Tj ET
    , "/Font << " ++ helv ++ " >>", &.{});
    defer doc.deinit();
    var next_x: f64 = 0;
    {
        const p = try analyze(gpa, doc, 0);
        defer p.deinit();
        next_x = findLine(p, "Next").?.origin[0];
        const res = try setText(p, "l0", "Goodbye (all)", .{});
        try testing.expect(res.fallback == null);
    }
    {
        const p = try reanalyze(doc);
        defer p.deinit();
        const l = findLine(p, "Goodbye (all)").?;
        try expectNear(72, l.origin[0]);
        try testing.expectEqualStrings("F1", l.font);
        try expectNear(next_x, findLine(p, "Next").?.origin[0]);
        // Size and colour.
        try testing.expectEqual(@as(u32, 0), l.object);
        _ = try setText(p, "o0", "Big", .{ .size = 24, .color = .{ 1, 0, 0 } });
    }
    const p = try reanalyze(doc);
    defer p.deinit();
    const big = findLine(p, "Big").?;
    try expectNear(24, big.size);
    try testing.expectEqual(@as(?[3]f32, .{ 1, 0, 0 }), big.color);
    const next = findLine(p, "Next").?;
    try expectNear(next_x, next.origin[0]);
    try expectNear(12, next.size);
    try testing.expectEqual(@as(?[3]f32, .{ 0, 0, 0 }), next.color);
}

test "set_text falls back to a standard font, scaled to the line's width" {
    const gpa = testing.allocator;
    var widths: [91][]const u8 = @splat("600");
    const w = try std.mem.join(gpa, " ", &widths);
    defer gpa.free(w);
    const font = try std.fmt.allocPrint(gpa, "<< /Type /Font /Subtype /TrueType /BaseFont /ABCDEF+ArialMT /FirstChar 32 /LastChar 122 /Widths [{s}] /FontDescriptor 6 0 R >>", .{w});
    defer gpa.free(font);
    const doc = try testPage(gpa,
        \\BT /F2 12 Tf 72 700 Td (Hello) Tj ET
    , "/Font << /F2 5 0 R >>", &.{
        font,
        "<< /Type /FontDescriptor /FontName /ABCDEF+ArialMT /Flags 32 /FontBBox [0 0 1000 1000] /ItalicAngle 0 /Ascent 900 /Descent -200 /CapHeight 700 /StemV 80 /FontFile2 7 0 R >>",
        "<< /Length 4 >>\nstream\njunk\nendstream",
    });
    defer doc.deinit();
    {
        const p = try analyze(gpa, doc, 0);
        defer p.deinit();
        try testing.expect(!fullFont(p, p.units[0].run.?.gs.font.?));
        // Characters the page shows are reused...
        try testing.expect((try setText(p, "l0", "Hole", .{})).fallback == null);
    }
    {
        const p = try reanalyze(doc);
        defer p.deinit();
        try testing.expectEqualStrings("Hole", p.lines[0].text);
        // ...others switch the line to Helvetica.
        const res = try setText(p, "l0", "Help!", .{});
        try testing.expectEqualStrings("Helvetica", res.fallback.?);
        try testing.expectError(error.Refused, setText(p, "l0", "\u{65E5}", .{}));
        try testing.expect(std.mem.indexOf(u8, p.message, "U+65E5") != null);
    }
    const p = try reanalyze(doc);
    defer p.deinit();
    const l = p.lines[0];
    try testing.expectEqualStrings("Help!", l.text);
    try testing.expectEqualStrings("PTHelvetica", l.font);
    try testing.expectEqualStrings("Helvetica", l.base_font);
    try expectNear(72, l.origin[0]);
    // "Hole" took 4 x 0.6 x 12 = 28.8; in Helvetica it is 2.11 x 12.
    const k = 28.8 / ((0.722 + 0.556 + 0.222 + 0.556) * 12);
    try expectNear(k * 100, p.units[l.runs[0]].run.?.gs.th * 100);
}

test "/Contents arrays become one stream; shared streams are not changed" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try testPdf(gpa, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /Contents [5 0 R 6 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>",
        try testStream(a, "q 1 0 0 1 10 10 cm"),
        try testStream(a, "0 0 5 5 re f Q 20 20 5 5 re f"),
    });
    defer doc.deinit();
    {
        const p = try analyze(gpa, doc, 0);
        defer p.deinit();
        try testing.expectEqual(@as(usize, 2), p.objects.len);
        try expectNear(10, p.objects[0].bbox.x0);
        try transform(p, &.{"o0"}, .{ 1, 0, 0, 1, 100, 0 });
    }
    const pd = try doc.pageDict(0);
    try testing.expect((try doc.getObj(pd, "Contents")).? == .stream);
    const p = try reanalyze(doc);
    defer p.deinit();
    try expectNear(110, p.objects[0].bbox.x0);
    try expectNear(20, p.objects[1].bbox.x0);
    // Page 2 still uses stream 5, unchanged.
    const pd2 = try doc.pageDict(1);
    try testing.expectEqual(@as(u32, 5), pd2.get("Contents").?.ref.num);
    try testing.expectEqualStrings("q 1 0 0 1 10 10 cm", try pageContent(doc, 1));
}

test "edits survive saving" {
    const gpa = testing.allocator;
    const doc = try testPage(gpa,
        \\BT /F1 12 Tf 72 700 Td (Hello) Tj ET 10 10 5 5 re f
    , "/Font << " ++ helv ++ " >>", &.{});
    defer doc.deinit();
    {
        const p = try analyze(gpa, doc, 0);
        defer p.deinit();
        _ = try setText(p, "l0", "Bye", .{});
    }
    {
        const p = try reanalyze(doc);
        defer p.deinit();
        try delete(p, &.{"o1"});
    }
    const bytes = try @import("writer.zig").saveToBytes(doc, gpa, .{});
    defer gpa.free(bytes);
    const doc2 = try Document.open(gpa, bytes, .{});
    defer doc2.deinit();
    const p = try analyze(gpa, doc2, 0);
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.objects.len);
    try testing.expectEqualStrings("Bye", p.lines[0].text);
    const t = try text.extractPage(doc2, gpa, 0);
    defer gpa.free(t);
    try testing.expectEqualStrings("Bye\n", t);
}
