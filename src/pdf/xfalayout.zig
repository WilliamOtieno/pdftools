//! XFA form layout (XFA 3.3, "Layout for Growable Objects" and "Layout
//! for Dynamic Forms"): the form merged with its data (xfa.formView) is
//! laid out on the pages of its page set, as an XFA viewer shows it.
//! The result is a tree of boxes per page; xfapages.zig draws them as PDF
//! page content.
//!
//! Laid out:
//!   - positioned content (x, y, anchorType) and the flowed layouts tb,
//!     lr-tb, rl-tb, table (columnWidths, -1 or none for the widest cell),
//!     row and rl-row (colSpan; cells after a colSpan -1 cell are not
//!     shown); growable containers, fields and draws (w or h left out,
//!     minW, maxW, minH, maxH);
//!   - rotate, in quarter turns, on fields, draws, subforms and areas:
//!     turned about the anchor point, taking what they cover turned in
//!     flowed layouts (Box.x, y, w, h); their content in their own frame;
//!   - pages: the page areas of the page set in order (orderedOccurrence,
//!     each used as often as its occur allows, the page set repeating,
//!     blank pages added for the occur minimums of page areas and the page
//!     set), or by pagePosition, oddOrEven and blankOrNotBlank
//!     (simplexPaginated, duplexPaginated: blank pages to give a page the
//!     parity it needs, the last page laid out again on the last or only
//!     page area or a blank last page after it, a blank back for a duplex
//!     form ending on a front); the content areas of each page in order;
//!   - content that does not fit goes to the next content area or page, or
//!     to its overflow target, split where XFA 3.3 allows ("Content
//!     Splitting"): text between lines (orphans and widows), containers
//!     where all their content agrees (split consensus, never in their top
//!     or bottom margin), lr-tb lines and table rows likewise; images,
//!     widgets, geometric figures and turned content are not split; keep
//!     intact contentArea (draws and rows by default) and pageArea; keep
//!     next and previous chains in tb, table and lr-tb layouts;
//!   - breakBefore, breakAfter and the older break element (contentArea,
//!     pageArea, pageOdd, pageEven, target and startNew);
//!   - leaders and trailers: overflow leaders and trailers (inherited from
//!     the subforms around, "" stopping that; counted per subform against
//!     their occur max; room kept for the trailer), bookend leaders and
//!     trailers, and the leader and trailer of a break (the trailer before
//!     the break is carried out, the leader after); targets by id or SOM;
//!   - presence: hidden and inactive take no space, invisible takes space
//!     and is not drawn.
//! A page that breaks leave with nothing on it is dropped (PDF.js drops it
//! too): one subform's breakAfter and the next one's breakBefore would
//! otherwise each start a page, with an empty one between them that the
//! form never asked for. Blank pages for occur minimums and page parity
//! are kept.
//!
//! Text (plain and rich) is laid out by xfatext.zig, measured with the
//! fonts that draw it (xfafont.zig: the PDF's own fonts, else the bundled
//! substitutes), or with the Standard 14 metrics when no font programs
//! are given (Options.fonts). Measurements without a unit are inches
//! (font sizes points).
//!
//! Templates are untrusted: nesting, node count, pages, text and work are
//! all bounded, and every number is clamped to a finite range.
const std = @import("std");
const Allocator = std.mem.Allocator;
const xml = @import("xml.zig");
const xfa = @import("xfa.zig");
const std14 = @import("std14.zig");
const xfatext = @import("xfatext.zig");
const xfafont = @import("xfafont.zig");
const barcode = @import("barcode.zig");

pub const Error = error{ OutOfMemory, TooComplex };

/// Pages laid out at most; the rest of the form is left out (noted).
pub const max_pages = 1000;
/// Containers nested deeper are left out (noted).
const max_depth = 64;
const max_nodes = 200_000;
/// Node layouts per form (each measurement counts).
const max_work = 1 << 22;
/// Bytes of one text block, and lines of it.
pub const max_text = 1 << 16;
const max_lines = 4000;
const max_coord: f64 = 100_000;
const max_columns = 512;
/// Items of a choice list drawn.
const max_items = 1000;
/// Content this much taller than the space left still fits (points).
const fit_tolerance: f64 = 1;
const inf = std.math.inf(f64);

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

// Measurements and simple properties

/// A measurement in points: "1in", "25.4mm", "2.54cm", "72pt", "72000mp";
/// a number without a unit is in inches. Null when absent or malformed.
pub fn measure(s: ?[]const u8) ?f64 {
    return measureIn(s, 72);
}

/// A measurement whose unit-less numbers are `scale` points each.
fn measureIn(s0: ?[]const u8, scale: f64) ?f64 {
    const s = std.mem.trim(u8, s0 orelse return null, " \t\r\n");
    var end: usize = 0;
    if (end < s.len and (s[end] == '-' or s[end] == '+')) end += 1;
    var digits = false;
    while (end < s.len and (std.ascii.isDigit(s[end]) or s[end] == '.')) : (end += 1) {
        if (s[end] != '.') digits = true;
    }
    if (!digits or end > 64) return null;
    const v = std.fmt.parseFloat(f64, s[0..end]) catch return null;
    const unit = std.mem.trim(u8, s[end..], " \t\r\n");
    const k: f64 = if (unit.len == 0) scale else if (eql(unit, "in")) 72 else if (eql(unit, "pt")) 1 else if (eql(unit, "mm")) 72.0 / 25.4 else if (eql(unit, "cm")) 72.0 / 2.54 else if (eql(unit, "mp")) 0.001 else if (eql(unit, "px")) 1 else return null;
    return clampCoord(v * k);
}

fn clampCoord(v: f64) f64 {
    if (std.math.isNan(v)) return 0;
    return std.math.clamp(v, -max_coord, max_coord);
}

fn nonNeg(v: ?f64) ?f64 {
    return if (v) |x| @max(0, x) else null;
}

fn positive(v: ?f64) ?f64 {
    const x = v orelse return null;
    return if (x > 0) x else null;
}

fn parseInt(s: ?[]const u8) ?i64 {
    const v = std.mem.trim(u8, s orelse return null, " \t\r\n");
    return std.fmt.parseInt(i64, v, 10) catch null;
}

pub const Color = [3]f32;
pub const black: Color = .{ 0, 0, 0 };
pub const white: Color = .{ 1, 1, 1 };

/// `<color value="r,g,b"/>`.
fn parseColor(el: ?*const xml.Node, default: Color) Color {
    const c = el orelse return default;
    const v = c.attr("value") orelse return default;
    var it = std.mem.splitScalar(u8, v, ',');
    var out: Color = undefined;
    for (&out) |*o| {
        const part = it.next() orelse return default;
        const n = parseInt(part) orelse 0;
        o.* = @as(f32, @floatFromInt(std.math.clamp(n, 0, 255))) / 255;
    }
    return out;
}

pub const Presence = enum { visible, invisible, hidden, inactive };

fn presenceOf(s: ?[]const u8) Presence {
    const v = s orelse return .visible;
    if (eql(v, "hidden")) return .hidden;
    if (eql(v, "invisible")) return .invisible;
    if (eql(v, "inactive")) return .inactive;
    return .visible;
}

pub const LayoutKind = enum { position, tb, lr_tb, rl_tb, table, row, rl_row };

fn layoutOf(s: ?[]const u8) LayoutKind {
    const v = s orelse return .position;
    const map = [_]struct { []const u8, LayoutKind }{
        .{ "tb", .tb },   .{ "lr-tb", .lr_tb },   .{ "rl-tb", .rl_tb }, .{ "table", .table },
        .{ "row", .row }, .{ "rl-row", .rl_row },
    };
    for (map) |e| if (eql(v, e[0])) return e[1];
    return .position;
}

pub const Anchor = enum { top_left, top_center, top_right, middle_left, middle_center, middle_right, bottom_left, bottom_center, bottom_right };

fn anchorOf(s: ?[]const u8) Anchor {
    const v = s orelse return .top_left;
    const map = [_]struct { []const u8, Anchor }{
        .{ "topCenter", .top_center },       .{ "topRight", .top_right },       .{ "middleLeft", .middle_left },
        .{ "middleCenter", .middle_center }, .{ "middleRight", .middle_right }, .{ "bottomLeft", .bottom_left },
        .{ "bottomCenter", .bottom_center }, .{ "bottomRight", .bottom_right },
    };
    for (map) |e| if (eql(v, e[0])) return e[1];
    return .top_left;
}

/// The top left corner of a box of size w x h whose `anchor` point is at (x, y).
fn anchored(anchor: Anchor, x: f64, y: f64, w: f64, h: f64) [2]f64 {
    const fx: f64 = switch (anchor) {
        .top_left, .middle_left, .bottom_left => 0,
        .top_center, .middle_center, .bottom_center => 0.5,
        .top_right, .middle_right, .bottom_right => 1,
    };
    const fy: f64 = switch (anchor) {
        .top_left, .top_center, .top_right => 0,
        .middle_left, .middle_center, .middle_right => 0.5,
        .bottom_left, .bottom_center, .bottom_right => 1,
    };
    return .{ x - fx * w, y - fy * h };
}

/// A vector (x right, y down) turned counterclockwise on the page by
/// `quarter` quarter turns.
fn turn(quarter: u2, x: f64, y: f64) [2]f64 {
    return switch (quarter) {
        0 => .{ x, y },
        1 => .{ y, -x },
        2 => .{ -x, -y },
        3 => .{ -y, x },
    };
}

/// The top left corner of what a box of unrotated size w x h covers when
/// its `anchor` point is at (x, y) and it is turned `quarter` quarter turns
/// counterclockwise about that point.
fn anchoredTurned(anchor: Anchor, quarter: u2, x: f64, y: f64, w: f64, h: f64) [2]f64 {
    const tl = anchored(anchor, 0, 0, w, h);
    var min_x: f64 = inf;
    var min_y: f64 = inf;
    for ([_][2]f64{ .{ tl[0], tl[1] }, .{ tl[0] + w, tl[1] }, .{ tl[0], tl[1] + h }, .{ tl[0] + w, tl[1] + h } }) |c| {
        const p = turn(quarter, c[0], c[1]);
        min_x = @min(min_x, p[0]);
        min_y = @min(min_y, p[1]);
    }
    return .{ x + min_x, y + min_y };
}

/// Where the unrotated top left corner of a box turned `quarter` quarter
/// turns counterclockwise goes in the w x h rectangle it then covers.
pub fn turnedOrigin(quarter: u2, w: f64, h: f64) [2]f64 {
    return switch (quarter) {
        0 => .{ 0, 0 },
        1 => .{ 0, h },
        2 => .{ w, h },
        3 => .{ w, 0 },
    };
}

pub const Insets = struct {
    t: f64 = 0,
    r: f64 = 0,
    b: f64 = 0,
    l: f64 = 0,

    pub fn horizontal(i: Insets) f64 {
        return i.l + i.r;
    }

    pub fn vertical(i: Insets) f64 {
        return i.t + i.b;
    }
};

/// `<margin topInset=... />`.
fn parseInsets(el: ?*const xml.Node) Insets {
    const m = el orelse return .{};
    const get = struct {
        fn f(n: *const xml.Node, name: []const u8) f64 {
            return std.math.clamp(measure(n.attr(name)) orelse 0, 0, 10_000);
        }
    }.f;
    return .{ .t = get(m, "topInset"), .r = get(m, "rightInset"), .b = get(m, "bottomInset"), .l = get(m, "leftInset") };
}

pub const Keep = enum { none, content_area, page_area };

fn keepOf(s: ?[]const u8) Keep {
    const v = s orelse return .none;
    if (eql(v, "contentArea")) return .content_area;
    if (eql(v, "pageArea")) return .page_area;
    return .none;
}

pub const BreakKind = enum { auto, content_area, page_area };

pub const Break = struct {
    kind: BreakKind = .auto,
    target: ?[]const u8 = null,
    start_new: bool = false,
    /// pageOdd and pageEven: the page the content after the break goes
    /// on (a blank page comes first when the next one has the other parity).
    parity: Parity = .any,
    /// Subforms laid down after moving to the target, and before it.
    leader: ?[]const u8 = null,
    trailer: ?[]const u8 = null,
};

fn breakKindOf(s: ?[]const u8) BreakKind {
    const v = s orelse return .auto;
    if (eql(v, "contentArea")) return .content_area;
    if (eql(v, "pageArea") or eql(v, "pageEven") or eql(v, "pageOdd")) return .page_area;
    return .auto;
}

fn parityOf(s: ?[]const u8) Parity {
    const v = s orelse return .any;
    return if (eql(v, "pageOdd")) .odd else if (eql(v, "pageEven")) .even else .any;
}

fn breakOf(el: *const xml.Node) ?Break {
    const kind = el.attr("targetType");
    const b: Break = .{
        .kind = breakKindOf(kind),
        .target = nonEmpty(el.attr("target")),
        .start_new = eql(el.attr("startNew") orelse "", "1"),
        .parity = parityOf(kind),
        .leader = nonEmpty(el.attr("leader")),
        .trailer = nonEmpty(el.attr("trailer")),
    };
    return if (b.kind == .auto and b.leader == null and b.trailer == null) null else b;
}

// Look: fonts, paragraphs, borders, captions, widgets and draw content

pub const Font = xfatext.Font;

fn lowerContains(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// The Standard 14 font drawn for an XFA typeface (without font programs).
pub fn faceMetrics(face: []const u8, bold: bool, italic: bool) *const std14.Metrics {
    return xfafont.std14For(xfafont.classify(face), bold, italic);
}

/// A `<font>` element: its own attributes, with XFA's defaults (Courier
/// 10pt); its face from `faces`.
fn parseFont(el: *const xml.Node, faces: ?xfatext.FaceFn) Error!Font {
    var f: Font = .{
        .typeface = std.mem.trim(u8, el.attr("typeface") orelse "Courier", " \t\r\n\"'"),
        .bold = eql(el.attr("weight") orelse "", "bold"),
        .italic = eql(el.attr("posture") orelse "", "italic"),
    };
    if (f.typeface.len == 0) f.typeface = "Courier";
    if (measureIn(el.attr("size"), 1)) |s| f.size = if (s > 0) @min(s, 1000) else 10;
    if (el.child("fill")) |fill| f.color = parseColor(fill.child("color"), black);
    const deco = struct {
        fn get(v: ?[]const u8) u2 {
            return @intCast(std.math.clamp(parseInt(v) orelse 0, 0, 2));
        }
    }.get;
    f.underline = deco(el.attr("underline"));
    f.line_through = deco(el.attr("lineThrough"));
    f.overline = deco(el.attr("overline"));
    f.underline_word = eql(el.attr("underlinePeriod") orelse "", "word");
    f.line_through_word = eql(el.attr("lineThroughPeriod") orelse "", "word");
    f.overline_word = eql(el.attr("overlinePeriod") orelse "", "word");
    f.baseline_shift = std.math.clamp(measureIn(el.attr("baselineShift"), 1) orelse 0, -1000, 1000);
    f.letter_spacing = std.math.clamp(xfatext.cssLength(el.attr("letterSpacing") orelse "0", f.size) orelse 0, -100, 1000);
    const scale = struct {
        fn get(v: ?[]const u8) f64 {
            const p = parseInt(v) orelse return 1;
            return if (p <= 0) 1 else @as(f64, @floatFromInt(@min(p, 1000))) / 100;
        }
    }.get;
    f.h_scale = scale(el.attr("fontHorizontalScale"));
    f.v_scale = scale(el.attr("fontVerticalScale"));
    f.kerning = eql(el.attr("kerningMode") orelse "", "pair");
    try xfatext.resolve(&f, faces);
    return f;
}

pub const HAlign = xfatext.HAlign;
pub const VAlign = xfatext.VAlign;
pub const Para = xfatext.Para;

fn parsePara(a: Allocator, el: ?*const xml.Node) Error!Para {
    const p = el orelse return .{};
    const h = p.attr("hAlign") orelse "left";
    const v = p.attr("vAlign") orelse "top";
    const len = struct {
        fn f(n: *const xml.Node, name: []const u8) f64 {
            return std.math.clamp(measureIn(n.attr(name), 1) orelse 0, -10_000, 10_000);
        }
    }.f;
    const aligns = [_]struct { []const u8, HAlign }{
        .{ "center", .center }, .{ "right", .right }, .{ "justify", .justify }, .{ "justifyAll", .justify_all }, .{ "radix", .radix },
    };
    var out: Para = .{
        .v_align = if (eql(v, "middle")) .middle else if (eql(v, "bottom")) .bottom else .top,
        .margin_left = @max(0, len(p, "marginLeft")),
        .margin_right = @max(0, len(p, "marginRight")),
        .space_above = @max(0, len(p, "spaceAbove")),
        .space_below = @max(0, len(p, "spaceBelow")),
        .indent = len(p, "textIndent"),
        .line_height = if (positive(measureIn(p.attr("lineHeight"), 1))) |lh| @min(lh, 1000) else null,
        .radix_offset = len(p, "radixOffset"),
        .tab_default = if (nonNeg(measureIn(p.attr("tabDefault"), 1))) |t| @min(t, 10_000) else null,
    };
    for (aligns) |al| if (eql(h, al[0])) {
        out.h_align = al[1];
    };
    if (p.attr("tabStops")) |ts| out.tab_stops = try xfatext.parseTabStops(a, ts, 10);
    return out;
}

pub const Stroke = enum { solid, dashed, dotted, dash_dot, dash_dot_dot, lowered, raised, etched, embossed };

pub const Edge = struct {
    visible: bool = true,
    thickness: f64 = 0.5,
    color: Color = black,
    stroke: Stroke = .solid,
};

fn parseEdge(el: *const xml.Node) Edge {
    const s = el.attr("stroke") orelse "solid";
    const map = [_]struct { []const u8, Stroke }{
        .{ "dashed", .dashed },   .{ "dotted", .dotted }, .{ "dashDot", .dash_dot }, .{ "dashDotDot", .dash_dot_dot },
        .{ "lowered", .lowered }, .{ "raised", .raised }, .{ "etched", .etched },    .{ "embossed", .embossed },
    };
    var stroke: Stroke = .solid;
    for (map) |e| if (eql(s, e[0])) {
        stroke = e[1];
    };
    return .{
        .visible = presenceOf(el.attr("presence")) == .visible,
        .thickness = std.math.clamp(measure(el.attr("thickness")) orelse 0.5, 0, 1000),
        .color = parseColor(el.child("color"), black),
        .stroke = stroke,
    };
}

pub const Gradient = enum { none, to_right, to_left, to_top, to_bottom, to_edge, to_center };

pub const Hatch = enum { cross_hatch, cross_diagonal, diagonal_left, diagonal_right, horizontal, vertical };

pub const Fill = struct {
    color: Color = white,
    /// The other colour of a gradient, pattern or stipple.
    end: Color = black,
    gradient: Gradient = .none,
    /// Lines of the other colour over the fill colour.
    pattern: ?Hatch = null,
    /// Dots of the other colour over the fill colour, covering this share
    /// of it (0 to 1).
    stipple: ?f64 = null,
};

fn parseFill(el: ?*const xml.Node) ?Fill {
    const f = el orelse return null;
    if (presenceOf(f.attr("presence")) != .visible) return null;
    var out: Fill = .{ .color = parseColor(f.child("color"), white) };
    if (f.child("linear")) |lin| {
        const t = lin.attr("type") orelse "toRight";
        out.gradient = if (eql(t, "toLeft")) .to_left else if (eql(t, "toTop")) .to_top else if (eql(t, "toBottom")) .to_bottom else .to_right;
        out.end = parseColor(lin.child("color"), black);
    } else if (f.child("radial")) |rad| {
        out.gradient = if (eql(rad.attr("type") orelse "toEdge", "toCenter")) .to_center else .to_edge;
        out.end = parseColor(rad.child("color"), black);
    } else if (f.child("pattern")) |pat| {
        const t = pat.attr("type") orelse "crossHatch";
        const kinds = [_]struct { []const u8, Hatch }{
            .{ "crossDiagonal", .cross_diagonal }, .{ "diagonalLeft", .diagonal_left }, .{ "diagonalRight", .diagonal_right },
            .{ "horizontal", .horizontal },        .{ "vertical", .vertical },
        };
        out.pattern = .cross_hatch;
        for (kinds) |k| if (eql(t, k[0])) {
            out.pattern = k[1];
        };
        out.end = parseColor(pat.child("color"), black);
    } else if (f.child("stipple")) |st| {
        const rate = parseInt(st.attr("rate")) orelse 50;
        out.stipple = @as(f64, @floatFromInt(std.math.clamp(rate, 0, 100))) / 100;
        out.end = parseColor(st.child("color"), black);
    }
    return out;
}

pub const Hand = enum { even, left, right };

fn handOf(s: ?[]const u8) Hand {
    const v = s orelse return .even;
    if (eql(v, "left")) return .left;
    if (eql(v, "right")) return .right;
    return .even;
}

/// A border, or a rectangle drawn as a draw's value.
pub const Border = struct {
    /// Top, right, bottom, left.
    edges: [4]Edge = .{ .{}, .{}, .{}, .{} },
    /// Corner radius (round joins); 0 for square corners.
    radius: f64 = 0,
    fill: ?Fill = null,
    hand: Hand = .even,
    /// The border's margin: how far it lies inside the box.
    inset: Insets = .{},
};

/// A `<border>` or `<rectangle>`; null when hidden.
fn parseBorder(el: ?*const xml.Node) ?Border {
    const b = el orelse return null;
    if (presenceOf(b.attr("presence")) != .visible) return null;
    var out: Border = .{ .hand = handOf(b.attr("hand")), .inset = parseInsets(b.child("margin")), .fill = parseFill(b.child("fill")) };
    var n: usize = 0;
    var last: Edge = .{};
    for (b.children.items) |c| {
        if (!c.is(null, "edge")) continue;
        last = parseEdge(c);
        if (n < 4) out.edges[n] = last;
        n += 1;
    }
    // Fewer than four edges: the last one given stands for the others.
    if (n < 4) for (out.edges[n..]) |*e| {
        e.* = last;
    };
    for (b.children.items) |c| {
        if (!c.is(null, "corner")) continue;
        if (eql(c.attr("join") orelse "", "round")) out.radius = std.math.clamp(measure(c.attr("radius")) orelse 0, 0, 10_000);
        break;
    }
    return out;
}

pub const Placement = enum { left, right, top, bottom, inline_ };

pub const Caption = struct {
    /// Plain text (rich text without its styles).
    text: []const u8,
    /// Rich text (exData text/html).
    rich: ?*const xfatext.Rich = null,
    font: Font,
    para: Para,
    margin: Insets,
    placement: Placement,
    /// Width (left, right) or height (top, bottom) set aside; null: the text's.
    reserve: ?f64,
    presence: Presence,
};

pub const Ui = enum { text, check, radio, choice, list, button, signature, image, barcode, password, numeric, date };

pub const Mark = enum { check, circle, cross, diamond, square, star };

pub const Check = struct {
    size: f64 = 10,
    round: bool = false,
    mark: Mark = .check,
};

pub const Line = struct {
    edge: Edge = .{},
    /// slope "/" (bottom left to top right) instead of "\".
    rising: bool = false,
    hand: Hand = .even,
};

pub const Arc = struct {
    edge: Edge = .{},
    fill: ?Fill = null,
    circular: bool = false,
    /// Degrees, counterclockwise from 3 o'clock.
    start: f64 = 0,
    sweep: f64 = 360,
};

pub const Aspect = enum { fit, actual, width, height, none };

pub const Image = struct {
    /// The image's text: base64, or the image bytes themselves
    /// (transferEncoding none).
    data: []const u8,
    aspect: Aspect = .fit,
    /// Where the image is when not in `data`: a data: URI, a file name
    /// (relative to the PDF), or the name of an image the PDF holds.
    href: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    base64: bool = true,
};

/// The image of an image field bound to data (xfa.ViewNode.image_data),
/// in place of its template's; null when the data element is empty.
pub fn fieldImage(a: Allocator, n: *const Node) Error!?Image {
    const v = n.view orelse return null;
    const el = v.image_data orelse return null;
    const aspect: Aspect = if (n.look) |l| switch (l.content) {
        .image => |im| im.aspect,
        else => .fit,
    } else .fit;
    return dataImage(a, el, aspect);
}

/// The image a data element holds (XFA 3.3 "Images" in the data): what
/// its href names (`href=""`: none), else its content, base64 unless
/// xfa:transferEncoding says otherwise. Content that cannot be base64
/// ("logo.png", "file:pic.jpg") names an image as an href does. Null for
/// an empty element.
pub fn dataImage(a: Allocator, el: *const xml.Node, aspect: Aspect) Error!?Image {
    const ct = nonEmpty(el.attrLocal("contentType"));
    if (try xfa.dataImageHref(a, el)) |href| return .{ .data = "", .href = href, .content_type = ct, .aspect = aspect };
    const enc = el.attrLocal("transferEncoding") orelse "base64";
    const data = try el.textContent(a);
    if (std.mem.trim(u8, data, " \t\r\n").len == 0) return null;
    return .{ .data = data, .content_type = ct, .base64 = !eql(enc, "none") and !eql(enc, "cdata"), .aspect = aspect };
}

/// A barcode field: how its value is drawn as bars.
pub const Barcode = struct {
    kind: barcode.Kind,
    opts: barcode.Options = .{},
    /// Narrow bar width (points); null: the type's default.
    module_width: ?f64 = null,
    /// moduleHeight (points): the bars' height of linear and stacked
    /// symbols (null: they grow with the field), PDF417's row height.
    module_height: ?f64 = null,
    text_location: TextLocation = .below,
    /// Deflate the value before encoding it (dataPrep flateCompress).
    compress: bool = false,
};

pub const TextLocation = enum { below, above, below_embedded, above_embedded, none };

pub const Content = union(enum) {
    none,
    text: []const u8,
    rect: Border,
    line: Line,
    arc: Arc,
    image: Image,
};

/// How a field or draw looks, shared by the instances of its element.
pub const Look = struct {
    font: Font = .{},
    para: Para = .{},
    border: ?Border = null,
    caption: ?Caption = null,
    ui: Ui = .text,
    ui_border: ?Border = null,
    ui_margin: Insets = .{},
    multi_line: bool = false,
    check: Check = .{},
    /// The value that turns a check box or radio button on.
    on_value: []const u8 = "1",
    /// A choice list's items (their display texts).
    items: []const []const u8 = &.{},
    /// Draws: what the value draws. Fields: an image value.
    content: Content = .none,
    /// Draws: rich text (exData text/html); content.text holds its text.
    rich: ?*const xfatext.Rich = null,
    /// Comb fields: the cells the value is drawn in (0: not a comb).
    comb: u32 = 0,
    /// The value's maxChars (0: no limit).
    max_chars: u32 = 0,
    barcode: ?Barcode = null,
};

/// Plain text of a `<value>`'s content element: `text` keeps its line
/// breaks, `exData` (XHTML) becomes one line per paragraph.
fn valueText(a: Allocator, v: *const xml.Node) Error![]const u8 {
    if (v.is(null, "exData")) {
        const ct = v.attr("contentType") orelse "";
        if (lowerContains(ct, "html") or lowerContains(ct, "xml") or v.hasElementChildren()) {
            var out: std.ArrayList(u8) = .empty;
            try richText(a, v, &out, 0);
            return std.mem.trim(u8, out.items, " \n");
        }
    }
    const raw = try v.textContent(a);
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, @min(raw.len, max_text));
    var i: usize = 0;
    while (i < raw.len and out.items.len < max_text) : (i += 1) {
        const c = raw[i];
        if (c == '\r') {
            if (i + 1 < raw.len and raw[i + 1] == '\n') continue;
            try out.append(a, '\n');
        } else if (c == 0xE2 and i + 2 < raw.len and raw[i + 1] == 0x80 and (raw[i + 2] == 0xA8 or raw[i + 2] == 0xA9)) {
            // U+2028 and U+2029: line and paragraph separators.
            try out.append(a, '\n');
            i += 2;
        } else try out.append(a, c);
    }
    return out.items;
}

fn isBlock(local: []const u8) bool {
    const blocks = [_][]const u8{ "p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6", "body", "ol", "ul", "tr", "table" };
    for (blocks) |b| if (std.ascii.eqlIgnoreCase(local, b)) return true;
    return false;
}

/// The text of rich text (XHTML): whitespace collapsed, a line per block.
fn richText(a: Allocator, n: *const xml.Node, out: *std.ArrayList(u8), depth: usize) Error!void {
    if (depth > 64) return;
    for (n.children.items) |c| {
        if (out.items.len >= max_text) return;
        switch (c.kind) {
            .text, .cdata => for (c.text) |ch| {
                const space = ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
                if (space) {
                    if (out.items.len > 0 and out.items[out.items.len - 1] != ' ' and out.items[out.items.len - 1] != '\n') try out.append(a, ' ');
                } else try out.append(a, ch);
            },
            .element => {
                const local = c.localName();
                if (std.ascii.eqlIgnoreCase(local, "br")) {
                    try newline(a, out, true);
                } else if (isBlock(local)) {
                    try newline(a, out, false);
                    try richText(a, c, out, depth + 1);
                    try newline(a, out, false);
                } else try richText(a, c, out, depth + 1);
            },
            else => {},
        }
    }
}

fn newline(a: Allocator, out: *std.ArrayList(u8), always: bool) Error!void {
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
    if (always or (out.items.len > 0 and out.items[out.items.len - 1] != '\n')) try out.append(a, '\n');
}

/// The text of a `<caption>` or draw `<value>`.
fn contentText(a: Allocator, value: ?*const xml.Node) Error![]const u8 {
    const v = value orelse return "";
    const c = v.firstElement() orelse return "";
    return valueText(a, c);
}

/// The XHTML of a `<value>` holding rich text (exData text/html).
fn richElement(value: ?*const xml.Node) ?*const xml.Node {
    const v = value orelse return null;
    const c = v.firstElement() orelse return null;
    if (!c.is(null, "exData")) return null;
    const ct = c.attr("contentType") orelse "";
    if (!lowerContains(ct, "html") and !(ct.len == 0 and c.hasElementChildren())) return null;
    return c;
}

fn parseCaption(a: Allocator, el: *const xml.Node, font: Font, ctx: *const Ctx) Error!Caption {
    const p = el.attr("placement") orelse "left";
    const cfont = if (el.child("font")) |f| try parseFont(f, ctx.faces) else font;
    const para = try parsePara(a, el.child("para"));
    return .{
        .text = try contentText(a, el.child("value")),
        .rich = if (richElement(el.child("value"))) |x| try xfatext.parseRich(a, x, cfont, para, ctx.faces, ctx.resolver) else null,
        .font = cfont,
        .para = para,
        .margin = parseInsets(el.child("margin")),
        .placement = if (eql(p, "right")) .right else if (eql(p, "top")) .top else if (eql(p, "bottom")) .bottom else if (eql(p, "inline")) .inline_ else .left,
        .reserve = positive(measure(el.attr("reserve"))),
        .presence = presenceOf(el.attr("presence")),
    };
}

/// What looks are parsed with: the fonts, and the values of the fields
/// rich text shows (xfa:embed).
const Ctx = struct {
    faces: ?xfatext.FaceFn = null,
    resolver: ?xfatext.Resolver = null,
};

fn parseLook(a: Allocator, el: *const xml.Node, radio: bool, ctx: *const Ctx) Error!Look {
    var look: Look = .{};
    const is_draw = el.is(null, "draw");
    if (el.child("font")) |f| {
        look.font = try parseFont(f, ctx.faces);
    } else try xfatext.resolve(&look.font, ctx.faces);
    look.para = try parsePara(a, el.child("para"));
    look.border = parseBorder(el.child("border"));
    if (el.child("caption")) |c| look.caption = try parseCaption(a, c, look.font, ctx);
    look.multi_line = is_draw;
    if (el.child("ui")) |ui| for (ui.children.items) |w| {
        if (w.kind != .element) continue;
        const name = w.localName();
        const map = [_]struct { []const u8, Ui }{
            .{ "textEdit", .text },       .{ "checkButton", .check },   .{ "choiceList", .choice },
            .{ "dateTimeEdit", .date },   .{ "numericEdit", .numeric }, .{ "passwordEdit", .password },
            .{ "signature", .signature }, .{ "button", .button },       .{ "imageEdit", .image },
            .{ "barcode", .barcode },
        };
        const kind = for (map) |e| {
            if (eql(name, e[0])) break e[1];
        } else continue;
        look.ui = kind;
        look.ui_border = parseBorder(w.child("border"));
        look.ui_margin = parseInsets(w.child("margin"));
        if (w.child("comb")) |cb| {
            // numberOfCells 0: as many cells as the value's maxChars.
            look.comb = @intCast(std.math.clamp(parseInt(cb.attr("numberOfCells")) orelse 0, 0, 1000));
            if (look.comb == 0) look.comb = std.math.maxInt(u32);
        }
        if (kind == .barcode) look.barcode = parseBarcode(w);
        if (w.attr("multiLine")) |ml| look.multi_line = eql(ml, "1");
        if (kind == .choice) {
            const open = w.attr("open") orelse "";
            if (eql(open, "always") or eql(open, "multiSelect")) look.ui = .list;
        }
        if (kind == .check) {
            const shape = w.attr("shape") orelse "";
            look.check.round = eql(shape, "round");
            look.check.size = std.math.clamp(measure(w.attr("size")) orelse 10, 0, 1000);
            const mark = w.attr("mark") orelse "default";
            const marks = [_]struct { []const u8, Mark }{
                .{ "check", .check },     .{ "circle", .circle }, .{ "cross", .cross },
                .{ "diamond", .diamond }, .{ "square", .square }, .{ "star", .star },
            };
            look.check.mark = if (look.check.round or radio) .circle else .check;
            for (marks) |m| if (eql(mark, m[0])) {
                look.check.mark = m[1];
            };
            if (radio) look.ui = .radio;
        }
        break;
    };
    if (!is_draw and look.ui == .text and radio) look.ui = .radio;
    // The on value of a check box or radio button: the first item; a
    // choice list's items.
    for (el.children.items) |c| {
        if (!c.is(null, "items") or eql(c.attr("save") orelse "", "1")) continue;
        if (c.firstElement()) |item| look.on_value = std.mem.trim(u8, try item.textContent(a), " \t\r\n");
        var items: std.ArrayList([]const u8) = .empty;
        for (c.children.items) |item| {
            if (item.kind != .element) continue;
            if (items.items.len >= max_items) break;
            try items.append(a, try item.textContent(a));
        }
        look.items = items.items;
        break;
    }
    if (el.child("value")) |v| if (v.firstElement()) |c| {
        const local = c.localName();
        if (parseInt(c.attr("maxChars"))) |mc| look.max_chars = @intCast(std.math.clamp(mc, 0, 1 << 20));
        if (eql(local, "rectangle")) {
            if (is_draw) {
                var r = parseBorder(c) orelse Border{ .edges = @splat(.{ .visible = false }) };
                r.inset = .{};
                look.content = .{ .rect = r };
            }
        } else if (eql(local, "line")) {
            if (is_draw) look.content = .{ .line = .{
                .edge = if (c.child("edge")) |e| parseEdge(e) else .{},
                .rising = eql(c.attr("slope") orelse "", "/"),
                .hand = handOf(c.attr("hand")),
            } };
        } else if (eql(local, "arc")) {
            if (is_draw) look.content = .{ .arc = .{
                .edge = if (c.child("edge")) |e| parseEdge(e) else .{},
                .fill = parseFill(c.child("fill")),
                .circular = eql(c.attr("circular") orelse "", "1"),
                .start = std.math.clamp(measureIn(c.attr("startAngle"), 1) orelse 0, -36_000, 36_000),
                .sweep = std.math.clamp(measureIn(c.attr("sweepAngle"), 1) orelse 360, -36_000, 36_000),
            } };
        } else if (eql(local, "image")) {
            const asp = c.attr("aspect") orelse "fit";
            look.content = .{ .image = .{
                .data = try c.textContent(a),
                .aspect = if (eql(asp, "actual")) .actual else if (eql(asp, "width")) .width else if (eql(asp, "height")) .height else if (eql(asp, "none")) .none else .fit,
                .href = nonEmpty(c.attr("href")),
                .content_type = nonEmpty(c.attr("contentType")),
                .base64 = !eql(c.attr("transferEncoding") orelse "base64", "none"),
            } };
        } else if (is_draw) {
            look.content = .{ .text = try valueText(a, c) };
            if (richElement(v)) |x| look.rich = try xfatext.parseRich(a, x, look.font, look.para, ctx.faces, ctx.resolver);
        }
    };
    if (look.comb == std.math.maxInt(u32)) look.comb = @min(look.max_chars, 1000);
    return look;
}

/// A `<barcode>` widget; null for types not drawn as bars.
fn parseBarcode(w: *const xml.Node) ?Barcode {
    const kind = barcode.kindFromXfa(w.attr("type") orelse "") orelse return null;
    var b: Barcode = .{ .kind = kind };
    const o = &b.opts;
    o.checksum = barcode.checksumFromXfa(w.attr("checksum") orelse "auto");
    const count = struct {
        fn get(v: ?[]const u8, max: i64) ?u32 {
            const n = parseInt(v) orelse return null;
            if (n < 0) return null;
            return @intCast(@min(n, max));
        }
    }.get;
    // XFA's default level is 0 (the encoder's own default for PDF417 is
    // the level ISO 15438 recommends for the data).
    o.ec_level = count(w.attr("errorCorrectionLevel"), 8) orelse switch (kind) {
        .pdf417, .pdf417macro => 0,
        else => null,
    };
    o.data_rows = count(w.attr("dataRowCount"), 1000);
    o.data_columns = count(w.attr("dataColumnCount"), 1000);
    if (count(w.attr("dataLength"), 10_000)) |n| o.data_length = n;
    o.row_column_ratio = ratio(w.attr("rowColumnRatio"));
    if (w.attr("startChar")) |sc| if (sc.len > 0) {
        o.start_char = sc[0];
    };
    if (w.attr("endChar")) |ec| if (ec.len > 0) {
        o.end_char = ec[0];
    };
    o.truncate = eql(w.attr("truncate") orelse "", "1");
    o.print_check_digit = eql(w.attr("printCheckDigit") orelse "", "1");
    if (ratio(w.attr("wideNarrowRatio"))) |r| o.wide_ratio = r;
    o.ups_mode = barcode.upsModeFromXfa(w.attr("upsMode") orelse "");
    b.module_width = positive(measureIn(w.attr("moduleWidth"), 1));
    b.module_height = positive(measureIn(w.attr("moduleHeight"), 1));
    const loc = w.attr("textLocation") orelse "below";
    const locs = [_]struct { []const u8, TextLocation }{
        .{ "above", .above }, .{ "belowEmbedded", .below_embedded }, .{ "aboveEmbedded", .above_embedded }, .{ "none", .none },
    };
    for (locs) |l| if (eql(loc, l[0])) {
        b.text_location = l[1];
    };
    b.compress = eql(w.attr("dataPrep") orelse "", "flateCompress");
    return b;
}

/// "3:1" (or "3") as 3.
fn ratio(s0: ?[]const u8) ?f64 {
    const s = std.mem.trim(u8, s0 orelse return null, " \t\r\n");
    if (s.len == 0 or s.len > 32) return null;
    const colon = std.mem.indexOfScalar(u8, s, ':');
    const num = std.fmt.parseFloat(f64, s[0 .. colon orelse s.len]) catch return null;
    const den = if (colon) |c| std.fmt.parseFloat(f64, s[c + 1 ..]) catch return null else 1;
    if (!std.math.isFinite(num) or !std.math.isFinite(den) or den <= 0 or num <= 0) return null;
    return std.math.clamp(num / den, 0.01, 100);
}

// The layout tree

pub const Kind = enum { subform, area, excl_group, field, draw, page_area };

/// A container, field or draw of the form, as laid out.
pub const Node = struct {
    kind: Kind,
    el: *const xml.Node,
    /// Containers and fields: the form node (null for draws).
    view: ?*const xfa.ViewNode = null,
    children: []const *Node = &.{},
    name: ?[]const u8 = null,
    presence: Presence = .visible,
    x: f64 = 0,
    y: f64 = 0,
    w: ?f64 = null,
    h: ?f64 = null,
    min_w: f64 = 0,
    max_w: ?f64 = null,
    min_h: f64 = 0,
    max_h: ?f64 = null,
    anchor: Anchor = .top_left,
    layout: LayoutKind = .position,
    margin: Insets = .{},
    /// Columns taken in a row; -1 for the rest.
    col_span: i32 = 1,
    /// A table's column widths; negative for "as wide as the widest cell".
    columns: []const f64 = &.{},
    keep_intact: Keep = .none,
    /// keep intact was given (else it depends on where the node is).
    intact_set: bool = false,
    keep_next: Keep = .none,
    keep_previous: Keep = .none,
    before: ?Break = null,
    after: ?Break = null,
    overflow: ?[]const u8 = null,
    /// The overflow leader and trailer: target lists ("" stops the
    /// parent's from being inherited), null when not given.
    overflow_leader: ?[]const u8 = null,
    overflow_trailer: ?[]const u8 = null,
    /// Quarter turns counterclockwise (rotate="90" is 1).
    rotate: u2 = 0,
    /// Lines of a paragraph that stay together at a split, at the
    /// bottom (orphans) and at the top (widows).
    orphans: u16 = 1,
    widows: u16 = 1,
    /// A leader or trailer laid down by the layout, not a node of the form.
    added: bool = false,
    /// Containers: the border.
    border: ?*const Border = null,
    /// Fields and draws.
    look: ?*const Look = null,
    /// Rich text a field's value or a draw shows.
    rich: ?*const xfatext.Rich = null,

    pub fn takesSpace(n: *const Node) bool {
        return n.presence == .visible or n.presence == .invisible;
    }

    /// The node shows some text.
    pub fn hasText(n: *const Node) bool {
        if (n.rich) |r| return !r.isEmpty();
        return n.text().len > 0;
    }

    /// Whether the node may split over content areas when its parent
    /// lays it out with `parent` layout (XFA 3.3 "Content Splitting":
    /// keep intact, whose default depends on what the node is).
    pub fn intact(n: *const Node, parent: LayoutKind) Keep {
        if (n.intact_set) return n.keep_intact;
        return switch (n.kind) {
            .draw => .content_area,
            .field => .none,
            else => if (n.layout == .row or n.layout == .rl_row or parent == .position) .content_area else .none,
        };
    }

    /// The value shown: a field's display text, a draw's text.
    pub fn text(n: *const Node) []const u8 {
        if (n.view) |v| return if (v.display.len > 0) v.display else v.value;
        if (n.look) |l| if (l.content == .text) return l.content.text;
        return "";
    }

    /// A choice list's items: as scripts left them, or the template's.
    pub fn items(n: *const Node) []const []const u8 {
        if (n.view) |v| if (v.items) |it| return it;
        return if (n.look) |l| l.items else &.{};
    }

    /// A check box or radio button that is on.
    pub fn isOn(n: *const Node) bool {
        const v = n.view orelse return false;
        const l = n.look orelse return false;
        return v.value.len > 0 and eql(v.value, l.on_value);
    }
};

const Builder = struct {
    a: Allocator,
    notes: *std.ArrayList([]const u8),
    count: usize = 0,
    /// The form laid out (its memory limit).
    form_view: ?xfa.View = null,
    looks: std.AutoHashMapUnmanaged(*const xml.Node, *const Look) = .empty,
    deep: bool = false,
    /// The template (prototypes applied): where leaders and trailers are.
    template: ?*const xml.Node = null,
    ids: ?std.StringHashMapUnmanaged(*const xml.Node) = null,
    /// Leader and trailer subforms, by template element (null while built).
    added: std.AutoHashMapUnmanaged(*const xml.Node, ?*Node) = .empty,
    /// What each target names, from where.
    targets: std.AutoHashMapUnmanaged(TargetKey, ?*const xml.Node) = .empty,
    /// The child each SOM name names under each element (somChild),
    /// and the elements those lookups looked at (max_target_scan).
    som_children: std.HashMapUnmanaged(SomKey, ?*const xml.Node, SomKey.Context, std.hash_map.default_max_load_percentage) = .empty,
    scanned: usize = 0,
    bad_target: bool = false,
    faces: ?xfatext.FaceFn = null,
    embeds: ?*Embeds = null,

    const TargetKey = struct { from: *const xml.Node, spec: usize, len: usize };

    const SomKey = struct {
        el: *const xml.Node,
        seg: []const u8,

        const Context = struct {
            pub fn hash(_: Context, k: SomKey) u64 {
                var h = std.hash.Wyhash.init(@intFromPtr(k.el));
                h.update(k.seg);
                return h.final();
            }
            pub fn eql(_: Context, x: SomKey, y: SomKey) bool {
                return x.el == y.el and std.mem.eql(u8, x.seg, y.seg);
            }
        };
    };

    /// somChild, once for each element and name: the leaders of many
    /// siblings look the same names up among the same ancestors' children.
    fn somChildOf(b: *Builder, el: *const xml.Node, seg: []const u8) Error!?*const xml.Node {
        const key: SomKey = .{ .el = el, .seg = seg };
        if (b.som_children.get(key)) |hit| return hit;
        const hit = try somChild(el, seg, 0, &b.scanned);
        try b.som_children.put(b.a, key, hit);
        return hit;
    }

    /// How looks in `scope` (a field, or the container of a draw) are parsed.
    fn ctx(b: *Builder, scope: *const xfa.ViewNode) Error!Ctx {
        var c: Ctx = .{ .faces = b.faces };
        if (b.embeds) |e| {
            const sc = try b.a.create(Embeds.Scope);
            sc.* = .{ .embeds = e, .scope = scope.som };
            c.resolver = .{ .ctx = sc, .resolve = Embeds.resolve };
        }
        return c;
    }

    /// One more node: against max_nodes, and the form's memory.
    fn counted(b: *Builder) Error!void {
        b.count += 1;
        if (b.count > max_nodes) return error.TooComplex;
        if (b.count % 256 == 0) if (b.form_view) |v| if (v.tooLarge()) return error.TooComplex;
    }

    fn newNode(b: *Builder, n: Node) Error!*Node {
        try b.counted();
        const p = try b.a.create(Node);
        p.* = n;
        try props(b.a, p);
        return p;
    }

    fn look(b: *Builder, el: *const xml.Node, radio: bool, scope: *const xfa.ViewNode) Error!*const Look {
        if (b.looks.get(el)) |l| return l;
        const c = try b.ctx(scope);
        const l = try b.a.create(Look);
        l.* = try parseLook(b.a, el, radio, &c);
        // Rich text showing other fields' values is the instance's own.
        const embeds = (if (l.rich) |r| r.embeds else false) or (if (l.caption) |cap| (if (cap.rich) |r| r.embeds else false) else false);
        if (!embeds) try b.looks.put(b.a, el, l);
        return l;
    }

    fn view(b: *Builder, v: *const xfa.ViewNode, depth: usize, radio: bool) Error!*Node {
        const kind: Kind = switch (v.kind) {
            .area => .area,
            .excl_group => .excl_group,
            .field => .field,
            .page_area => .page_area,
            else => .subform,
        };
        // What scripts (or the saved form state) changed takes the place
        // of what the template has.
        const el = try withProps(b.a, v.el, v.props);
        const n = try b.newNode(.{ .kind = kind, .el = el, .view = v });
        if (v.presence) |p| n.presence = presenceOf(p);
        if (kind == .field) {
            const lk = try b.look(el, radio, v);
            n.look = lk;
            if (v.rich) |x| {
                const c = try b.ctx(v);
                n.rich = try xfatext.parseRich(b.a, x, lk.font, lk.para, c.faces, c.resolver);
            }
        } else {
            n.children = try b.children(v, depth + 1);
            if (kind == .subform) n.children = try b.bookends(el, n.children, depth);
            if (parseBorder(el.child("border"))) |bd| {
                const p = try b.a.create(Border);
                p.* = bd;
                n.border = p;
            }
        }
        return n;
    }

    /// The children of a container in template order: its draws, and the
    /// instances of its containers and fields (subform sets flattened),
    /// with the leaders and trailers of their breaks.
    fn children(b: *Builder, v: *const xfa.ViewNode, depth: usize) Error![]const *Node {
        if (depth > max_depth) {
            if (!b.deep) try b.notes.append(b.a, "the form nests too deeply: its innermost content is left out");
            b.deep = true;
            return &.{};
        }
        var out: std.ArrayList(*Node) = .empty;
        const kids = v.children;
        const radio = v.kind == .excl_group;
        var vi: usize = 0;
        for (v.el.children.items) |c| {
            if (c.kind != .element) continue;
            const local = c.localName();
            if (eql(local, "draw")) {
                const n = try b.newNode(.{ .kind = .draw, .el = c });
                n.look = try b.look(c, false, v);
                n.rich = n.look.?.rich;
                try out.append(b.a, n);
                continue;
            }
            while (vi < kids.len and kids[vi].el == c) : (vi += 1) try b.add(&out, kids[vi], depth, radio);
        }
        // Instances met out of template order.
        while (vi < kids.len) : (vi += 1) try b.add(&out, kids[vi], depth, radio);
        return b.breakLeaders(out.items, depth);
    }

    fn add(b: *Builder, out: *std.ArrayList(*Node), v: *const xfa.ViewNode, depth: usize, radio: bool) Error!void {
        switch (v.kind) {
            .page_set => {}, // laid out as the pages
            .subform_set => {
                // A subform set is not laid out itself: its breaks go to
                // its first and last child, its bookends around them.
                var kids = try b.children(v, depth + 1);
                if (kids.len > 0) {
                    const set: Node = blk: {
                        var s: Node = .{ .kind = .subform, .el = v.el };
                        try props(b.a, &s);
                        break :blk s;
                    };
                    if (set.before) |bk| if (kids[0].before == null) {
                        kids[0].before = bk;
                    };
                    if (set.after) |bk| if (kids[kids.len - 1].after == null) {
                        kids[kids.len - 1].after = bk;
                    };
                    kids = try b.bookends(v.el, kids, depth);
                }
                try out.appendSlice(b.a, kids);
            },
            else => try out.append(b.a, try b.view(v, depth, radio)),
        }
    }

    // Leaders and trailers (XFA 3.3 "Leaders and Trailers")

    /// `kids` with a subform's bookend leader first and trailer last.
    fn bookends(b: *Builder, el: *const xml.Node, kids: []const *Node, depth: usize) Error![]const *Node {
        var leader: ?[]const u8 = null;
        var trailer: ?[]const u8 = null;
        if (el.child("bookend")) |be| {
            leader = be.attr("leader");
            trailer = be.attr("trailer");
        } else if (el.child("break")) |br| {
            leader = br.attr("bookendLeader");
            trailer = br.attr("bookendTrailer");
        }
        const lead = try b.addedFrom(leader, el, depth);
        const trail = try b.addedFrom(trailer, el, depth);
        if (lead == null and trail == null) return kids;
        var out: std.ArrayList(*Node) = .empty;
        if (lead) |l| try out.append(b.a, l);
        try out.appendSlice(b.a, kids);
        if (trail) |t| try out.append(b.a, t);
        return out.items;
    }

    /// The children with the leader and trailer of each break: a break's
    /// trailer goes down before moving to its target, its leader after.
    fn breakLeaders(b: *Builder, kids: []const *Node, depth: usize) Error![]const *Node {
        var any = false;
        for (kids) |c| {
            if (c.before) |bk| if (bk.leader != null or bk.trailer != null) {
                any = true;
            };
            if (c.after) |bk| if (bk.leader != null or bk.trailer != null) {
                any = true;
            };
        }
        if (!any) return kids;
        var out: std.ArrayList(*Node) = .empty;
        for (kids) |c| {
            var before = c.before;
            var after = c.after;
            if (before) |bk| if (bk.leader != null or bk.trailer != null) {
                const t = try b.addedCopy(bk.trailer, c.el, depth);
                const l = try b.addedCopy(bk.leader, c.el, depth);
                var moved = bk;
                moved.leader = null;
                moved.trailer = null;
                if (t) |tn| try out.append(b.a, tn);
                if (l) |ln| {
                    // The break goes before the leader.
                    ln.before = if (moved.kind == .auto) null else moved;
                    before = null;
                    try out.append(b.a, ln);
                } else before = if (moved.kind == .auto) null else moved;
            };
            var trail_after: ?*Node = null;
            var lead_after: ?*Node = null;
            if (after) |bk| if (bk.leader != null or bk.trailer != null) {
                trail_after = try b.addedCopy(bk.trailer, c.el, depth);
                lead_after = try b.addedCopy(bk.leader, c.el, depth);
                var moved = bk;
                moved.leader = null;
                moved.trailer = null;
                after = if (moved.kind == .auto) null else moved;
                // The break goes after the trailer.
                if (trail_after) |tn| {
                    tn.after = after;
                    after = null;
                }
            };
            c.before = before;
            c.after = after;
            try out.append(b.a, c);
            if (trail_after) |tn| try out.append(b.a, tn);
            if (lead_after) |ln| try out.append(b.a, ln);
        }
        return out.items;
    }

    /// A node of its own for the first subform of a target list, laid out
    /// from the template (it may take a break).
    fn addedCopy(b: *Builder, list: ?[]const u8, from: *const xml.Node, depth: usize) Error!?*Node {
        const n = (try b.addedFrom(list, from, depth)) orelse return null;
        try b.counted();
        const p = try b.a.create(Node);
        p.* = n.*;
        return p;
    }

    /// The subform the first target of a list names that can be found.
    fn addedFrom(b: *Builder, list: ?[]const u8, from: *const xml.Node, depth: usize) Error!?*Node {
        var it = std.mem.tokenizeScalar(u8, list orelse return null, ' ');
        while (it.next()) |spec| if (try b.addedSubform(spec, from, depth)) |n| return n;
        return null;
    }

    /// A leader or trailer: the subform `spec` names, laid out from the
    /// template as it is (fields with their default values).
    fn addedSubform(b: *Builder, spec: []const u8, from: *const xml.Node, depth: usize) Error!?*Node {
        const el = (try b.findTarget(spec, from)) orelse {
            if (!b.bad_target) try b.notes.append(b.a, "a leader or trailer the form names is not one of its subforms: it is left out");
            b.bad_target = true;
            return null;
        };
        if (b.added.get(el)) |n| return n;
        if (depth > max_depth) return null;
        // While it is being built: a leader of itself is left out.
        try b.added.put(b.a, el, null);
        const v = try b.synth(el, 0);
        const n = try b.view(v, depth + 1, false);
        n.added = true;
        try b.added.put(b.a, el, n);
        return n;
    }

    /// A form node for a template element not merged with data: its
    /// containers and fields, a field with its default value.
    fn synth(b: *Builder, el: *const xml.Node, depth: usize) Error!*xfa.ViewNode {
        const v = try b.a.create(xfa.ViewNode);
        const local = el.localName();
        const kind: xfa.Kind = if (eql(local, "field")) .field else if (eql(local, "exclGroup")) .excl_group else if (eql(local, "area")) .area else if (eql(local, "subformSet")) .subform_set else .subform;
        v.* = .{ .el = el, .kind = kind, .som = el.attr("name") orelse "" };
        if (kind == .field) {
            if (el.child("value")) |val| if (val.firstElement()) |c| {
                v.value = try valueText(b.a, c);
                v.display = v.value;
            };
            return v;
        }
        if (depth >= max_depth) return v;
        var kids: std.ArrayList(*xfa.ViewNode) = .empty;
        for (el.children.items) |c| {
            if (c.kind != .element) continue;
            const cl = c.localName();
            if (eql(cl, "subform") or eql(cl, "subformSet") or eql(cl, "area") or eql(cl, "exclGroup") or eql(cl, "field")) {
                try b.counted();
                try kids.append(b.a, try b.synth(c, depth + 1));
            }
        }
        v.children = kids.items;
        return v;
    }

    /// The subform a target names: "#id", or a SOM expression
    /// ("Header", "Table.Header[0]", "$template.form1.#subform[2]") looked
    /// up from `from` and its ancestors.
    fn findTarget(b: *Builder, spec0: []const u8, from: *const xml.Node) Error!?*const xml.Node {
        const key: TargetKey = .{ .from = from, .spec = @intFromPtr(spec0.ptr), .len = spec0.len };
        if (b.targets.get(key)) |hit| return hit;
        const el = try b.resolveTarget(spec0, from);
        try b.targets.put(b.a, key, el);
        return el;
    }

    fn resolveTarget(b: *Builder, spec0: []const u8, from: *const xml.Node) Error!?*const xml.Node {
        const spec = std.mem.trim(u8, spec0, " \t\r\n");
        if (spec.len == 0 or spec.len > 1024) return null;
        if (spec[0] == '#') {
            const el = (try b.idIndex()).get(spec[1..]) orelse return null;
            return if (el.is(null, "subform")) el else null;
        }
        var segs = std.mem.splitScalar(u8, spec, '.');
        var cur: ?*const xml.Node = null;
        var seg = segs.next() orelse return null;
        if (eql(seg, "xfa")) seg = segs.next() orelse return null;
        if (eql(seg, "$template") or eql(seg, "template")) {
            cur = b.template orelse return null;
            seg = segs.next() orelse return null;
        } else if (seg.len > 0 and seg[0] == '$') return null;
        if (cur == null) {
            // The first name: on the element, or under it or an ancestor.
            var up: ?*const xml.Node = from;
            var steps: usize = 0;
            while (up) |u| : (up = u.parent) {
                steps += 1;
                if (steps > max_depth * 4) return null;
                if (try b.somChildOf(u, seg)) |c| {
                    cur = c;
                    break;
                }
                if (steps > 1 and somMatch(u, seg)) {
                    cur = u;
                    break;
                }
                if (u.is(null, "template")) break;
            }
        } else cur = try b.somChildOf(cur.?, seg);
        while (segs.next()) |s| cur = try b.somChildOf(cur orelse return null, s);
        const el = cur orelse return null;
        return if (el.is(null, "subform")) el else null;
    }

    fn idIndex(b: *Builder) Error!*const std.StringHashMapUnmanaged(*const xml.Node) {
        if (b.ids == null) {
            b.ids = .empty;
            if (b.template) |t| {
                var seen: usize = 0;
                try indexIds(b.a, &b.ids.?, t, 0, &seen);
            }
        }
        return &b.ids.?;
    }
};

fn indexIds(a: Allocator, map: *std.StringHashMapUnmanaged(*const xml.Node), el: *const xml.Node, depth: usize, seen: *usize) Error!void {
    if (depth > max_depth * 4) return;
    for (el.children.items) |c| {
        if (c.kind != .element) continue;
        seen.* += 1;
        if (seen.* > max_nodes) return;
        if (c.attr("id")) |id| if (id.len > 0 and !map.contains(id)) try map.put(a, id, c);
        try indexIds(a, map, c, depth + 1, seen);
    }
}

/// Whether an element is the one a SOM name ("Name", "Name[1]", "#class") names.
fn somMatch(el: *const xml.Node, seg: []const u8) bool {
    const name = somName(seg);
    if (name.len > 0 and name[0] == '#') return eql(el.localName(), name[1..]);
    return if (el.attr("name")) |n| eql(n, name) else false;
}

fn somName(seg: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, seg, '[')) |i| seg[0..i] else seg;
}

/// Elements the target lookups of one layout may look at.
const max_target_scan = 1 << 24;

/// The child a SOM name names: by its name (or class), the index-th one,
/// looking through nameless subforms, subform sets, areas and protos.
/// The children looked at count in `scanned` (max_target_scan).
fn somChild(el: *const xml.Node, seg: []const u8, depth: usize, scanned: *usize) Error!?*const xml.Node {
    if (depth > 8) return null;
    scanned.* +|= el.children.items.len + 1;
    if (scanned.* > max_target_scan) return error.TooComplex;
    var want: usize = 0;
    if (std.mem.indexOfScalar(u8, seg, '[')) |i| {
        const close = std.mem.indexOfScalarPos(u8, seg, i, ']') orelse seg.len;
        want = std.fmt.parseInt(usize, std.mem.trim(u8, seg[i + 1 .. close], " "), 10) catch 0;
    }
    var n: usize = 0;
    for (el.children.items) |c| {
        if (c.kind != .element or !somMatch(c, seg)) continue;
        if (n == want) return c;
        n += 1;
    }
    for (el.children.items) |c| {
        if (c.kind != .element) continue;
        const local = c.localName();
        const nameless = c.attr("name") == null or eql(local, "proto");
        if (nameless and (eql(local, "subform") or eql(local, "subformSet") or eql(local, "area") or eql(local, "proto")))
            if (try somChild(c, seg, depth + 1, scanned)) |hit| return hit;
    }
    return null;
}

/// Elements whose "value" property is their text.
fn isContentElement(local: []const u8) bool {
    const names = [_][]const u8{ "text", "exData", "integer", "decimal", "float", "date", "time", "dateTime", "boolean" };
    for (names) |c| if (eql(local, c)) return true;
    return false;
}

fn cloneElement(a: Allocator, n: *const xml.Node) Error!*xml.Node {
    const c = try a.create(xml.Node);
    c.* = n.*;
    c.raw = null;
    c.attrs = .empty;
    try c.attrs.appendSlice(a, n.attrs.items);
    c.children = .empty;
    try c.children.appendSlice(a, n.children.items);
    return c;
}

/// A template element with presentation properties set (ViewNode.props:
/// paths such as "border.fill.color.value", "caption.value.text.value",
/// "font.typeface" or "w") in place of the template's; elements the path
/// names that are missing are added. The template is not changed: what
/// a path passes through is copied.
pub fn withProps(a: Allocator, el: *const xml.Node, set: []const [2][]const u8) Error!*const xml.Node {
    if (set.len == 0) return el;
    const root = try cloneElement(a, el);
    for (set[0..@min(set.len, 256)]) |p| try applyProp(a, root, p[0], p[1]);
    return root;
}

fn applyProp(a: Allocator, root: *xml.Node, path: []const u8, value: []const u8) Error!void {
    if (path.len == 0 or path.len > 512) return;
    var segs: [16][]const u8 = undefined;
    var n_segs: usize = 0;
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |seg| {
        if (seg.len == 0 or n_segs == segs.len) return;
        segs[n_segs] = seg;
        n_segs += 1;
    }
    var nodes: std.ArrayList(*xml.Node) = .empty;
    try nodes.append(a, root);
    for (segs[0 .. n_segs - 1]) |seg| {
        var next: std.ArrayList(*xml.Node) = .empty;
        for (nodes.items) |n| {
            var found = false;
            for (n.children.items) |*cp| {
                if (!cp.*.is(null, seg)) continue;
                const c = try cloneElement(a, cp.*);
                c.parent = n;
                cp.* = c;
                try next.append(a, c);
                found = true;
            }
            if (found) continue;
            // A value holds one content element: a new one replaces the old.
            if (isContentElement(seg)) {
                var keep: std.ArrayList(*xml.Node) = .empty;
                for (n.children.items) |c| if (c.kind != .element or !isContentElement(c.localName())) try keep.append(a, c);
                n.children = keep;
            }
            const c = try a.create(xml.Node);
            c.* = .{ .kind = .element, .parent = n, .name = seg, .ns = n.ns };
            try n.children.append(a, c);
            try next.append(a, c);
        }
        if (next.items.len > 64) return;
        nodes = next;
    }
    const last = segs[n_segs - 1];
    for (nodes.items) |n| {
        if (eql(last, "value") and isContentElement(n.localName())) {
            const t = try a.create(xml.Node);
            t.* = .{ .kind = .text, .parent = n, .text = value };
            n.children = .empty;
            try n.children.append(a, t);
        } else {
            try n.attrs.append(a, .{ .name = last, .value = value });
            // The last one given wins: drop an earlier one of the name.
            var i: usize = 0;
            while (i + 1 < n.attrs.items.len) {
                if (eql(n.attrs.items[i].name, last)) _ = n.attrs.orderedRemove(i) else i += 1;
            }
        }
    }
}

/// Geometry, layout, margin, keep and break properties of a node's element.
fn props(a: Allocator, n: *Node) Error!void {
    const el = n.el;
    n.name = nonEmpty(el.attr("name"));
    n.presence = presenceOf(el.attr("presence"));
    n.x = measure(el.attr("x")) orelse 0;
    n.y = measure(el.attr("y")) orelse 0;
    n.w = nonNeg(measure(el.attr("w")));
    n.h = nonNeg(measure(el.attr("h")));
    n.min_w = @max(0, measure(el.attr("minW")) orelse 0);
    n.max_w = positive(measure(el.attr("maxW")));
    n.min_h = @max(0, measure(el.attr("minH")) orelse 0);
    n.max_h = positive(measure(el.attr("maxH")));
    n.anchor = anchorOf(el.attr("anchorType"));
    n.layout = layoutOf(el.attr("layout"));
    if (parseInt(el.attr("rotate"))) |deg| if (@mod(deg, 90) == 0) {
        n.rotate = @intCast(@mod(@divTrunc(@mod(deg, 360), 90), 4));
    };
    if (parseInt(el.attr("colSpan"))) |cs| n.col_span = if (cs < 0) -1 else @intCast(std.math.clamp(cs, 1, max_columns));
    if (el.attr("columnWidths")) |cw| {
        var cols: std.ArrayList(f64) = .empty;
        var it = std.mem.tokenizeAny(u8, cw, " \t\r\n");
        while (it.next()) |tok| {
            if (cols.items.len >= max_columns) break;
            const v = measure(tok) orelse 0;
            try cols.append(a, if (v < 0) -1 else v);
        }
        n.columns = cols.items;
    }
    var before_set = false;
    var after_set = false;
    for (el.children.items) |c| {
        if (c.kind != .element) continue;
        const local = c.localName();
        if (eql(local, "margin")) {
            n.margin = parseInsets(c);
        } else if (eql(local, "keep")) {
            n.keep_intact = keepOf(c.attr("intact"));
            n.intact_set = c.attr("intact") != null;
            n.keep_next = keepOf(c.attr("next"));
            n.keep_previous = keepOf(c.attr("previous"));
        } else if (eql(local, "para")) {
            // 0 means 1.
            if (parseInt(c.attr("orphans"))) |v| n.orphans = @intCast(std.math.clamp(v, 1, 1000));
            if (parseInt(c.attr("widows"))) |v| n.widows = @intCast(std.math.clamp(v, 1, 1000));
        } else if (eql(local, "breakBefore")) {
            if (!before_set) n.before = breakOf(c);
            before_set = true;
        } else if (eql(local, "breakAfter")) {
            if (!after_set) n.after = breakOf(c);
            after_set = true;
        } else if (eql(local, "break")) {
            // The XFA 2.x form of breakBefore, breakAfter and overflow.
            const start_new = eql(c.attr("startNew") orelse "", "1");
            const bk = breakKindOf(c.attr("before"));
            if (!before_set and bk != .auto) n.before = .{ .kind = bk, .target = nonEmpty(c.attr("beforeTarget")), .start_new = start_new };
            const ak = breakKindOf(c.attr("after"));
            if (!after_set and ak != .auto) n.after = .{ .kind = ak, .target = nonEmpty(c.attr("afterTarget")), .start_new = start_new, .parity = parityOf(c.attr("after")) };
            if (!before_set and bk != .auto) n.before.?.parity = parityOf(c.attr("before"));
            if (n.overflow == null) n.overflow = nonEmpty(c.attr("overflowTarget"));
            if (n.overflow_leader == null) n.overflow_leader = c.attr("overflowLeader");
            if (n.overflow_trailer == null) n.overflow_trailer = c.attr("overflowTrailer");
        } else if (eql(local, "overflow")) {
            n.overflow = nonEmpty(c.attr("target"));
            n.overflow_leader = c.attr("leader");
            n.overflow_trailer = c.attr("trailer");
        }
    }
}

// Text: measured through these few functions (laid out by xfatext.zig).

pub const TextLine = xfatext.Line;
pub const TextBlock = xfatext.Block;

/// Lay out `text` (UTF-8) in one font in lines no wider than `wrap_w`
/// (null: one line per paragraph). Lines break at spaces, or inside words
/// too long for a line.
pub fn layoutText(a: Allocator, font: Font, para: Para, text: []const u8, wrap_w: ?f64) Error!TextBlock {
    const f = try a.create(Font);
    f.* = font;
    return xfatext.layout(a, try xfatext.plain(a, f, para, text), wrap_w);
}

/// A caption's text laid out.
pub fn captionText(a: Allocator, cap: *const Caption, wrap_w: ?f64) Error!TextBlock {
    if (cap.rich) |r| return xfatext.layout(a, r, wrap_w);
    return layoutText(a, cap.font, cap.para, cap.text, wrap_w);
}

/// A field's value (as `shown`) or a draw's text laid out: rich text
/// when it has some.
pub fn nodeText(a: Allocator, n: *const Node, shown: []const u8, wrap_w: ?f64) Error!TextBlock {
    if (n.rich) |r| return xfatext.layout(a, r, wrap_w);
    const look = n.look orelse return .{};
    return layoutText(a, look.font, look.para, shown, wrap_w);
}

/// Values of the form's fields, for rich text that shows them (xfa:embed).
/// The fields are indexed once (by the last step of their path, and by
/// id); each reference is looked up once from each scope, and the lookups
/// count against max_embed_work: a value with thousands of references
/// shown by thousands of fields is refused rather than taking minutes.
pub const Embeds = struct {
    a: Allocator,
    root: *const xfa.ViewNode,
    /// Fields and exclusion groups by SOM path without "[0]" (made when
    /// first needed), in document order.
    entries: ?[]const Entry = null,
    /// The entries whose path ends in each step, in order.
    by_last: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    /// The first entry of each id, and the first without one.
    by_id: std.StringHashMapUnmanaged(u32) = .empty,
    no_id: ?u32 = null,
    /// What each SOM reference named from each scope.
    found: std.HashMapUnmanaged([2][]const u8, ?*const xfa.ViewNode, PairContext, std.hash_map.default_max_load_percentage) = .empty,
    /// Lookups, and the entries looked at (max_embed_work).
    work: usize = 0,

    const Entry = struct { path: []const u8, node: *const xfa.ViewNode };

    /// Where references are looked up from: a field, or the container of
    /// a draw.
    pub const Scope = struct {
        embeds: *Embeds,
        scope: []const u8,
    };

    const PairContext = struct {
        pub fn hash(_: PairContext, k: [2][]const u8) u64 {
            var h = std.hash.Wyhash.init(k[0].len);
            h.update(k[0]);
            h.update(k[1]);
            return h.final();
        }
        pub fn eql(_: PairContext, x: [2][]const u8, y: [2][]const u8) bool {
            return std.mem.eql(u8, x[0], y[0]) and std.mem.eql(u8, x[1], y[1]);
        }
    };

    fn list(e: *Embeds) Error![]const Entry {
        if (e.entries) |l| return l;
        var out: std.ArrayList(Entry) = .empty;
        var stack: std.ArrayList(*const xfa.ViewNode) = .empty;
        try stack.append(e.a, e.root);
        while (stack.pop()) |v| {
            if (out.items.len >= max_nodes) break;
            if (v.kind == .field or v.kind == .excl_group) try out.append(e.a, .{ .path = try normalSom(e.a, v.som), .node = v });
            for (v.children) |c| try stack.append(e.a, c);
        }
        for (out.items, 0..) |en, k| {
            const i: u32 = @intCast(k);
            const gop = try e.by_last.getOrPut(e.a, lastStep(en.path));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(e.a, i);
            const id = en.node.el.attr("id") orelse "";
            if (id.len == 0) {
                if (e.no_id == null) e.no_id = i;
            } else if (!e.by_id.contains(id)) try e.by_id.put(e.a, id, i);
        }
        e.entries = out.items;
        return out.items;
    }

    fn spend(e: *Embeds, n: usize) Error!void {
        e.work +|= n;
        if (e.work > max_embed_work) return error.TooComplex;
    }

    /// The value `ref` names: a SOM expression (relative to the scope:
    /// the nearest match wins) or, for embedType uri, "#id".
    pub fn resolve(ctx: *anyopaque, ref0: []const u8, uri: bool, raw: bool) Error!?[]const u8 {
        const sc: *Scope = @ptrCast(@alignCast(ctx));
        const e = sc.embeds;
        try e.spend(1);
        const entries = try e.list();
        var ref = std.mem.trim(u8, ref0, " \t\r\n");
        var best: ?*const xfa.ViewNode = null;
        if (uri) {
            // "#id", else a SOM expression.
            if (std.mem.startsWith(u8, ref, "#")) ref = ref[1..];
            const hit = if (ref.len == 0) e.no_id else e.by_id.get(ref);
            if (hit) |i| best = entries[i].node;
        }
        if (best == null) {
            if (e.found.get(.{ sc.scope, ref })) |hit| {
                best = hit;
            } else {
                best = try e.bySom(entries, ref, sc.scope);
                try e.found.put(e.a, .{ sc.scope, try e.a.dupe(u8, ref) }, best);
            }
        }
        const v = best orelse return null;
        if (raw or v.display.len == 0) return v.value;
        return v.display;
    }

    /// The field a SOM reference names from `scope`: of those whose path
    /// is the reference or ends with it, the one sharing the most of the
    /// scope's path (the first of those).
    fn bySom(e: *Embeds, entries: []const Entry, ref0: []const u8, scope: []const u8) Error!?*const xfa.ViewNode {
        var ref = ref0;
        for ([_][]const u8{ "xfa.form.", "$form.", "$." }) |pre| if (std.mem.startsWith(u8, ref, pre)) {
            ref = ref[pre.len..];
        };
        if (ref.len == 0 or ref[0] == '$' or ref.len > 1024) return null;
        var buf: [1024]u8 = undefined;
        const want = normalSomBuf(&buf, ref);
        const candidates = e.by_last.get(lastStep(want)) orelse return null;
        var best: ?*const xfa.ViewNode = null;
        var score: usize = 0;
        for (candidates.items) |i| {
            const p = entries[i].path;
            // Comparing costs by the path's length.
            try e.spend(1 + p.len / 16);
            const hit = eql(p, want) or (p.len > want.len and std.mem.endsWith(u8, p, want) and p[p.len - want.len - 1] == '.');
            if (!hit) continue;
            const common = std.mem.indexOfDiff(u8, p, scope) orelse p.len;
            if (best == null or common > score) {
                best = entries[i].node;
                score = common;
            }
        }
        return best;
    }
};

/// Lookups of embedded values, and fields looked at (a unit for each 16
/// bytes of their paths), in one layout.
const max_embed_work = 1 << 24;

/// The last step of a SOM path.
fn lastStep(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '.')) |i| path[i + 1 ..] else path;
}

fn normalSom(a: Allocator, som: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < som.len) {
        if (std.mem.startsWith(u8, som[i..], "[0]")) {
            i += 3;
            continue;
        }
        try out.append(a, som[i]);
        i += 1;
    }
    return out.items;
}

fn normalSomBuf(buf: []u8, som: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < som.len and n < buf.len) {
        if (std.mem.startsWith(u8, som[i..], "[0]")) {
            i += 3;
            continue;
        }
        buf[n] = som[i];
        n += 1;
        i += 1;
    }
    return buf[0..n];
}

// Field regions

pub const Rect = struct {
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,

    /// The rectangle less `m` on each side (never negative).
    pub fn inset(r: Rect, m: Insets) Rect {
        const w = @max(0, r.w - m.horizontal());
        const h = @max(0, r.h - m.vertical());
        return .{ .x = r.x + @min(m.l, r.w), .y = r.y + @min(m.t, r.h), .w = w, .h = h };
    }
};

pub const Regions = struct {
    /// Where the caption goes (null: none, or not drawn).
    caption: ?Rect = null,
    /// The widget: the value, check box, list or button.
    widget: Rect,
};

/// Where a field's caption and widget go inside `content` (the field
/// less its margin): the caption takes its reserve, or what its text
/// needs, on its side (placement).
pub fn fieldRegions(a: Allocator, n: *const Node, content: Rect) Error!Regions {
    const look = n.look orelse return .{ .widget = content };
    const cap = look.caption orelse return .{ .widget = content };
    if (cap.presence == .hidden or cap.presence == .inactive) return .{ .widget = content };
    if (look.ui == .button) return .{ .caption = if (cap.presence == .visible) content else null, .widget = content };
    if (cap.text.len == 0 and cap.reserve == null) return .{ .widget = content };
    const side = cap.placement != .top and cap.placement != .bottom;
    var size: f64 = undefined;
    if (cap.reserve) |r| {
        size = r;
    } else {
        const tb = try captionText(a, &cap, if (side) null else @max(0, content.w - cap.margin.horizontal()));
        size = if (side) tb.w + cap.margin.horizontal() else tb.h + cap.margin.vertical();
    }
    size = @max(0, @min(size, if (side) content.w else content.h));
    var c = content;
    var wgt = content;
    switch (cap.placement) {
        .left, .inline_ => {
            c.w = size;
            wgt.x += size;
            wgt.w -= size;
        },
        .right => {
            c.x += content.w - size;
            c.w = size;
            wgt.w -= size;
        },
        .top => {
            c.h = size;
            wgt.y += size;
            wgt.h -= size;
        },
        .bottom => {
            c.y += content.h - size;
            c.h = size;
            wgt.h -= size;
        },
    }
    return .{ .caption = if (cap.presence == .visible) c else null, .widget = wgt };
}

// Layout

pub const Box = struct {
    node: *const Node,
    /// Relative to the parent box's top left corner (a content area's
    /// for the root, the page's for page area content). For a node turned
    /// by its rotate property x, y, w and h are what it covers turned; its
    /// children are placed in its own, unturned, frame.
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
    children: []const *Box = &.{},
    /// A part of a field or draw split over content areas.
    clip: ?Clip = null,
    /// Parts of the node are in content areas before this one (above) or
    /// after it (below): an open border has no top or bottom edge here.
    above: bool = false,
    below: bool = false,

    /// The width and height unturned.
    pub fn size(b: *const Box) [2]f64 {
        return if (b.node.rotate % 2 == 1) .{ b.h, b.w } else .{ b.w, b.h };
    }
};

/// The part of a field or draw `full` high (as laid out whole) from
/// `offset` down that a box shows.
pub const Clip = struct { offset: f64, full: f64 };

pub const ContentArea = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    name: ?[]const u8 = null,
    id: ?[]const u8 = null,
};

pub const PagePosition = enum { any, first, last, only, rest };
pub const Parity = enum { any, odd, even };
pub const Blank = enum { any, blank, not_blank };

pub const PageArea = struct {
    /// Its own content (drawn on each of its pages).
    node: *const Node,
    name: ?[]const u8 = null,
    id: ?[]const u8 = null,
    w: f64 = 612,
    h: f64 = 792,
    areas: []const ContentArea = &.{},
    /// Pages it may have in its page set (ordered pagination); null: any number.
    max: ?usize = null,
    /// Pages it must have in its page set (ordered pagination).
    min: usize = 0,
    position: PagePosition = .any,
    parity: Parity = .any,
    blank: Blank = .any,
};

pub const Placed = struct { x: f64, y: f64, box: *const Box };

pub const Page = struct {
    area: *const PageArea,
    w: f64,
    h: f64,
    /// The page area's own content.
    master: ?*const Box = null,
    /// What the content areas hold.
    content: []const Placed = &.{},
    /// Added for a page area's or page set's minimum occurrence, or to
    /// give the page after it the parity it needs: no content of the form.
    blank: bool = false,
};

pub const Result = struct {
    pages: []const Page,
    notes: []const []const u8,
};

pub const Options = struct {
    max_pages: usize = max_pages,
    /// The fonts text is measured with; null: the Standard 14 metrics.
    fonts: ?*xfafont.Book = null,
};

fn bookFace(ctx: *anyopaque, typeface: []const u8, bold: bool, italic: bool) xfatext.Error!?*xfafont.Face {
    const book: *xfafont.Book = @ptrCast(@alignCast(ctx));
    return try book.face(typeface, bold, italic);
}

/// The page set's relation: page areas in order, or chosen by position
/// and parity (simplex: every page is odd).
pub const Strategy = enum { ordered, simplex, duplex };

const Status = enum { done, overflow, brk };

/// Where a node split over content areas goes on.
const Resume = struct {
    /// Flowed containers: the child to go on with, and where in it.
    index: usize = 0,
    /// The break before child `index` was taken.
    skip_break: bool = false,
    child: ?*const Resume = null,
    /// Fields, draws, positioned containers, rows and lr-tb lines: how far
    /// down the whole of it the parts laid out so far reach.
    offset: f64 = 0,
    /// The subform overflowed: its overflow leader goes first.
    leader: bool = false,
};

const Frag = struct {
    box: ?*Box = null,
    status: Status = .done,
    brk: ?Break = null,
    next: ?*const Resume = null,
};

/// The overflow leaders and trailers a subform asserts, and the ones it
/// inherits.
const Ovf = struct {
    leader: ?[]const u8,
    trailer: ?[]const u8,
    owner: *const Node,
    up: ?*const Ovf,
};

const Mode = struct {
    /// Laid out into a content area (else measured in unbounded height).
    split: bool = false,
    /// A table cell's width.
    force_w: ?f64 = null,
    /// A row's column widths.
    columns: ?[]const f64 = null,
    depth: usize = 0,
    /// Overflow leaders and trailers from the subforms around.
    ovf: ?*const Ovf = null,
    /// The overflow trailer a subform around kept room for.
    reserved: ?*const xml.Node = null,
};

const Saved = struct { area_empty: bool, overflow: ?[]const u8, owned: bool, new_page: bool, placed: usize };

const Target = union(enum) {
    next_area,
    area: usize,
    page: PageTarget,
};

/// A new page: of page area `page` (null: the one the page set gives
/// next), from its content area `area`, with the parity it needs.
const PageTarget = struct { page: ?usize = null, area: usize = 0, parity: Parity = .any };

/// Overflow leaders and trailers are counted per asserting subform.
const UseKey = struct { owner: *const Node, el: *const xml.Node };
const Picked = struct { node: *const Node, key: UseKey };

const PageRun = struct {
    content: []const Placed,
    finished: bool,
    next: ?*const Resume = null,
    target: ?PageTarget = null,
};

const eps = 0.01;

fn numberParity(number: usize) Parity {
    return if (number % 2 == 1) .odd else .even;
}

/// Whether a child of a `parent` layout may split over content areas.
fn canSplit(c: *const Node, parent: LayoutKind) bool {
    return c.rotate == 0 and c.intact(parent) != .content_area and splittableKind(c);
}

/// Nodes that can split at all: containers, text and date fields, and
/// text draws (XFA 3.3 "Split Restrictions": images, widgets, barcodes
/// and geometric figures do not).
fn splittableKind(c: *const Node) bool {
    return switch (c.kind) {
        .field => if (c.look) |l| (l.ui == .text or l.ui == .date) else false,
        .draw => if (c.look) |l| l.content == .text else false,
        .page_area => false,
        else => true,
    };
}

fn isRow(n: *const Node) bool {
    return n.layout == .row or n.layout == .rl_row;
}

/// The most uses of a leader or trailer subform (its occur max); null: any.
fn addedMax(el: *const xml.Node) ?usize {
    const o = el.child("occur") orelse return null;
    const m = parseInt(o.attr("max")) orelse return null;
    return if (m < 0) null else @intCast(@min(m, 1 << 30));
}

const TextLines = struct {
    /// The bottom of each line, from the top of the field or draw.
    bottoms: []const f64 = &.{},
    /// Whether the line ends a paragraph.
    ends: []const bool = &.{},
};

const Layouter = struct {
    a: Allocator,
    builder: *Builder,
    notes: std.ArrayList([]const u8) = .empty,
    work: usize = 0,
    /// Nothing is in the current content area yet: what comes next goes
    /// in whatever its size.
    area_empty: bool = true,
    overflow_target: ?[]const u8 = null,
    /// The innermost subform that overflowed took the overflow (it lays
    /// down the overflow trailer).
    overflow_owned: bool = false,
    /// What did not fit goes on the next page (keep intact pageArea).
    new_page: bool = false,
    areas: []const PageArea = &.{},
    strategy: Strategy = .ordered,
    cur_page: usize = 0,
    cur_area: usize = 0,
    /// The number of the page being laid out (1-based).
    page_number: usize = 1,
    deep: bool = false,
    /// Table column widths, measured once per table.
    columns: std.AutoHashMapUnmanaged(*const Node, ?[]const f64) = .empty,
    /// Overflow leaders and trailers laid down.
    uses: std.AutoHashMapUnmanaged(UseKey, usize) = .empty,
    /// Those laid down in the current content area, to take back.
    placed: std.ArrayList(UseKey) = .empty,

    fn spend(L: *Layouter, n: usize) Error!void {
        L.work += n;
        if (L.work > max_work) return error.TooComplex;
        if (L.builder.form_view) |v| if (v.tooLarge()) return error.TooComplex;
    }

    fn note(L: *Layouter, comptime fmt: []const u8, args: anytype) Error!void {
        try L.notes.append(L.a, try std.fmt.allocPrint(L.a, fmt, args));
    }

    fn save(L: *const Layouter) Saved {
        return .{ .area_empty = L.area_empty, .overflow = L.overflow_target, .owned = L.overflow_owned, .new_page = L.new_page, .placed = L.placed.items.len };
    }

    fn restore(L: *Layouter, s: Saved) void {
        L.area_empty = s.area_empty;
        L.overflow_target = s.overflow;
        L.overflow_owned = s.owned;
        L.new_page = s.new_page;
        while (L.placed.items.len > s.placed) {
            const k = L.placed.pop().?;
            if (L.uses.getPtr(k)) |u| u.* -|= 1;
        }
    }

    fn resumeAt(L: *Layouter, index: usize, skip_break: bool, child: ?*const Resume) Error!*const Resume {
        const r = try L.a.create(Resume);
        r.* = .{ .index = index, .skip_break = skip_break, .child = child };
        return r;
    }

    fn resumeOff(L: *Layouter, index: usize, skip_break: bool, offset: f64) Error!*Resume {
        const r = try L.a.create(Resume);
        r.* = .{ .index = index, .skip_break = skip_break, .offset = offset };
        return r;
    }

    fn newBox(L: *Layouter, n: *const Node, w: f64, h: f64, kids: []const *Box) Error!*Box {
        const b = try L.a.create(Box);
        b.* = .{ .node = n, .w = w, .h = h, .children = kids };
        return b;
    }

    fn copyBox(L: *Layouter, b: *const Box) Error!*Box {
        const c = try L.a.create(Box);
        c.* = b.*;
        return c;
    }

    fn layoutNode(L: *Layouter, n: *const Node, start: ?*const Resume, avail_w: f64, avail_h: f64, mode: Mode) Error!Frag {
        try L.spend(1);
        if (n.rotate == 0) return L.layoutUnturned(n, start, avail_w, avail_h, mode);
        // Turned content is laid out whole in its own frame (text in it
        // cannot split); its parent places what it covers turned.
        var m = mode;
        m.split = false;
        m.force_w = null;
        m.columns = null;
        const fr = try L.layoutUnturned(n, null, avail_w, inf, m);
        if (fr.box) |b| if (n.rotate % 2 == 1) std.mem.swap(f64, &b.w, &b.h);
        return .{ .box = fr.box };
    }

    fn layoutUnturned(L: *Layouter, n: *const Node, start: ?*const Resume, avail_w: f64, avail_h: f64, mode: Mode) Error!Frag {
        switch (n.kind) {
            .field => return L.cut(n, try L.fieldBox(n, avail_w, mode.force_w), start, avail_h, mode),
            .draw => return L.cut(n, try L.drawBox(n, avail_w, mode.force_w), start, avail_h, mode),
            else => {},
        }
        if (mode.depth > max_depth) {
            if (!L.deep) try L.note("the form nests too deeply: its innermost content is left out", .{});
            L.deep = true;
            return .{ .box = try L.newBox(n, 0, 0, &.{}) };
        }
        const lay: LayoutKind = if (n.kind == .area or n.kind == .page_area) .position else n.layout;
        switch (lay) {
            .tb, .table => return L.flowTb(n, start, avail_w, avail_h, mode),
            .lr_tb, .rl_tb => return L.flowLr(n, start, avail_w, avail_h, mode),
            .position, .row, .rl_row => {
                // Laid out whole, then cut to the space there is.
                const positioned = lay == .position;
                if (start) |s| if (s.offset > 0 or s.leader) {
                    var m = mode;
                    m.split = false;
                    const whole = (if (positioned) try L.flowPosition(n, null, avail_w, m) else try L.flowRow(n, avail_w, m)).box orelse return .{};
                    return L.cut(n, whole, start, avail_h, mode);
                };
                const was_empty = L.area_empty;
                const fr = if (positioned) try L.flowPosition(n, start, avail_w, mode) else try L.flowRow(n, avail_w, mode);
                if (fr.status != .done or start != null) return fr;
                // Whether the content area was empty decides how it may split.
                L.area_empty = was_empty;
                return L.cut(n, fr.box orelse return fr, null, avail_h, mode);
            },
        }
    }

    /// The overflow leaders and trailers of what a subform holds: its
    /// own (if it asserts any), then those it inherits.
    fn ovfChain(L: *Layouter, n: *const Node, inherited: ?*const Ovf) Error!?*const Ovf {
        if (n.kind != .subform or (n.overflow_leader == null and n.overflow_trailer == null)) return inherited;
        const o = try L.a.create(Ovf);
        o.* = .{ .leader = n.overflow_leader, .trailer = n.overflow_trailer, .owner = n, .up = inherited };
        return o;
    }

    /// The overflow leader or trailer to lay down next: the first target
    /// of the nearest list whose occurrences are not used up ("" stops
    /// the search).
    fn pickAdded(L: *Layouter, chain: ?*const Ovf, which: enum { leader, trailer }) Error!?Picked {
        var o = chain;
        var hops: usize = 0;
        while (o) |ov| : (o = ov.up) {
            hops += 1;
            if (hops > max_depth) return null;
            const list = (if (which == .leader) ov.leader else ov.trailer) orelse continue;
            if (std.mem.trim(u8, list, " \t\r\n").len == 0) return null;
            var it = std.mem.tokenizeScalar(u8, list, ' ');
            var tries: usize = 0;
            while (it.next()) |spec| {
                tries += 1;
                if (tries > 64) break;
                try L.spend(1);
                const n = (try L.builder.addedSubform(spec, ov.owner.el, 0)) orelse continue;
                if (!n.takesSpace()) continue;
                const key: UseKey = .{ .owner = ov.owner, .el = n.el };
                if (addedMax(n.el)) |mx| if ((L.uses.get(key) orelse 0) >= mx) continue;
                return .{ .node = n, .key = key };
            }
        }
        return null;
    }

    /// A leader or trailer laid out in container `in`: a table row in
    /// the table's columns.
    fn addedBox(L: *Layouter, p: Picked, in: *const Node, avail_w: f64, mode: Mode) Error!*Box {
        const cols = if (in.layout == .table and isRow(p.node)) (L.columns.get(in) orelse null) else null;
        const fr = try L.layoutNode(p.node, null, avail_w, inf, .{ .depth = mode.depth + 1, .columns = cols });
        return fr.box orelse L.newBox(p.node, 0, 0, &.{});
    }

    fn useAdded(L: *Layouter, key: UseKey) Error!void {
        const u = try L.uses.getOrPut(L.a, key);
        if (!u.found_existing) u.value_ptr.* = 0;
        u.value_ptr.* += 1;
        try L.placed.append(L.a, key);
    }

    /// The fragment of container `n` holding `kids`, whose content is
    /// content_w x content_h. The innermost subform that overflows lays
    /// down its overflow trailer, and its leader where it goes on.
    fn finish(L: *Layouter, n: *const Node, kids: []const *Box, content_w: f64, content_h: f64, inner_w: f64, mode: Mode, chain: ?*const Ovf, start: ?*const Resume, f: Frag) Error!Frag {
        var out = f;
        if (f.status == .overflow and L.overflow_target == null) L.overflow_target = n.overflow;
        if (kids.len == 0 and (f.status != .done or start != null)) return out;
        var list = kids;
        var cw = content_w;
        var ch = content_h;
        if (f.status == .overflow and mode.split and n.kind == .subform and !L.overflow_owned) {
            L.overflow_owned = true;
            if (try L.pickAdded(chain, .trailer)) |t| {
                const tb = try L.addedBox(t, n, inner_w, mode);
                tb.x = n.margin.l;
                tb.y = n.margin.t + ch;
                ch += tb.h;
                cw = @max(cw, tb.w);
                list = try std.mem.concat(L.a, *Box, &.{ kids, &.{tb} });
                try L.useAdded(t.key);
            }
            if (f.next) |nx| {
                const r = try L.a.create(Resume);
                r.* = nx.*;
                r.leader = true;
                out.next = r;
            }
        }
        const m = n.margin;
        const own_w = mode.force_w orelse n.w;
        const w = if (own_w) |fw| @max(fw, cw + m.horizontal()) else grow(cw + m.horizontal(), n.min_w, n.max_w);
        const whole = start == null and f.status == .done;
        const h = if (!whole) ch + m.vertical() else if (n.h) |fh| @max(fh, ch + m.vertical()) else grow(ch + m.vertical(), n.min_h, n.max_h);
        const b = try L.newBox(n, w, h, try L.a.dupe(*Box, list));
        b.above = start != null;
        b.below = f.status != .done;
        out.box = b;
        return out;
    }

    /// The part of `whole` (n laid out whole) from where `start` left off
    /// that goes in `avail_h`: all of it, or down to the lowest place it
    /// may split (between lines of text, at a place all its children
    /// agree on, never in its top or bottom margin). Null `start`, and
    /// all of it fits: `whole` itself.
    fn cut(L: *Layouter, n: *const Node, whole: *Box, start: ?*const Resume, avail_h: f64, mode: Mode) Error!Frag {
        const off = if (start) |s| s.offset else 0;
        const lead = mode.split and n.kind == .subform and start != null and start.?.leader;
        if (!lead and off <= 0 and (avail_h == inf or fits(whole.h, avail_h))) return .{ .box = whole };
        const chain = try L.ovfChain(n, mode.ovf);
        var space = avail_h;
        var lead_pick: ?Picked = null;
        var lead_box: ?*Box = null;
        if (lead) if (try L.pickAdded(chain, .leader)) |l| {
            lead_pick = l;
            lead_box = try L.addedBox(l, n, whole.w, mode);
            space -= lead_box.?.h;
        };
        var end = whole.h;
        var status: Status = .done;
        var trailer: ?Picked = null;
        if (avail_h != inf and !fits(whole.h - off, space)) {
            var room = space;
            if (n.kind == .subform and !L.overflow_owned) if (try L.pickAdded(chain, .trailer)) |t| {
                trailer = t;
                if (t.node.el != mode.reserved) room -= (try L.addedBox(t, n, whole.w, mode)).h;
            };
            var s = try L.splitAt(whole, off, off + room, !L.area_empty);
            if (s <= off and L.area_empty) s = try L.splitAt(whole, off, off + room, false);
            if (s > off + eps and s < whole.h - eps) {
                end = s;
                status = .overflow;
            } else if (!L.area_empty) {
                // None of it fits: it goes on whole (its parent moves it).
                return .{ .box = if (off > 0) try L.cutBox(whole, off, whole.h) else whole };
            }
            // Else the content area is empty: all of it goes here.
        }
        const part = if (off <= 0 and end >= whole.h) whole else try L.cutBox(whole, off, end);
        if (lead_box == null and status == .done) return .{ .box = part };
        var next: ?*Resume = null;
        if (status == .overflow) next = try L.resumeOff(0, false, end);
        if (n.kind != .subform) return .{ .box = part, .status = status, .next = next };
        // A subform's part: its leader on top, its trailer below.
        var kids: std.ArrayList(*Box) = .empty;
        var top: f64 = 0;
        if (lead_box) |lb| {
            lb.x = n.margin.l;
            lb.y = 0;
            top = lb.h;
            try kids.append(L.a, lb);
            try L.useAdded(lead_pick.?.key);
        }
        for (part.children) |c| {
            const cc = try L.copyBox(c);
            cc.y += top;
            try kids.append(L.a, cc);
        }
        var h = part.h + top;
        if (status == .overflow and !L.overflow_owned) {
            L.overflow_owned = true;
            if (trailer) |t| {
                const tb = try L.addedBox(t, n, whole.w, mode);
                tb.x = n.margin.l;
                tb.y = h;
                h += tb.h;
                try kids.append(L.a, tb);
                try L.useAdded(t.key);
            }
            next.?.leader = true;
        }
        if (status == .overflow and L.overflow_target == null) L.overflow_target = n.overflow;
        const out = try L.copyBox(part);
        out.children = kids.items;
        out.h = h;
        return .{ .box = out, .status = status, .next = next };
    }

    /// The part of laid out box `b` from `off` down to `end`, its
    /// children cut where they straddle either.
    fn cutBox(L: *Layouter, b: *const Box, off: f64, end: f64) Error!*Box {
        try L.spend(1);
        const out = try L.copyBox(b);
        out.h = @max(0, end - off);
        out.above = b.above or off > eps;
        out.below = b.below or end < b.h - eps;
        if (b.node.kind == .field or b.node.kind == .draw or b.node.rotate != 0) {
            const base = if (b.clip) |c| c.offset else 0;
            out.clip = .{ .offset = base + off, .full = if (b.clip) |c| c.full else b.h };
            return out;
        }
        var kids: std.ArrayList(*Box) = .empty;
        for (b.children) |c| {
            const top = c.y;
            const bot = c.y + c.h;
            const inside = if (c.h <= eps) top >= off - eps and top < end - eps else bot > off + eps and top < end - eps;
            if (!inside) continue;
            const from = @max(0, off - top);
            const to = @min(c.h, end - top);
            const part = if (from <= eps and to >= c.h - eps) try L.copyBox(c) else try L.cutBox(c, from, to);
            part.y = @max(0, top - off);
            try kids.append(L.a, part);
        }
        out.children = kids.items;
        return out;
    }

    /// The lowest place above `limit` and below `from` where laid out
    /// box `b` may split (from its top); `from` when there is none. Text
    /// splits between lines, keeping `orphans` lines of a paragraph above
    /// and `widows` below when `strict`; a container where all its
    /// children may.
    fn splitAt(L: *Layouter, b: *const Box, from: f64, limit: f64, strict: bool) Error!f64 {
        try L.spend(1);
        if (limit >= b.h) return b.h;
        const n = b.node;
        if (n.rotate != 0) return from;
        switch (n.kind) {
            .field, .draw => return L.textSplit(b, from, limit, strict),
            else => {},
        }
        const m = n.margin;
        const lay: LayoutKind = if (n.kind == .area or n.kind == .page_area) .position else n.layout;
        return L.consensus(b.children, lay, from, @min(limit, b.h - m.b), m.t, strict);
    }

    /// The lowest place at or above `limit` where none of `kids` (boxes of
    /// a `lay` layout) is cut where it may not split, below `top` and `from`
    /// (XFA 3.3 "split consensus"); `from` when there is none.
    fn consensus(L: *Layouter, kids: []const *Box, lay: LayoutKind, from: f64, limit: f64, top: f64, strict: bool) Error!f64 {
        var s = limit;
        var rounds: usize = 0;
        while (s > from + eps) {
            rounds += 1;
            if (rounds > 10_000) return from;
            try L.spend(1);
            var moved = false;
            for (kids) |c| {
                const c_top = c.y;
                if (c_top + c.h <= s + eps or c_top >= s - eps) continue;
                // c is where s cuts.
                const p = if (canSplit(c.node, lay)) c_top + try L.splitAt(c, @max(0, from - c_top), s - c_top, strict) else c_top;
                if (p < s - eps) {
                    s = p;
                    moved = true;
                }
            }
            if (!moved) break;
        }
        if (s <= from + eps or s <= top + eps) return from;
        return s;
    }

    fn textSplit(L: *Layouter, b: *const Box, from: f64, limit: f64, strict: bool) Error!f64 {
        const n = b.node;
        if (!splittableKind(n)) return from;
        const tl = try L.textLines(n, b.w, b.h);
        const lines = tl.bottoms;
        if (lines.len < 2) return from;
        var best = from;
        var para_start: usize = 0;
        var first_here: ?usize = null;
        for (lines[0 .. lines.len - 1], 0..) |y, k| {
            // Lines of the paragraph that are in the part from `from` down.
            if (first_here == null and (k == 0 or lines[k - 1] >= from - eps)) first_here = k;
            defer if (tl.ends[k]) {
                para_start = k + 1;
            };
            if (y <= from + eps) continue;
            if (y > limit + eps) break;
            if (strict and !tl.ends[k]) {
                var para_end = k + 1;
                while (para_end < lines.len and !tl.ends[para_end - 1]) para_end += 1;
                const above = k + 1 - @max(para_start, first_here orelse k);
                const below = para_end - (k + 1);
                if (above < n.orphans or below < n.widows) continue;
            }
            best = y;
        }
        return best;
    }

    /// Where the lines of a field's value or a draw's text end, as
    /// xfapages.zig draws them in a w x h box.
    fn textLines(L: *Layouter, n: *const Node, w: f64, h: f64) Error!TextLines {
        const look = n.look orelse return .{};
        var area: Rect = (Rect{ .w = w, .h = h }).inset(n.margin);
        var wrap: ?f64 = area.w;
        if (n.kind == .field) {
            // One line of comb cells, or of asterisks: nothing to split.
            if (look.ui == .password or (look.comb > 0 and !look.multi_line and n.rich == null)) return .{};
            area = (try fieldRegions(L.a, n, area)).widget.inset(look.ui_margin);
            wrap = if (look.multi_line) area.w else null;
        } else if (look.content != .text) return .{};
        const shown = n.text();
        try L.spend(1 + shown.len / 64);
        // As xfapages.zig lays it out: rich text when there is some, in
        // the fonts that draw it.
        const block = try nodeText(L.a, n, shown, wrap);
        if (block.lines.len == 0) return .{};
        const top = switch (look.para.v_align) {
            .top => area.y,
            .middle => area.y + (area.h - block.h) / 2,
            .bottom => area.y + area.h - block.h,
        };
        const bottoms = try L.a.alloc(f64, block.lines.len);
        const ends = try L.a.alloc(bool, block.lines.len);
        var y = top;
        for (block.lines, bottoms, ends, 0..) |ln, *bt, *e, k| {
            y += if (k < block.above.len) block.above[k] else 0;
            y += ln.h;
            bt.* = y;
            e.* = ln.last;
        }
        ends[ends.len - 1] = true;
        return .{ .bottoms = bottoms, .ends = ends };
    }

    /// Positioned content: each child at its x, y. Splits at breaks, and
    /// where its children agree (cut).
    fn flowPosition(L: *Layouter, n: *const Node, start: ?*const Resume, avail_w: f64, mode: Mode) Error!Frag {
        const m = n.margin;
        const inner_w = @max(0, (mode.force_w orelse n.w orelse avail_w) - m.horizontal());
        const chain = try L.ovfChain(n, mode.ovf);
        var kids: std.ArrayList(*Box) = .empty;
        var right: f64 = 0;
        var bottom: f64 = 0;
        var i: usize = if (start) |s| s.index else 0;
        var resume_child: ?*const Resume = if (start) |s| s.child else null;
        var skip = if (start) |s| s.skip_break else false;
        while (i < n.children.len) : ({
            i += 1;
            resume_child = null;
            skip = false;
        }) {
            const c = n.children[i];
            if (!c.takesSpace()) continue;
            if (mode.split and !skip and resume_child == null) if (c.before) |b| if (L.wantBreak(b)) {
                return L.finish(n, kids.items, right, bottom, inner_w, mode, chain, start, .{ .status = .brk, .brk = b, .next = try L.resumeAt(i, true, null) });
            };
            const fr = try L.layoutNode(c, resume_child, inner_w, inf, .{ .split = mode.split, .depth = mode.depth + 1, .ovf = chain });
            if (fr.box) |b| {
                const us = b.size();
                const p = anchoredTurned(c.anchor, c.rotate, c.x, c.y, us[0], us[1]);
                b.x = m.l + p[0];
                b.y = m.t + p[1];
                right = @max(right, p[0] + b.w);
                bottom = @max(bottom, p[1] + b.h);
                try kids.append(L.a, b);
                if (mode.split) L.area_empty = false;
            }
            switch (fr.status) {
                .done => if (mode.split) if (c.after) |b| if (L.wantBreak(b)) {
                    return L.finish(n, kids.items, right, bottom, inner_w, mode, chain, start, .{ .status = .brk, .brk = b, .next = try L.resumeAt(i + 1, false, null) });
                },
                .overflow, .brk => return L.finish(n, kids.items, right, bottom, inner_w, mode, chain, start, .{
                    .status = fr.status,
                    .brk = fr.brk,
                    .next = try L.resumeAt(i, skip and fr.next == null, fr.next),
                }),
            }
        }
        return L.finish(n, kids.items, right, bottom, inner_w, mode, chain, start, .{});
    }

    /// The height of the content areas after the current one on this page.
    fn roomBelow(L: *const Layouter) f64 {
        if (L.cur_page >= L.areas.len) return 0;
        const areas = L.areas[L.cur_page].areas;
        var h: f64 = 0;
        if (L.cur_area + 1 < areas.len) for (areas[L.cur_area + 1 ..]) |ca| {
            h += ca.h;
        };
        return h;
    }

    /// Room for the overflow trailer a subform may lay down (when no
    /// subform around kept room for the same one).
    fn reserveTrailer(L: *Layouter, n: *const Node, chain: ?*const Ovf, inner_w: f64, mode: Mode, inner_h: *f64) Error!?*const xml.Node {
        if (!mode.split or n.kind != .subform) return mode.reserved;
        const t = (try L.pickAdded(chain, .trailer)) orelse return mode.reserved;
        if (mode.reserved == t.node.el) return mode.reserved;
        inner_h.* -= (try L.addedBox(t, n, inner_w, mode)).h;
        return t.node.el;
    }

    /// Where a subform goes on after an overflow: its overflow leader on top.
    fn continuationLeader(L: *Layouter, n: *const Node, start: ?*const Resume, chain: ?*const Ovf, inner_w: f64, mode: Mode) Error!?*Box {
        const s = start orelse return null;
        if (!s.leader or !mode.split or n.kind != .subform) return null;
        const l = (try L.pickAdded(chain, .leader)) orelse return null;
        const b = try L.addedBox(l, n, inner_w, mode);
        try L.useAdded(l.key);
        return b;
    }

    /// Top to bottom (tb, and table: rows of columns).
    fn flowTb(L: *Layouter, n: *const Node, start: ?*const Resume, avail_w: f64, avail_h: f64, mode: Mode) Error!Frag {
        const m = n.margin;
        const inner_w = @max(0, (mode.force_w orelse @min(n.w orelse inf, avail_w)) - m.horizontal());
        const chain = try L.ovfChain(n, mode.ovf);
        var cols: ?[]const f64 = null;
        if (n.layout == .table) {
            if (L.columns.get(n)) |c| {
                cols = c;
            } else {
                cols = try L.tableColumns(n, inner_w, mode);
                try L.columns.put(L.a, n, cols);
            }
        }
        var inner_h = if (mode.split) avail_h - m.vertical() else inf;
        const reserved = try L.reserveTrailer(n, chain, inner_w, mode, &inner_h);
        // Kids that adhere to one that does not fit go on with it; all of
        // them, unless the content area was empty when this part began.
        const min_keep: usize = if (L.area_empty) 1 else 0;
        var kids: std.ArrayList(*Box) = .empty;
        // The child each kid is (null: a leader), and whether all of it.
        var from: std.ArrayList(?usize) = .empty;
        var whole: std.ArrayList(bool) = .empty;
        var y: f64 = 0;
        var cw: f64 = 0;
        if (try L.continuationLeader(n, start, chain, inner_w, mode)) |lb| {
            lb.x = m.l;
            lb.y = m.t;
            y = lb.h;
            cw = lb.w;
            try kids.append(L.a, lb);
            try from.append(L.a, null);
            try whole.append(L.a, false);
        }
        var i: usize = if (start) |s| s.index else 0;
        var resume_child: ?*const Resume = if (start) |s| s.child else null;
        var skip = if (start) |s| s.skip_break else false;
        while (i < n.children.len) : ({
            i += 1;
            resume_child = null;
            skip = false;
        }) {
            const c = n.children[i];
            if (!c.takesSpace()) continue;
            if (mode.split and !skip and resume_child == null) if (c.before) |b| if (L.wantBreak(b)) {
                return L.finish(n, kids.items, cw, y, inner_w, mode, chain, start, .{ .status = .brk, .brk = b, .next = try L.resumeAt(i, true, null) });
            };
            const space = inner_h - y;
            const saved = L.save();
            const row = isRow(c);
            const child_mode: Mode = .{ .split = mode.split, .columns = if (row) cols else null, .depth = mode.depth + 1, .ovf = chain, .reserved = reserved };
            const can_split = mode.split and canSplit(c, n.layout);
            if (can_split and resume_child == null and !saved.area_empty and c.intact(n.layout) == .page_area) {
                // Kept on one page: over this page's content areas, or on the next page.
                var measure_mode = child_mode;
                measure_mode.split = false;
                const whole_h = if ((try L.layoutNode(c, null, inner_w, inf, measure_mode)).box) |b| b.h else 0;
                if (!fits(whole_h, space + L.roomBelow())) {
                    L.new_page = true;
                    return L.finish(n, kids.items, cw, y, inner_w, mode, chain, start, .{ .status = .overflow, .next = try L.resumeAt(i, skip, null) });
                }
            }
            const fr = try L.layoutNode(c, resume_child, inner_w, if (can_split) space else inf, child_mode);
            // It does not fit, or none of it does: it goes on in the next
            // content area, with the ones before it that adhere to it.
            const moves = mode.split and resume_child == null and !saved.area_empty and
                (if (fr.box) |b| !fits(b.h, space) else fr.status == .overflow);
            if (moves) {
                L.restore(saved);
                var first = i;
                var keep = kids.items.len;
                while (keep > min_keep) {
                    const prev = from.items[keep - 1] orelse break;
                    if (!whole.items[keep - 1]) break;
                    if (n.children[prev].keep_next == .none and n.children[first].keep_previous == .none) break;
                    keep -= 1;
                    first = prev;
                }
                if (keep < kids.items.len) {
                    const top = kids.items[keep].y - m.t;
                    kids.shrinkRetainingCapacity(keep);
                    var kw: f64 = 0;
                    for (kids.items) |k| kw = @max(kw, k.w);
                    return L.finish(n, kids.items, kw, top, inner_w, mode, chain, start, .{ .status = .overflow, .next = try L.resumeAt(first, true, null) });
                }
                const next = if (fr.box == null) fr.next else null;
                return L.finish(n, kids.items, cw, y, inner_w, mode, chain, start, .{ .status = .overflow, .next = try L.resumeAt(i, skip and next == null, next) });
            }
            if (fr.box) |b| {
                b.x = m.l;
                b.y = m.t + y;
                try kids.append(L.a, b);
                try from.append(L.a, i);
                try whole.append(L.a, resume_child == null and fr.status == .done);
                y += b.h;
                cw = @max(cw, b.w);
                if (mode.split) L.area_empty = false;
            }
            switch (fr.status) {
                .done => if (mode.split) if (c.after) |b| if (L.wantBreak(b)) {
                    return L.finish(n, kids.items, cw, y, inner_w, mode, chain, start, .{ .status = .brk, .brk = b, .next = try L.resumeAt(i + 1, false, null) });
                },
                .overflow, .brk => return L.finish(n, kids.items, cw, y, inner_w, mode, chain, start, .{
                    .status = fr.status,
                    .brk = fr.brk,
                    .next = try L.resumeAt(i, skip and fr.next == null, fr.next),
                }),
            }
        }
        return L.finish(n, kids.items, cw, y, inner_w, mode, chain, start, .{});
    }

    /// Left to right (or right to left) in lines, top to bottom. Splits
    /// between lines, and inside a line where all in it agree.
    fn flowLr(L: *Layouter, n: *const Node, start: ?*const Resume, avail_w: f64, avail_h: f64, mode: Mode) Error!Frag {
        const m = n.margin;
        const rl = n.layout == .rl_tb;
        const inner_w = @max(0, (mode.force_w orelse @min(n.w orelse inf, avail_w)) - m.horizontal());
        const chain = try L.ovfChain(n, mode.ovf);
        var inner_h = if (mode.split) avail_h - m.vertical() else inf;
        _ = try L.reserveTrailer(n, chain, inner_w, mode, &inner_h);
        var kids: std.ArrayList(*Box) = .empty;
        // The lines laid out: the child each starts with, its first kid,
        // the child it ends with.
        const LineRec = struct { child: usize, skip: bool, kid: usize, last: usize, whole: bool };
        const min_keep: usize = if (L.area_empty) 1 else 0;
        var lines: std.ArrayList(LineRec) = .empty;
        var line: std.ArrayList(*Box) = .empty;
        var y: f64 = 0;
        var cw: f64 = 0;
        const lead_box = try L.continuationLeader(n, start, chain, inner_w, mode);
        if (lead_box) |lb| {
            y = lb.h;
            cw = lb.w;
        }
        var i: usize = if (start) |s| s.index else 0;
        var skip = if (start) |s| s.skip_break else false;
        // The first line goes on from here.
        var line_off: f64 = if (start) |s| s.offset else 0;
        var result: Frag = .{};
        lines: while (i < n.children.len) {
            line.clearRetainingCapacity();
            const line_start = i;
            const line_skip = skip;
            const saved = L.save();
            var x: f64 = 0;
            var lh: f64 = 0;
            var last: usize = i;
            var pending: ?Frag = null;
            while (i < n.children.len) {
                const c = n.children[i];
                if (!c.takesSpace()) {
                    i += 1;
                    skip = false;
                    continue;
                }
                if (mode.split and !skip) if (c.before) |b| if (L.wantBreak(b)) {
                    if (line.items.len == 0) pending = .{ .status = .brk, .brk = b, .next = try L.resumeAt(i, true, null) };
                    break;
                };
                const fr = try L.layoutNode(c, null, inner_w, inf, .{ .depth = mode.depth + 1, .ovf = chain });
                const b = fr.box orelse {
                    i += 1;
                    skip = false;
                    continue;
                };
                if (line.items.len > 0 and x + b.w > inner_w + fit_tolerance) break;
                b.x = x;
                b.y = 0;
                try line.append(L.a, b);
                x += b.w;
                lh = @max(lh, b.h);
                last = i;
                i += 1;
                skip = false;
                if (mode.split) if (c.after) |a| if (L.wantBreak(a)) {
                    pending = .{ .status = .brk, .brk = a, .next = try L.resumeAt(i, false, null) };
                    break;
                };
            }
            if (line.items.len > 0) {
                const part_off = line_off;
                line_off = 0;
                var end = lh;
                var split_here = false;
                const space = inner_h - y;
                if (mode.split and !fits(lh - part_off, space)) {
                    // Split the line where all in it may, else move it on.
                    var s = try L.consensus(line.items, n.layout, part_off, part_off + space, 0, !saved.area_empty);
                    if (s <= part_off and saved.area_empty) s = try L.consensus(line.items, n.layout, part_off, part_off + space, 0, false);
                    if (s > part_off + eps and s < lh - eps) {
                        end = s;
                        split_here = true;
                    } else if (!saved.area_empty) {
                        L.restore(saved);
                        // The lines before it that adhere to it go with it.
                        var first = line_start;
                        var first_skip = line_skip;
                        var keep = lines.items.len;
                        while (keep > min_keep) {
                            const prev = lines.items[keep - 1];
                            if (!prev.whole) break;
                            if (n.children[prev.last].keep_next == .none and n.children[first].keep_previous == .none) break;
                            keep -= 1;
                            first = prev.child;
                            first_skip = prev.skip;
                        }
                        if (keep < lines.items.len) {
                            const cut_kid = lines.items[keep].kid;
                            y = if (cut_kid < kids.items.len) kids.items[cut_kid].y - m.t else y;
                            kids.shrinkRetainingCapacity(cut_kid);
                            cw = if (lead_box) |lb| lb.w else 0;
                            for (kids.items) |k| cw = @max(cw, k.x + k.w);
                        }
                        result = .{ .status = .overflow, .next = try L.resumeAt(first, first_skip, null) };
                        break :lines;
                    }
                    // Else the content area is empty: all of it goes here.
                }
                try lines.append(L.a, .{ .child = line_start, .skip = line_skip, .kid = kids.items.len, .last = last, .whole = part_off <= 0 and !split_here });
                for (line.items) |b| {
                    if (b.h <= part_off + eps and part_off > 0) continue;
                    const piece = if (part_off <= 0 and end >= b.h) b else try L.cutBox(b, @min(part_off, b.h), @min(end, b.h));
                    piece.x = b.x;
                    piece.y = m.t + y;
                    try kids.append(L.a, piece);
                }
                y += end - part_off;
                cw = @max(cw, x);
                if (mode.split) L.area_empty = false;
                if (split_here) {
                    result = .{ .status = .overflow, .next = try L.resumeOff(line_start, line_skip, end) };
                    break :lines;
                }
            }
            if (pending) |p| {
                result = p;
                break :lines;
            }
            if (i == line_start) i += 1;
        }
        // Lines run from the left, or from the right edge for rl-tb.
        const content_w = if (mode.force_w orelse n.w) |fw| @max(0, fw - m.horizontal()) else cw;
        for (kids.items) |b| b.x = if (rl) m.l + content_w - b.x - b.w else m.l + b.x;
        if (lead_box) |lb| {
            lb.x = m.l;
            lb.y = m.t;
            try kids.insert(L.a, 0, lb);
        }
        return L.finish(n, kids.items, cw, y, inner_w, mode, chain, start, result);
    }

    /// A table row: each child in the next columns, all as tall as the
    /// tallest; cells after one spanning the remaining columns are not shown.
    fn flowRow(L: *Layouter, n: *const Node, avail_w: f64, mode: Mode) Error!Frag {
        const m = n.margin;
        const cols = mode.columns orelse &.{};
        const chain = try L.ovfChain(n, mode.ovf);
        var kids: std.ArrayList(*Box) = .empty;
        var x: f64 = 0;
        var rh: f64 = 0;
        var col: usize = 0;
        for (n.children) |c| {
            if (!c.takesSpace()) continue;
            const span: usize = if (c.col_span < 0) (if (col < cols.len) cols.len - col else 1) else @intCast(c.col_span);
            var w: ?f64 = null;
            if (col < cols.len) {
                var sum: f64 = 0;
                for (cols[col..@min(col + span, cols.len)]) |cv| sum += @max(0, cv);
                w = sum;
            }
            col +|= span;
            const fr = try L.layoutNode(c, null, w orelse @max(0, avail_w - m.horizontal() - x), inf, .{ .force_w = w, .depth = mode.depth + 1, .ovf = chain });
            if (fr.box) |b| {
                b.x = x;
                b.y = m.t;
                x += b.w;
                rh = @max(rh, b.h);
                try kids.append(L.a, b);
            }
            if (c.col_span < 0) break;
        }
        for (kids.items) |b| {
            if (b.node.rotate == 0) b.h = rh;
            b.x = if (n.layout == .rl_row) m.l + x - b.x - b.w else m.l + b.x;
        }
        return L.finish(n, kids.items, x, rh, x, mode, chain, null, .{});
    }

    /// A table's column widths: those it gives, the others (-1, or past
    /// the end of the list) as wide as their widest cell.
    fn tableColumns(L: *Layouter, n: *const Node, inner_w: f64, mode: Mode) Error!?[]const f64 {
        var count = n.columns.len;
        for (n.children) |r| {
            if (!r.takesSpace() or !isRow(r)) continue;
            var k: usize = 0;
            for (r.children) |cell| {
                if (!cell.takesSpace()) continue;
                if (cell.col_span < 0) {
                    k += 1;
                    break;
                }
                k +|= @intCast(cell.col_span);
            }
            count = @max(count, k);
        }
        if (count == 0) return null;
        count = @min(count, max_columns);
        const cols = try L.a.alloc(f64, count);
        for (cols, 0..) |*c, j| c.* = if (j < n.columns.len) n.columns[j] else -1;
        var auto = false;
        for (cols) |c| if (c < 0) {
            auto = true;
        };
        if (!auto) return cols;
        const widest = try L.a.alloc(f64, cols.len);
        @memset(widest, 0);
        for (n.children) |r| {
            if (!r.takesSpace() or !isRow(r)) continue;
            var col: usize = 0;
            for (r.children) |cell| {
                if (!cell.takesSpace()) continue;
                if (col >= cols.len) break;
                const span: usize = if (cell.col_span < 0) cols.len - col else @intCast(cell.col_span);
                if (span == 1 and cols[col] < 0) {
                    const fr = try L.layoutNode(cell, null, inner_w, inf, .{ .depth = mode.depth + 2 });
                    if (fr.box) |b| widest[col] = @max(widest[col], b.w);
                }
                col +|= span;
                if (cell.col_span < 0) break;
            }
        }
        for (cols, widest) |*c, wv| if (c.* < 0) {
            c.* = wv;
        };
        return cols;
    }

    fn fieldBox(L: *Layouter, n: *const Node, avail_w: f64, force_w: ?f64) Error!*Box {
        var w = force_w orelse n.w;
        var h = n.h;
        if (w == null or h == null) {
            const nat = try L.fieldNatural(n, w, avail_w);
            if (w == null) w = grow(nat[0], n.min_w, n.max_w);
            if (h == null) h = grow(nat[1], n.min_h, n.max_h);
        }
        return L.newBox(n, w.?, h.?, &.{});
    }

    /// A field's natural size: its caption and widget.
    fn fieldNatural(L: *Layouter, n: *const Node, fixed_w: ?f64, avail_w: f64) Error![2]f64 {
        const look = n.look.?;
        const fm = n.margin;
        const outer = @max(0, (fixed_w orelse avail_w) - fm.horizontal());
        var cap_w: f64 = 0;
        var cap_h: f64 = 0;
        var placement: Placement = .left;
        if (look.caption) |cap| if (cap.presence == .visible or cap.presence == .invisible) {
            placement = cap.placement;
            const side = placement != .top and placement != .bottom;
            const wrap: f64 = if (side) (cap.reserve orelse outer) else outer;
            const tb = try captionText(L.a, &cap, @max(0, wrap - cap.margin.horizontal()));
            cap_w = tb.w + cap.margin.horizontal();
            cap_h = if (cap.text.len > 0) tb.h + cap.margin.vertical() else 0;
            if (cap.reserve) |r| {
                if (side) cap_w = r else cap_h = r;
            }
            if (cap.text.len == 0 and cap.reserve == null) {
                cap_w = 0;
                cap_h = 0;
            }
        };
        if (look.ui == .button) return .{ cap_w + fm.horizontal(), cap_h + fm.vertical() };
        var ui_w: f64 = 0;
        var ui_h: f64 = 0;
        switch (look.ui) {
            .check, .radio => {
                ui_w = look.check.size;
                ui_h = look.check.size;
            },
            else => {
                const side_cap = if (placement == .top or placement == .bottom) 0 else cap_w;
                const wrap: ?f64 = if (look.multi_line and fixed_w != null) @max(0, outer - side_cap - look.ui_margin.horizontal()) else null;
                const tb = try nodeText(L.a, n, n.text(), wrap);
                ui_w = tb.w;
                ui_h = if (n.hasText()) tb.h else look.font.size;
            },
        }
        if (look.ui_border) |ub| {
            ui_w += ub.edges[1].thickness + ub.edges[3].thickness;
            ui_h += ub.edges[0].thickness + ub.edges[2].thickness;
        }
        ui_w += look.ui_margin.horizontal();
        ui_h += look.ui_margin.vertical();
        var w: f64 = undefined;
        var h: f64 = undefined;
        switch (placement) {
            .top, .bottom => {
                w = @max(cap_w, ui_w);
                h = cap_h + ui_h;
            },
            else => {
                w = cap_w + ui_w;
                h = @max(cap_h, ui_h);
            },
        }
        return .{ w + fm.horizontal(), h + fm.vertical() };
    }

    fn drawBox(L: *Layouter, n: *const Node, avail_w: f64, force_w: ?f64) Error!*Box {
        var w = force_w orelse n.w;
        var h = n.h;
        if (w == null or h == null) {
            const look = n.look.?;
            var nat: [2]f64 = .{ 0, 0 };
            if (look.content == .text) {
                const m = n.margin;
                const wrap = @max(0, (w orelse (n.max_w orelse avail_w)) - m.horizontal());
                const tb = try nodeText(L.a, n, look.content.text, wrap);
                nat = .{ tb.w + m.horizontal(), tb.h + m.vertical() };
            }
            if (w == null) w = grow(nat[0], n.min_w, n.max_w);
            if (h == null) h = grow(nat[1], n.min_h, n.max_h);
        }
        return L.newBox(n, w.?, h.?, &.{});
    }

    // Pages

    /// A page area a break or overflow may go to (not one only for blank pages).
    fn findPage(L: *const Layouter, target: ?[]const u8) ?usize {
        const t = targetName(target orelse return null);
        for (L.areas, 0..) |pa, i| if (pa.id) |id| if (eql(id, t.text) and pa.blank != .blank) return i;
        if (t.id_only) return null;
        for (L.areas, 0..) |pa, i| if (pa.name) |nm| if (eql(nm, t.text) and pa.blank != .blank) return i;
        return null;
    }

    fn findContentArea(L: *const Layouter, target: ?[]const u8) ?[2]usize {
        const t = targetName(target orelse return null);
        for (L.areas, 0..) |pa, i| for (pa.areas, 0..) |ca, j| if (ca.id) |id| if (eql(id, t.text)) return .{ i, j };
        if (t.id_only) return null;
        // On the current page first.
        if (L.cur_page < L.areas.len) for (L.areas[L.cur_page].areas, 0..) |ca, j| if (ca.name) |nm| if (eql(nm, t.text)) return .{ L.cur_page, j };
        for (L.areas, 0..) |pa, i| for (pa.areas, 0..) |ca, j| if (ca.name) |nm| if (eql(nm, t.text)) return .{ i, j };
        return null;
    }

    /// Whether a break moves the content after it to another content area.
    fn wantBreak(L: *const Layouter, b: Break) bool {
        switch (b.kind) {
            .auto => return false,
            .page_area => {
                if (b.start_new) return true;
                if (b.parity != .any and numberParity(L.page_number) != b.parity) return true;
                const t = L.findPage(b.target) orelse return false;
                return t != L.cur_page;
            },
            .content_area => {
                if (b.start_new) return true;
                const t = L.findContentArea(b.target) orelse return false;
                return t[0] != L.cur_page or t[1] != L.cur_area;
            },
        }
    }

    fn breakTarget(L: *const Layouter, b: Break) Target {
        switch (b.kind) {
            .page_area => return .{ .page = .{ .page = L.findPage(b.target), .parity = b.parity } },
            .content_area => return L.areaTarget(L.findContentArea(b.target)),
            .auto => return .next_area,
        }
    }

    fn areaTarget(L: *const Layouter, t: ?[2]usize) Target {
        const ca = t orelse return .next_area;
        if (ca[0] == L.cur_page and ca[1] > L.cur_area) return .{ .area = ca[1] };
        return .{ .page = .{ .page = ca[0], .area = ca[1] } };
    }

    fn overflowTarget(L: *const Layouter) Target {
        if (L.new_page) return .{ .page = .{} };
        const t = L.overflow_target orelse return .next_area;
        if (L.findContentArea(t)) |ca| return L.areaTarget(ca);
        if (L.findPage(t)) |p| return .{ .page = .{ .page = p } };
        return .next_area;
    }

    /// The page area's own content, positioned on the page.
    fn master(L: *Layouter, pa: *const PageArea) Error!?*const Box {
        const fr = try L.layoutNode(pa.node, null, pa.w, inf, .{});
        return fr.box;
    }

    /// The form's content on a page of page area `pa`, from content area
    /// `start_area` on, going on from `from`.
    fn layPage(L: *Layouter, root: *const Node, pa: usize, from: ?*const Resume, start_area: usize) Error!PageRun {
        const area = &L.areas[pa];
        var content: std.ArrayList(Placed) = .empty;
        var res = from;
        var ca = start_area;
        L.cur_page = pa;
        // A positioned root is kept whole unless it says otherwise.
        const whole_root = (root.layout == .position or isRow(root)) and root.intact(.position) != .none;
        while (ca < area.areas.len) {
            L.cur_area = ca;
            L.area_empty = true;
            L.overflow_target = null;
            L.overflow_owned = false;
            L.new_page = false;
            L.placed.clearRetainingCapacity();
            const c = area.areas[ca];
            const fr = try L.layoutNode(root, res, c.w, if (whole_root) inf else c.h, .{ .split = true });
            if (fr.box) |b| {
                b.x = 0;
                b.y = 0;
                try content.append(L.a, .{ .x = c.x, .y = c.y, .box = b });
            }
            if (fr.status == .done) return .{ .content = content.items, .finished = true };
            res = fr.next;
            const t = if (fr.status == .brk) L.breakTarget(fr.brk.?) else L.overflowTarget();
            switch (t) {
                .next_area => ca += 1,
                .area => |j| ca = j,
                .page => |p| return .{ .content = content.items, .finished = false, .next = res, .target = p },
            }
        }
        return .{ .content = content.items, .finished = false, .next = res };
    }

    fn areaIndex(L: *const Layouter, p: *const PageArea) usize {
        return (@intFromPtr(p) - @intFromPtr(L.areas.ptr)) / @sizeOf(PageArea);
    }

    fn blankPage(L: *Layouter, pages: *std.ArrayList(Page), pa: usize, masters: []const ?*const Box, opts: Options) Error!bool {
        if (pages.items.len >= opts.max_pages) return false;
        const area = &L.areas[pa];
        try pages.append(L.a, .{ .area = area, .w = area.w, .h = area.h, .master = masters[pa], .blank = true });
        return true;
    }

    /// Blank pages for the minimum occurrences of page areas `from` up to
    /// (not including) `to` (ordered pagination, going forward).
    fn fillMin(L: *Layouter, pages: *std.ArrayList(Page), seq: *Seq, from: usize, to: usize, masters: []const ?*const Box, opts: Options) Error!void {
        if (to <= from) return;
        for (from..to) |j| while (seq.uses[j] < L.areas[j].min) {
            if (!try L.blankPage(pages, j, masters, opts)) return;
            seq.uses[j] += 1;
        };
    }

    fn paginate(L: *Layouter, root: *const Node, opts: Options, set_min: usize, set_max: ?usize) Error![]const Page {
        var pages: std.ArrayList(Page) = .empty;
        var seq = try Seq.init(L.a, L.areas, L.strategy);
        seq.set_max = set_max;
        const masters = try L.a.alloc(?*const Box, L.areas.len);
        for (L.areas, masters) |*pa, *mb| mb.* = try L.master(pa);
        const content_areas = for (L.areas) |area| {
            if (area.areas.len > 0) break true;
        } else false;
        if (!content_areas) {
            // Nowhere for the form's content: a page per page area, of its own content.
            for (L.areas[0..@min(L.areas.len, opts.max_pages)], masters[0..@min(L.areas.len, opts.max_pages)]) |*area, m|
                try pages.append(L.a, .{ .area = area, .w = area.w, .h = area.h, .master = m });
            return pages.items;
        }
        // A break before the root, or before its first child, picks the first page area.
        var first_break = root.before;
        for (root.children) |c| if (c.takesSpace()) {
            if (c.added and c.before == null) continue;
            if (first_break == null) first_break = c.before;
            break;
        };
        var pa = seq.first();
        if (first_break) |b| if (b.kind == .page_area) if (L.findPage(b.target)) |p| {
            pa = p;
        };
        seq.use(pa);
        var res: ?*const Resume = null;
        var start_area: usize = 0;
        var stalled: usize = 0;
        var limited = false;
        // Where the last page with content began, to lay it out again on
        // the page area for the last (or only) page.
        var last: ?struct { index: usize, from: ?*const Resume, area: usize, uses: std.AutoHashMapUnmanaged(UseKey, usize) } = null;
        while (true) {
            if (pages.items.len >= opts.max_pages) {
                try L.note("the form has more than {d} pages: the rest is left out", .{opts.max_pages});
                limited = true;
                break;
            }
            L.page_number = pages.items.len + 1;
            const uses = if (L.strategy == .ordered) L.uses else try L.uses.clone(L.a);
            const run = try L.layPage(root, pa, res, start_area);
            const area = &L.areas[pa];
            if (area.areas.len == 0) {
                // A page of its own content only (a cover page, say).
                try pages.append(L.a, .{ .area = area, .w = area.w, .h = area.h, .master = masters[pa] });
                stalled += 1;
                if (stalled > 8) {
                    try L.note("the form's page areas have no content areas for its content: the rest is left out", .{});
                    break;
                }
            } else if (run.content.len > 0) {
                last = .{ .index = pages.items.len, .from = res, .area = start_area, .uses = uses };
                try pages.append(L.a, .{ .area = area, .w = area.w, .h = area.h, .master = masters[pa], .content = run.content });
                stalled = 0;
            } else {
                // Nothing went on this page (a break at its top): it is not used.
                seq.unuse(pa);
                stalled += 1;
                if (stalled > 8) {
                    try L.note("the form's content does not fit its page areas: the rest is left out", .{});
                    break;
                }
            }
            if (run.finished) break;
            res = run.next;
            start_area = 0;
            const t = run.target orelse {
                pa = seq.next(pages.items.len + 1);
                continue;
            };
            // The page the content goes on next may need a parity: a blank page first.
            var want = t.parity;
            if (want == .any and L.strategy == .duplex) if (t.page) |p| {
                want = L.areas[p].parity;
            };
            if (want != .any and numberParity(pages.items.len + 1) != want) {
                if (seq.filler(pages.items.len + 1, t.page)) |f| _ = try L.blankPage(&pages, f, masters, opts);
            }
            if (t.page) |p| {
                if (L.strategy == .ordered) try L.fillMin(&pages, &seq, seq.cur, p, masters, opts);
                pa = p;
                seq.use(p);
            } else pa = seq.next(pages.items.len + 1);
            start_area = t.area;
        }
        if (pages.items.len == 0 and L.areas.len > 0) {
            try pages.append(L.a, .{ .area = &L.areas[0], .w = L.areas[0].w, .h = L.areas[0].h, .master = masters[0] });
            return pages.items;
        }
        if (limited) return pages.items;
        switch (L.strategy) {
            .ordered => {
                // The minimum occurrences of the page areas not reached,
                // and of the page set.
                try L.fillMin(&pages, &seq, seq.cur, L.areas.len, masters, opts);
                while (seq.set_uses < set_min and pages.items.len < opts.max_pages) {
                    seq.set_uses += 1;
                    @memset(seq.uses, 0);
                    try L.fillMin(&pages, &seq, 0, L.areas.len, masters, opts);
                }
            },
            .simplex, .duplex => {
                if (last) |lp| if (lp.index + 1 == pages.items.len) try L.lastPage(&pages, root, lp.index, lp.from, lp.area, lp.uses, masters, opts);
                // Duplex: a blank back for the last sheet.
                if (L.strategy == .duplex and pages.items.len % 2 == 1) if (seq.pick(pages.items.len + 1, true)) |f| {
                    _ = try L.blankPage(&pages, f, masters, opts);
                };
            },
        }
        return pages.items;
    }

    /// XFA 3.3 "Termination processing": the last page laid out again on
    /// the page area for the only page, or for the last one; when it does
    /// not fit there (or the page areas differ), a blank last page after it.
    fn lastPage(L: *Layouter, pages: *std.ArrayList(Page), root: *const Node, index: usize, from: ?*const Resume, start_area: usize, uses: std.AutoHashMapUnmanaged(UseKey, usize), masters: []const ?*const Box, opts: Options) Error!void {
        const cur = L.areaIndex(pages.items[index].area);
        const count = pages.items.len;
        if (count == 1) if (L.areaAt(.only)) |only| {
            if (only != cur) if (try L.redo(root, only, from, start_area, uses, index)) |pg| {
                pages.items[index] = pg;
            };
            return;
        };
        const li = L.areaAt(.last) orelse return;
        if (li == cur) return;
        const ca = &L.areas[cur];
        const la = &L.areas[li];
        const parity_ok = L.strategy != .duplex or la.parity == .any or la.parity == numberParity(count);
        if (ca.areas.len == la.areas.len and ca.position != .first and ca.position != .last and parity_ok) {
            if (try L.redo(root, li, from, start_area, uses, index)) |pg| {
                pages.items[index] = pg;
                return;
            }
        }
        _ = try L.blankPage(pages, li, masters, opts);
    }

    fn areaAt(L: *const Layouter, pos: PagePosition) ?usize {
        for (L.areas, 0..) |pa, j| if (pa.position == pos) return j;
        return null;
    }

    /// A page laid out again on page area `pa`; null when the content
    /// does not all fit on it.
    fn redo(L: *Layouter, root: *const Node, pa: usize, from: ?*const Resume, start_area: usize, uses: std.AutoHashMapUnmanaged(UseKey, usize), index: usize) Error!?Page {
        const kept = L.uses;
        L.uses = try uses.clone(L.a);
        L.page_number = index + 1;
        const run = try L.layPage(root, pa, from, start_area);
        if (!run.finished or run.content.len == 0) {
            L.uses = kept;
            return null;
        }
        const area = &L.areas[pa];
        return .{ .area = area, .w = area.w, .h = area.h, .master = try L.master(area), .content = run.content };
    }
};

fn grow(content: f64, min: f64, max: ?f64) f64 {
    var v = @max(content, min);
    if (max) |m| v = @min(v, @max(m, min));
    return v;
}

fn fits(h: f64, space: f64) bool {
    return h <= space + fit_tolerance;
}

const TargetName = struct { text: []const u8, id_only: bool };

/// "#id", "Name", or a SOM path ("form1.#pageSet[0].Page2[0]") by its last name.
fn targetName(s: []const u8) TargetName {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len > 0 and t[0] == '#') return .{ .text = t[1..], .id_only = true };
    var last = t;
    if (std.mem.lastIndexOfScalar(u8, t, '.')) |dot| last = t[dot + 1 ..];
    if (std.mem.indexOfScalar(u8, last, '[')) |br| last = last[0..br];
    return .{ .text = last, .id_only = false };
}

/// Which page area each page uses.
const Seq = struct {
    areas: []const PageArea,
    uses: []usize,
    cur: usize = 0,
    strategy: Strategy = .ordered,
    set_max: ?usize = null,
    set_uses: usize = 1,

    fn init(a: Allocator, areas: []const PageArea, strategy: Strategy) Error!Seq {
        const uses = try a.alloc(usize, areas.len);
        @memset(uses, 0);
        return .{ .areas = areas, .uses = uses, .strategy = strategy };
    }

    fn usable(s: *const Seq, j: usize) bool {
        return if (s.areas[j].max) |m| s.uses[j] < m else true;
    }

    fn use(s: *Seq, j: usize) void {
        s.cur = j;
        s.uses[j] +|= 1;
    }

    fn unuse(s: *Seq, j: usize) void {
        if (s.uses[j] > 0) s.uses[j] -= 1;
    }

    /// The page area of the first page.
    fn first(s: *const Seq) usize {
        if (s.strategy == .ordered) return 0;
        return s.pick(1, false) orelse s.fallback(1);
    }

    /// The page area of page `number` (1-based).
    fn next(s: *Seq, number: usize) usize {
        if (s.strategy != .ordered) {
            const j = s.pick(number, false) orelse s.fallback(number);
            s.use(j);
            return j;
        }
        if (s.usable(s.cur)) {
            s.use(s.cur);
            return s.cur;
        }
        for (s.cur + 1..s.areas.len) |j| if (s.usable(j)) {
            s.use(j);
            return j;
        };
        // The page set again, as its occur allows.
        if (s.set_max == null or s.set_uses < s.set_max.?) {
            s.set_uses += 1;
            @memset(s.uses, 0);
            for (0..s.areas.len) |j| if (s.usable(j)) {
                s.use(j);
                return j;
            };
        }
        // Every page area used up: the last one goes on.
        s.use(s.cur);
        return s.cur;
    }

    /// simplexPaginated, duplexPaginated: the first page area that matches
    /// page `number`'s position (first or not), parity (always odd for
    /// simplex) and whether it is blank (XFA 3.3 "Page selection").
    fn pick(s: *const Seq, number: usize, blank: bool) ?usize {
        const parity: Parity = if (s.strategy == .simplex) .odd else numberParity(number);
        for (s.areas, 0..) |pa, j| {
            const pos_ok = switch (pa.position) {
                .any => true,
                .first => number <= 1,
                .rest => number > 1,
                .last, .only => false,
            };
            const parity_ok = pa.parity == .any or pa.parity == parity;
            const blank_ok = pa.blank == .any or (pa.blank == .blank) == blank;
            if (pos_ok and parity_ok and blank_ok) return j;
        }
        return null;
    }

    /// No page area matches (a form error): one that matches the most.
    fn fallback(s: *const Seq, number: usize) usize {
        const parity: Parity = if (s.strategy == .simplex) .odd else numberParity(number);
        for (s.areas, 0..) |pa, j| if (pa.position != .last and pa.position != .only and (pa.parity == .any or pa.parity == parity)) return j;
        for (s.areas, 0..) |pa, j| if (pa.position != .last and pa.position != .only) return j;
        return 0;
    }

    /// The page area of a blank page `number` that gives the next one the
    /// parity it needs; null: none may be blank.
    fn filler(s: *Seq, number: usize, target: ?usize) ?usize {
        if (s.strategy != .ordered) return s.pick(number, true);
        if (target) |t| {
            s.use(t);
            return t;
        }
        return s.next(number);
    }
};

// Page sets

/// Paper sizes by `stock` name (short x long side, points).
fn stockSize(stock: []const u8) [2]f64 {
    const sizes = [_]struct { []const u8, f64, f64 }{
        .{ "letter", 612, 792 },    .{ "legal", 612, 1008 },    .{ "ledger", 792, 1224 },
        .{ "tabloid", 792, 1224 },  .{ "executive", 522, 756 }, .{ "a3", 841.89, 1190.55 },
        .{ "a4", 595.28, 841.89 },  .{ "a5", 419.53, 595.28 },  .{ "a6", 297.64, 419.53 },
        .{ "b4", 708.66, 1000.63 }, .{ "b5", 498.9, 708.66 },   .{ "jisb4", 728.5, 1031.8 },
        .{ "jisb5", 515.9, 728.5 },
    };
    for (sizes) |s| if (std.ascii.eqlIgnoreCase(stock, s[0])) return .{ s[1], s[2] };
    return .{ 612, 792 };
}

fn pageArea(b: *Builder, v: *const xfa.ViewNode, ordered: bool) Error!PageArea {
    const el = v.el;
    const node = try b.view(v, 0, false);
    var pa: PageArea = .{ .node = node, .name = nonEmpty(el.attr("name")), .id = nonEmpty(el.attr("id")) };
    if (el.child("medium")) |med| {
        const stock = stockSize(med.attr("stock") orelse "letter");
        var w = positive(measure(med.attr("short"))) orelse stock[0];
        var h = positive(measure(med.attr("long"))) orelse stock[1];
        if (eql(med.attr("orientation") orelse "", "landscape")) std.mem.swap(f64, &w, &h);
        pa.w = std.math.clamp(w, 1, 14_400);
        pa.h = std.math.clamp(h, 1, 14_400);
    }
    var areas: std.ArrayList(ContentArea) = .empty;
    for (el.children.items) |c| {
        if (!c.is(null, "contentArea")) continue;
        if (areas.items.len >= 64) break;
        const x = measure(c.attr("x")) orelse 0;
        const y = measure(c.attr("y")) orelse 0;
        try areas.append(b.a, .{
            .x = x,
            .y = y,
            .w = std.math.clamp(nonNeg(measure(c.attr("w"))) orelse pa.w - x, 0, 14_400),
            .h = std.math.clamp(nonNeg(measure(c.attr("h"))) orelse pa.h - y, 0, 14_400),
            .name = nonEmpty(c.attr("name")),
            .id = nonEmpty(c.attr("id")),
        });
    }
    pa.areas = areas.items;
    // Occurrences count in ordered pagination only; a page area without
    // content areas may not repeat without limit.
    if (ordered) if (el.child("occur")) |o| {
        const min = parseInt(o.attr("min"));
        if (min) |mn| pa.min = @intCast(std.math.clamp(mn, 0, 1000));
        if (parseInt(o.attr("max"))) |m| {
            pa.max = if (m < 0) null else @intCast(@max(@min(m, 1 << 30), 1));
        } else if (min) |mn| {
            pa.max = @intCast(std.math.clamp(mn, 1, 1 << 30));
        }
    };
    const pos = el.attr("pagePosition") orelse "any";
    pa.position = if (eql(pos, "first")) .first else if (eql(pos, "last")) .last else if (eql(pos, "only")) .only else if (eql(pos, "rest")) .rest else .any;
    const par = el.attr("oddOrEven") orelse "any";
    pa.parity = if (eql(par, "odd")) .odd else if (eql(par, "even")) .even else .any;
    const bl = el.attr("blankOrNotBlank") orelse "any";
    pa.blank = if (eql(bl, "blank")) .blank else if (eql(bl, "notBlank")) .not_blank else .any;
    return pa;
}

fn collectPageAreas(b: *Builder, set: *const xfa.ViewNode, ordered: bool, out: *std.ArrayList(PageArea), depth: usize) Error!void {
    if (depth > 16) return;
    for (set.children) |c| switch (c.kind) {
        .page_area => if (out.items.len < 1000) try out.append(b.a, try pageArea(b, c, ordered)),
        .page_set => try collectPageAreas(b, c, ordered, out, depth + 1),
        else => {},
    };
}

/// Lay out the form: its pages, and what is on each.
pub fn layout(a0: Allocator, view: xfa.View, opts: Options) Error!Result {
    // What the layout allocates counts against the form's memory limit
    // (xfa.max_bytes), checked with the node and work limits.
    const a = view.allocator(a0);
    var notes: std.ArrayList([]const u8) = .empty;
    var b: Builder = .{ .a = a, .notes = &notes, .template = view.template, .form_view = view };
    if (opts.fonts) |book| b.faces = .{ .ctx = book, .face = bookFace };
    const embeds = try a.create(Embeds);
    embeds.* = .{ .a = a, .root = view.root };
    b.embeds = embeds;
    const root = try b.view(view.root, 0, false);
    var areas: std.ArrayList(PageArea) = .empty;
    var set_min: usize = 0;
    var set_max: ?usize = null;
    var strategy: Strategy = .ordered;
    for (view.root.children) |c| if (c.kind == .page_set) {
        const rel = c.el.attr("relation") orelse "orderedOccurrence";
        strategy = if (eql(rel, "simplexPaginated")) .simplex else if (eql(rel, "duplexPaginated")) .duplex else .ordered;
        if (strategy == .ordered) if (c.el.child("occur")) |o| {
            const min = parseInt(o.attr("min"));
            if (min) |m| set_min = @intCast(std.math.clamp(m, 0, 1000));
            // max defaults to min.
            if (parseInt(o.attr("max"))) |m| {
                set_max = if (m < 0) null else @intCast(std.math.clamp(m, 1, 1 << 30));
            } else if (min != null) set_max = @max(set_min, 1);
        };
        try collectPageAreas(&b, c, strategy == .ordered, &areas, 0);
        break;
    };
    if (areas.items.len == 0) {
        // No page set: letter paper with quarter-inch margins.
        const node = try b.a.create(Node);
        node.* = .{ .kind = .page_area, .el = view.root.el };
        const ca = try a.alloc(ContentArea, 1);
        ca[0] = .{ .x = 18, .y = 18, .w = 576, .h = 756 };
        try areas.append(a, .{ .node = node, .areas = ca });
    }
    var L: Layouter = .{ .a = a, .builder = &b, .areas = areas.items, .notes = notes, .strategy = strategy };
    b.notes = &L.notes;
    const pages = try L.paginate(root, opts, set_min, set_max);
    return .{ .pages = pages, .notes = L.notes.items };
}

// Checking the layout

/// The laid out form as JSON, to check the layout:
/// {"pages":[{"width":612,"height":792,"pageArea":"Page1","boxes":[
///   {"kind":"field","path":"form1.Order.Name","x":18,"y":18,"w":340.16,"h":22.68}, ...]}]}
/// Boxes are named containers, fields and draws, in points from the
/// page's top left corner (what they cover, when turned); a path joins
/// the names of the named containers around a node (page area content
/// starts below the page area). Pages added blank have "blank":true.
pub fn writeJson(res: Result, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var path: [1024]u8 = undefined;
    try w.writeAll("{\"pages\":[");
    for (res.pages, 0..) |p, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("\n{{\"width\":{d:.2},\"height\":{d:.2},", .{ p.w, p.h });
        if (p.blank) try w.writeAll("\"blank\":true,");
        try w.writeAll("\"pageArea\":");
        try jsonString(w, p.area.name orelse "");
        try w.writeAll(",\"boxes\":[");
        var first = true;
        if (p.master) |m| for (m.children) |c| try jsonBox(w, c, .{}, &path, 0, &first, 0);
        for (p.content) |pl| try jsonBox(w, pl.box, Affine.move(pl.x, pl.y), &path, 0, &first, 0);
        try w.writeAll("]}");
    }
    try w.writeAll("\n],\"notes\":[");
    for (res.notes, 0..) |n, i| {
        if (i > 0) try w.writeByte(',');
        try jsonString(w, n);
    }
    try w.writeAll("]}\n");
}

/// Page coordinates of a point in a box's frame: (a x + c y + e, b x + d y + f).
pub const Affine = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    pub fn move(x: f64, y: f64) Affine {
        return .{ .e = x, .f = y };
    }

    pub fn apply(t: Affine, x: f64, y: f64) [2]f64 {
        return .{ t.a * x + t.c * y + t.e, t.b * x + t.d * y + t.f };
    }

    /// t, after moving by (x, y) and turning `quarter` quarter turns.
    pub fn then(t: Affine, x: f64, y: f64, quarter: u2) Affine {
        const o = t.apply(x, y);
        const ux = turn(quarter, 1, 0);
        const uy = turn(quarter, 0, 1);
        return .{
            .a = t.a * ux[0] + t.c * ux[1],
            .b = t.b * ux[0] + t.d * ux[1],
            .c = t.a * uy[0] + t.c * uy[1],
            .d = t.b * uy[0] + t.d * uy[1],
            .e = o[0],
            .f = o[1],
        };
    }

    /// What rectangle x, y, w, h of the frame covers on the page.
    pub fn bounds(t: Affine, x: f64, y: f64, w: f64, h: f64) [4]f64 {
        var lo: [2]f64 = .{ inf, inf };
        var hi: [2]f64 = .{ -inf, -inf };
        for ([_][2]f64{ .{ x, y }, .{ x + w, y }, .{ x, y + h }, .{ x + w, y + h } }) |c| {
            const p = t.apply(c[0], c[1]);
            lo = .{ @min(lo[0], p[0]), @min(lo[1], p[1]) };
            hi = .{ @max(hi[0], p[0]), @max(hi[1], p[1]) };
        }
        return .{ lo[0], lo[1], hi[0] - lo[0], hi[1] - lo[1] };
    }
};

/// The frame a box's children are placed in.
pub fn childFrame(t: Affine, b: *const Box) Affine {
    if (b.node.rotate == 0) return t.then(b.x, b.y, 0);
    const o = turnedOrigin(b.node.rotate, b.w, b.h);
    return t.then(b.x + o[0], b.y + o[1], b.node.rotate);
}

fn jsonBox(w: *std.Io.Writer, b: *const Box, t: Affine, path: *[1024]u8, len: usize, first: *bool, depth: usize) std.Io.Writer.Error!void {
    if (depth > max_depth + 4) return;
    const n = b.node;
    var plen = len;
    if (n.name) |name| {
        if (plen > 0 and plen < path.len) {
            path[plen] = '.';
            plen += 1;
        }
        const take = @min(name.len, path.len - plen);
        @memcpy(path[plen..][0..take], name[0..take]);
        plen += take;
        const kind = switch (n.kind) {
            .subform, .page_area => "subform",
            .area => "area",
            .excl_group => "exclGroup",
            .field => "field",
            .draw => "draw",
        };
        if (!first.*) try w.writeByte(',');
        first.* = false;
        try w.print("\n{{\"kind\":\"{s}\",\"path\":", .{kind});
        try jsonString(w, path[0..plen]);
        const r = t.bounds(b.x, b.y, b.w, b.h);
        try w.print(",\"x\":{d:.2},\"y\":{d:.2},\"w\":{d:.2},\"h\":{d:.2}}}", .{ r[0], r[1], r[2], r[3] });
    }
    const ct = childFrame(t, b);
    for (b.children) |c| try jsonBox(w, c, ct, path, plen, first, depth + 1);
}

fn jsonString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        0...0x1F => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

// Tests

const testing = std.testing;
const Document = @import("document.zig").Document;

fn openFixture(gpa: Allocator, name: []const u8) !*Document {
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/xfa", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    const bytes = dir.readFileAlloc(io, name, gpa, .unlimited) catch return error.SkipZigTest;
    defer gpa.free(bytes);
    return Document.open(gpa, bytes, .{});
}

/// An XFA-only document of an XDP template.
fn xdpDoc(gpa: Allocator, template: []const u8) !*Document {
    const object = @import("object.zig");
    const doc = try Document.create(gpa);
    errdefer doc.deinit();
    const a = doc.allocator();
    const page = try object.Object.newDict(a);
    try page.dict.put(a, "MediaBox", try object.Object.rect(a, .{ 0, 0, 612, 792 }));
    try doc.setPages(&.{try doc.add(page)});
    const af = try object.Dict.create(a);
    try af.put(a, "Fields", try object.Object.newArray(a, &.{}));
    const xdp = try std.mem.concat(a, u8, &.{ "<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\"><template xmlns=\"http://www.xfa.org/schema/xfa-template/3.3/\">", template, "</template></xdp:xdp>" });
    try af.put(a, "XFA", .{ .ref = try doc.addStream(null, xdp) });
    try (try doc.catalog()).put(a, "AcroForm", .{ .dict = af });
    return doc;
}

/// A laid out form.
const Laid = struct {
    doc: *Document,
    arena: std.heap.ArenaAllocator,
    res: Result,

    fn fixture(name: []const u8) !*Laid {
        return init(try openFixture(testing.allocator, name), .{});
    }

    fn xdp(template: []const u8, opts: Options) !*Laid {
        return init(try xdpDoc(testing.allocator, template), opts);
    }

    fn init(doc: *Document, opts: Options) !*Laid {
        errdefer doc.deinit();
        const l = try testing.allocator.create(Laid);
        errdefer testing.allocator.destroy(l);
        l.doc = doc;
        l.arena = .init(testing.allocator);
        errdefer l.arena.deinit();
        const view = (try xfa.formView(l.doc, l.arena.allocator(), .{ .gpa = testing.allocator })) orelse return error.NoXfa;
        l.res = try layout(l.arena.allocator(), view, opts);
        return l;
    }

    fn deinit(l: *Laid) void {
        l.doc.deinit();
        l.arena.deinit();
        testing.allocator.destroy(l);
    }

    /// The `nth` box of the node named by `path` on page `page`
    /// (0-based), in page coordinates.
    fn find(l: *Laid, page: usize, path: []const u8, nth: usize) !?Rect {
        var json: std.Io.Writer.Allocating = .init(l.arena.allocator());
        try writeJson(.{ .pages = l.res.pages[page .. page + 1], .notes = &.{} }, &json.writer);
        const Parsed = struct { pages: []const struct { boxes: []const struct { path: []const u8, x: f64, y: f64, w: f64, h: f64 } } };
        const parsed = try std.json.parseFromSliceLeaky(Parsed, l.arena.allocator(), json.written(), .{ .ignore_unknown_fields = true });
        var n: usize = 0;
        for (parsed.pages[0].boxes) |b| if (eql(b.path, path)) {
            if (n == nth) return .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
            n += 1;
        };
        return null;
    }

    fn expectBox(l: *Laid, page: usize, path: []const u8, nth: usize, want: [4]f64) !void {
        const r = (try l.find(page, path, nth)) orelse {
            std.debug.print("no box {s}[{d}] on page {d}\n", .{ path, nth, page + 1 });
            return error.TestUnexpectedResult;
        };
        const got = [4]f64{ r.x, r.y, r.w, r.h };
        for (want, got) |w, g| if (@abs(w - g) > 0.02) {
            std.debug.print("{s}[{d}] page {d}: want {any}, got {any}\n", .{ path, nth, page + 1, want, got });
            return error.TestExpectedApproxEqAbs;
        };
    }

    fn missing(l: *Laid, page: usize, path: []const u8) !void {
        if (try l.find(page, path, 0) != null) return error.TestUnexpectedResult;
    }
};

test "measurements" {
    try testing.expectEqual(@as(?f64, 72), measure("1in"));
    try testing.expectEqual(@as(?f64, 72), measure("1"));
    try testing.expectApproxEqAbs(@as(f64, 72), measure("25.4mm").?, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 72), measure("2.54cm").?, 1e-9);
    try testing.expectEqual(@as(?f64, 12), measure(" 12pt "));
    try testing.expectEqual(@as(?f64, 1), measure("1000mp"));
    try testing.expectEqual(@as(?f64, -36), measure("-0.5in"));
    try testing.expectEqual(@as(?f64, null), measure("in"));
    try testing.expectEqual(@as(?f64, null), measure("12furlongs"));
    try testing.expectEqual(@as(?f64, null), measure(null));
    try testing.expectEqual(@as(?f64, max_coord), measure("99999999in"));
    try testing.expectEqual(@as(?f64, null), measure("1e3in"));
    try testing.expectEqual(@as(?f64, 10), measureIn("10", 1));
}

test "text wraps at spaces, and inside words too long for a line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const font: Font = .{ .metrics = &std14.helvetica, .size = 10 };
    // "aaaa" is 22.24pt wide in Helvetica 10pt.
    const tb = try layoutText(a, font, .{}, "aaaa aaaa aaaa", 50);
    try testing.expectEqual(@as(usize, 2), tb.lines.len);
    try testing.expectEqual(@as(usize, 9), tb.lines[0].items.len);
    try testing.expectEqual(@as(usize, 4), tb.lines[1].items.len);
    // The first line is the font size high, the next ones 1.2 times it.
    try testing.expectApproxEqAbs(@as(f64, 22), tb.h, 1e-9);
    const long = try layoutText(a, font, .{}, "aaaaaaaaaa", 20);
    try testing.expect(long.lines.len >= 3);
    for (long.lines) |ln| try testing.expect(ln.width <= 20);
    const paras = try layoutText(a, font, .{ .space_above = 2, .space_below = 3, .line_height = 15 }, "a\nb\r\nc", null);
    try testing.expectEqual(@as(usize, 3), paras.lines.len);
    try testing.expectApproxEqAbs(@as(f64, 2 + 10 + 15 + 15 + 3), paras.h, 1e-9);
    // Without font programs, characters WinAnsi lacks are drawn as '?'.
    try testing.expectEqual(@as(u32, 0x80), font.glyph(0x20AC).key);
    try testing.expectEqual(@as(u32, '?'), font.glyph(0x4E2D).key);
}

test "typefaces map to the Standard 14 fonts" {
    try testing.expectEqual(&std14.helvetica, faceMetrics("Arial", false, false));
    try testing.expectEqual(&std14.helvetica_bold, faceMetrics("Myriad Pro", true, false));
    try testing.expectEqual(&std14.times_italic, faceMetrics("Times New Roman", false, true));
    try testing.expectEqual(&std14.courier_boldoblique, faceMetrics("Courier New", true, true));
    try testing.expectEqual(&std14.helvetica, faceMetrics("Microsoft Sans Serif", false, false));
    try testing.expectEqual(&std14.zapfdingbats, faceMetrics("ZapfDingbats", false, false));
}

test "dynamic fixture: boxes as PDF.js lays them out" {
    const l = try Laid.fixture("dynamic.pdf");
    defer l.deinit();
    try testing.expectEqual(@as(usize, 1), l.res.pages.len);
    try testing.expectEqual(@as(f64, 612), l.res.pages[0].w);
    // Measured with scripts/xfa_layout.mjs (PDF.js 6.5).
    try l.expectBox(0, "form1", 0, .{ 18, 18, 576, 192.76 });
    try l.expectBox(0, "form1.Applicant", 0, .{ 18, 18, 576, 147.40 });
    try l.expectBox(0, "form1.Applicant.FullName", 0, .{ 18, 18, 340.16, 22.68 });
    try l.expectBox(0, "form1.Applicant.Age", 0, .{ 18, 40.68, 170.08, 22.68 });
    try l.expectBox(0, "form1.Applicant.Member", 0, .{ 18, 63.35, 170.08, 22.68 });
    try l.expectBox(0, "form1.Applicant.Plan", 0, .{ 18, 86.03, 340.16, 22.68 });
    try l.expectBox(0, "form1.Applicant.Languages", 0, .{ 18, 108.71, 255.12, 56.69 });
    try l.expectBox(0, "form1.Items.Item", 1, .{ 18, 188.08, 576, 22.68 });
    try l.expectBox(0, "form1.Items.Item.Quantity", 1, .{ 358.16, 188.08, 141.73, 22.68 });
}

test "table fixture: columns, spans and growth" {
    const l = try Laid.fixture("layout-table.pdf");
    defer l.deinit();
    try testing.expectEqual(@as(usize, 1), l.res.pages.len);
    // columnWidths "1in 3in -1": the last as wide as its widest cell (1.25in).
    try l.expectBox(0, "form1.Table.Head.H", 1, .{ 108, 36, 216, 18 });
    try l.expectBox(0, "form1.Table.Head.H", 2, .{ 324, 36, 90, 18 });
    try l.expectBox(0, "form1.Table.Row.Amount", 2, .{ 324, 97.2, 90, 21.6 });
    // colSpan 2, and the row as tall as its tallest cell.
    try l.expectBox(0, "form1.Table.Total.Label", 0, .{ 36, 118.8, 288, 28.8 });
    try l.expectBox(0, "form1.Table.Total.Sum", 0, .{ 324, 118.8, 90, 28.8 });
    // Three lines of 9pt text: 9 + 2 x 10.8.
    try l.expectBox(0, "form1.Wrapped", 0, .{ 36, 147.6, 144, 30.6 });
    try l.expectBox(0, "form1.Tall", 0, .{ 36, 178.2, 144, 36 });
    try l.expectBox(0, "form1.Narrow", 0, .{ 36, 214.2, 216, 21.6 });
    // maxH caps the box; its content runs over.
    try l.expectBox(0, "form1.Capped", 0, .{ 36, 235.8, 288, 36 });
    try l.expectBox(0, "form1.Capped.B", 3, .{ 144, 257.4, 108, 21.6 });
}

test "flow fixture: columns, page areas and breaks as PDF.js has them" {
    const l = try Laid.fixture("layout-flow.pdf");
    defer l.deinit();
    // Measured with scripts/xfa_layout.mjs (PDF.js 6.5).
    try testing.expectEqual(@as(usize, 3), l.res.pages.len);
    try testing.expectEqualStrings("First", l.res.pages[0].area.name.?);
    try testing.expectEqualStrings("Rest", l.res.pages[1].area.name.?);
    try l.expectBox(0, "Header", 0, .{ 36, 21.6, 540, 28.8 });
    try l.expectBox(0, "form1.Intro.Centre", 0, .{ 118.8, 104.4, 86.4, 21.6 });
    try l.expectBox(0, "form1.Intro.BottomRight", 0, .{ 194.4, 129.6, 86.4, 21.6 });
    try l.expectBox(0, "form1.Grid.Cell", 3, .{ 151.2, 201.6, 115.2, 21.6 });
    try l.expectBox(0, "form1.Mirror.Cell", 0, .{ 208.8, 244.8, 79.2, 21.6 });
    try l.expectBox(0, "form1.List.Entry", 3, .{ 36, 352.8, 252, 28.8 });
    try l.expectBox(0, "form1.List.Entry", 4, .{ 324, 72, 252, 28.8 });
    try l.expectBox(1, "form1.List.Entry", 0, .{ 36, 36, 252, 28.8 });
    try l.expectBox(1, "Footer", 0, .{ 36, 748.8, 540, 21.6 });
    try l.expectBox(2, "form1.Notes.Last", 0, .{ 36, 93.6, 144, 21.6 });
}

test "what scripts change takes the place of the template's" {
    const l = try Laid.xdp(
        \\<subform name="f" layout="tb"><pageSet><pageArea name="P"><contentArea w="500pt" h="500pt"/></pageArea></pageSet>
        \\ <field name="A" w="100pt" h="20pt"><font typeface="Helvetica"/><caption reserve="40pt"><value><text>Old</text></value></caption>
        \\  <event activity="initialize"><script contentType="application/x-javascript">
        \\   this.caption.value.text.value = "New"; this.fillColor = "255,0,0"; this.w = "150pt";
        \\   this.font.typeface = "Times New Roman"; this.para.hAlign = "right";</script></event></field>
        \\ <field name="B" w="10pt" h="10pt"><event activity="initialize"><script contentType="application/x-javascript">this.presence = "hidden";</script></event></field>
        \\ <field name="C" w="10pt" h="10pt"/>
        \\</subform>
    , .{});
    defer l.deinit();
    try l.expectBox(0, "f.A", 0, .{ 0, 0, 150, 20 });
    try l.missing(0, "f.B");
    try l.expectBox(0, "f.C", 0, .{ 0, 20, 10, 10 });
    const a = l.res.pages[0].content[0].box.children[0].node;
    const look = a.look.?;
    try testing.expectEqualStrings("New", look.caption.?.text);
    try testing.expectEqual(Color{ 1, 0, 0 }, look.border.?.fill.?.color);
    try testing.expectEqual(&std14.times_roman, look.font.metrics);
    try testing.expectEqual(HAlign.right, look.para.h_align);
    // The template itself is unchanged.
    try testing.expectEqualStrings("Old", try contentText(l.arena.allocator(), a.view.?.el.child("caption").?.child("value")));
}

test "properties go in copies of the elements on their path" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try xml.parse(a,
        \\<field w="1in"><border><edge thickness="1pt"/><edge/></border><caption><value><exData>rich</exData></value></caption></field>
    );
    const el = doc.root().?;
    const got = try withProps(a, el, &.{
        .{ "border.edge.color.value", "0,0,255" },
        .{ "caption.value.text.value", "plain" },
        .{ "margin.topInset", "2pt" },
        .{ "w", "2in" },
        .{ "w", "3in" },
        .{ "a..b", "ignored" },
    });
    try testing.expectEqualStrings("3in", got.attr("w").?);
    try testing.expectEqualStrings("1in", el.attr("w").?);
    const bd = parseBorder(got.child("border")).?;
    for (bd.edges) |e| try testing.expectEqual(Color{ 0, 0, 1 }, e.color);
    try testing.expectEqual(@as(f64, 1), bd.edges[0].thickness);
    try testing.expectEqualStrings("plain", try contentText(a, got.child("caption").?.child("value")));
    try testing.expectEqual(@as(f64, 2), parseInsets(got.child("margin")).t);
    try testing.expect(el.child("margin") == null);
    try testing.expectEqualStrings("rich", try contentText(a, el.child("caption").?.child("value")));
}

const page_set =
    \\<pageSet><pageArea name="P"><medium short="600pt" long="800pt"/><contentArea x="10pt" y="20pt" w="500pt" h="700pt"/></pageArea></pageSet>
;

test "positioned content and anchors" {
    const l = try Laid.xdp(
        \\<subform name="f" w="500pt" h="500pt">
    ++ page_set ++
        \\ <draw name="A" x="100pt" y="50pt" w="40pt" h="20pt" anchorType="middleCenter"/>
        \\ <field name="B" x="10pt" y="10pt" w="30pt" h="10pt"/>
        \\ <draw name="D" x="300pt" y="300pt" w="30pt" h="10pt" anchorType="bottomRight"/>
        \\ <subform name="S" x="200pt" y="300pt"><margin leftInset="5pt" topInset="6pt"/>
        \\  <field name="C" x="1pt" y="2pt" w="10pt" h="10pt"/></subform>
        \\</subform>
    , .{});
    defer l.deinit();
    try testing.expectEqual(@as(usize, 1), l.res.pages.len);
    try testing.expectEqual(@as(f64, 800), l.res.pages[0].h);
    try l.expectBox(0, "f", 0, .{ 10, 20, 500, 500 });
    try l.expectBox(0, "f.A", 0, .{ 90, 60, 40, 20 });
    try l.expectBox(0, "f.B", 0, .{ 20, 30, 30, 10 });
    try l.expectBox(0, "f.D", 0, .{ 280, 310, 30, 10 });
    // S grows to its content and margins.
    try l.expectBox(0, "f.S", 0, .{ 210, 320, 16, 18 });
    try l.expectBox(0, "f.S.C", 0, .{ 216, 328, 10, 10 });
}

test "tb flow runs over content areas, then pages" {
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(testing.allocator);
    try t.appendSlice(testing.allocator,
        \\<subform name="f" layout="tb"><pageSet><pageArea name="P">
        \\ <contentArea name="L" x="0pt" y="0pt" w="100pt" h="100pt"/><contentArea name="R" x="200pt" y="0pt" w="100pt" h="100pt"/>
        \\</pageArea></pageSet>
    );
    for (0..7) |_| try t.appendSlice(testing.allocator, "<field name=\"F\" w=\"50pt\" h=\"30pt\"/>");
    try t.appendSlice(testing.allocator, "</subform>");
    const l = try Laid.xdp(t.items, .{});
    defer l.deinit();
    try testing.expectEqual(@as(usize, 2), l.res.pages.len);
    try l.expectBox(0, "f.F", 0, .{ 0, 0, 50, 30 });
    try l.expectBox(0, "f.F", 2, .{ 0, 60, 50, 30 });
    try l.expectBox(0, "f.F", 3, .{ 200, 0, 50, 30 });
    try l.expectBox(0, "f.F", 5, .{ 200, 60, 50, 30 });
    try l.expectBox(1, "f.F", 0, .{ 0, 0, 50, 30 });
    // Each fragment of f is as tall as what it holds.
    try l.expectBox(0, "f", 0, .{ 0, 0, 50, 90 });
    try l.expectBox(1, "f", 0, .{ 0, 0, 50, 30 });
}

test "breaks, page area occur and overflow targets" {
    const l = try Laid.xdp(
        \\<subform name="f" layout="tb"><pageSet>
        \\ <pageArea name="A"><occur max="1"/><contentArea name="CA" w="100pt" h="100pt"/></pageArea>
        \\ <pageArea name="B" id="pb"><contentArea name="CB" w="100pt" h="100pt"/></pageArea>
        \\</pageSet>
        \\ <field name="X" w="10pt" h="10pt"/>
        \\ <subform name="S1" layout="tb"><breakBefore targetType="pageArea" target="#pb"/><field name="Y" w="10pt" h="10pt"/></subform>
        \\ <subform name="S2" layout="tb"><breakBefore targetType="pageArea" startNew="1"/><field name="Z" w="10pt" h="10pt"/>
        \\  <breakAfter targetType="contentArea" startNew="1"/></subform>
        \\ <subform name="S3" layout="tb"><break before="pageArea" startNew="1"/><field name="W" w="10pt" h="10pt"/></subform>
        \\</subform>
    , .{});
    defer l.deinit();
    try testing.expectEqual(@as(usize, 4), l.res.pages.len);
    try testing.expectEqualStrings("A", l.res.pages[0].area.name.?);
    try l.expectBox(0, "f.X", 0, .{ 0, 0, 10, 10 });
    try l.missing(0, "f.S1");
    try testing.expectEqualStrings("B", l.res.pages[1].area.name.?);
    try l.expectBox(1, "f.S1.Y", 0, .{ 0, 0, 10, 10 });
    // startNew: a new page of the current page area.
    try l.expectBox(2, "f.S2.Z", 0, .{ 0, 0, 10, 10 });
    // The break after S2 needs a new content area, the next page's; the
    // break before S3 a new page: the page between them stays empty, and
    // is left out.
    try l.expectBox(3, "f.S3.W", 0, .{ 0, 0, 10, 10 });
    try l.missing(3, "f.S2");
    try testing.expectEqualStrings("B", l.res.pages[3].area.name.?);
}

test "lr-tb and rl-tb lines, table columns and rows" {
    const l = try Laid.xdp(
        \\<subform name="f" layout="tb">
    ++ page_set ++
        \\ <subform name="LR" layout="lr-tb" w="100pt">
        \\  <field name="A" w="40pt" h="10pt"/><field name="A" w="40pt" h="12pt"/><field name="A" w="40pt" h="10pt"/></subform>
        \\ <subform name="RL" layout="rl-tb" w="100pt">
        \\  <field name="B" w="40pt" h="10pt"/><field name="B" w="40pt" h="10pt"/></subform>
        \\ <subform name="T" layout="table" columnWidths="50pt 30pt -1">
        \\  <subform name="R" layout="row"><field name="C" w="5pt" h="10pt"/><field name="C" h="15pt"/><field name="C" w="20pt" h="10pt"/></subform>
        \\  <subform name="R" layout="row"><field name="D" colSpan="2" h="10pt"/><field name="D" w="25pt" h="10pt"/></subform>
        \\ </subform>
        \\</subform>
    , .{});
    defer l.deinit();
    try l.expectBox(0, "f.LR", 0, .{ 10, 20, 100, 22 });
    try l.expectBox(0, "f.LR.A", 1, .{ 50, 20, 40, 12 });
    try l.expectBox(0, "f.LR.A", 2, .{ 10, 32, 40, 10 });
    try l.expectBox(0, "f.RL.B", 0, .{ 70, 42, 40, 10 });
    try l.expectBox(0, "f.RL.B", 1, .{ 30, 42, 40, 10 });
    // Rows: cells as wide as their columns (-1: the widest cell), all as tall as the tallest.
    try l.expectBox(0, "f.T.R.C", 0, .{ 10, 52, 50, 15 });
    try l.expectBox(0, "f.T.R.C", 1, .{ 60, 52, 30, 15 });
    try l.expectBox(0, "f.T.R.C", 2, .{ 90, 52, 25, 15 });
    try l.expectBox(0, "f.T.R.D", 0, .{ 10, 67, 80, 10 });
    try l.expectBox(0, "f.T.R", 1, .{ 10, 67, 105, 10 });
}

test "growth limits and presence" {
    const l = try Laid.xdp(
        \\<subform name="f" layout="tb">
    ++ page_set ++
        \\ <draw name="Tall" w="50pt" minH="30pt"><value><text>x</text></value></draw>
        \\ <draw name="Capped" w="10pt" maxH="12pt"><font typeface="Helvetica" size="10pt"/><value><text>a b c d e f</text></value></draw>
        \\ <subform name="Min" layout="tb" minW="80pt"><field name="E" w="10pt" h="10pt"/></subform>
        \\ <subform name="Max" layout="tb" maxW="20pt"><field name="E" w="10pt" h="10pt"/></subform>
        \\ <field name="Hidden" w="10pt" h="10pt" presence="hidden"/>
        \\ <field name="Inactive" w="10pt" h="10pt" presence="inactive"/>
        \\ <field name="Invisible" w="10pt" h="10pt" presence="invisible"/>
        \\ <field name="After" w="10pt" h="10pt"/>
        \\</subform>
    , .{});
    defer l.deinit();
    try l.expectBox(0, "f.Tall", 0, .{ 10, 20, 50, 30 });
    try l.expectBox(0, "f.Capped", 0, .{ 10, 50, 10, 12 });
    try l.expectBox(0, "f.Min", 0, .{ 10, 62, 80, 10 });
    try l.expectBox(0, "f.Max", 0, .{ 10, 72, 10, 10 });
    try l.missing(0, "f.Hidden");
    try l.missing(0, "f.Inactive");
    try l.expectBox(0, "f.Invisible", 0, .{ 10, 82, 10, 10 });
    try l.expectBox(0, "f.After", 0, .{ 10, 92, 10, 10 });
}

test "fields size to their captions and values" {
    const l = try Laid.xdp(
        \\<subform name="f" layout="tb">
    ++ page_set ++
        \\ <field name="Cap"><ui><textEdit/></ui><font typeface="Helvetica" size="10pt"/>
        \\  <caption reserve="30pt"><value><text>Name</text></value></caption><value><text>aaaa</text></value></field>
        \\ <field name="Top" w="100pt"><font typeface="Helvetica" size="10pt"/><margin topInset="1pt" bottomInset="1pt"/>
        \\  <caption placement="top"><font typeface="Helvetica" size="12pt"/><value><text>Above</text></value></caption></field>
        \\ <field name="Box"><ui><checkButton size="8pt"/></ui></field>
        \\</subform>
    , .{});
    defer l.deinit();
    // The reserve plus "aaaa" (22.24pt), one line high.
    try l.expectBox(0, "f.Cap", 0, .{ 10, 20, 52.24, 10 });
    // The caption's line (12pt) over an empty value line (10pt), and the margins.
    try l.expectBox(0, "f.Top", 0, .{ 10, 30, 100, 24 });
    try l.expectBox(0, "f.Box", 0, .{ 10, 54, 8, 8 });
    const look = l.res.pages[0].content[0].box.children[0].node.look.?;
    const regions = try fieldRegions(l.arena.allocator(), l.res.pages[0].content[0].box.children[0].node, .{ .x = 0, .y = 0, .w = 52.24, .h = 10 });
    try testing.expectEqual(@as(f64, 30), regions.caption.?.w);
    try testing.expectEqual(@as(f64, 30), regions.widget.x);
    try testing.expectEqual(Ui.text, look.ui);
}

test "keep with next moves the pair together" {
    const l = try Laid.xdp(
        \\<subform name="f" layout="tb"><pageSet><pageArea name="P"><contentArea w="100pt" h="100pt"/></pageArea></pageSet>
        \\ <field name="A" w="10pt" h="40pt"/>
        \\ <field name="B" w="10pt" h="40pt"><keep next="contentArea"/></field>
        \\ <field name="C" w="10pt" h="40pt"/>
        \\ <subform name="S" layout="tb"><keep intact="contentArea"/><field name="D" w="10pt" h="40pt"/><field name="D" w="10pt" h="40pt"/></subform>
        \\</subform>
    , .{});
    defer l.deinit();
    try testing.expectEqual(@as(usize, 3), l.res.pages.len);
    try l.expectBox(0, "f.A", 0, .{ 0, 0, 10, 40 });
    try l.missing(0, "f.B");
    try l.expectBox(1, "f.B", 0, .{ 0, 0, 10, 40 });
    try l.expectBox(1, "f.C", 0, .{ 0, 40, 10, 40 });
    // S is kept whole: on the next page.
    try l.expectBox(2, "f.S", 0, .{ 0, 0, 10, 80 });
}

test "hostile layouts end" {
    // Content taller than any content area goes in anyway, once.
    {
        const l = try Laid.xdp(
            \\<subform name="f" layout="tb"><pageSet><pageArea name="P"><contentArea w="100pt" h="100pt"/></pageArea></pageSet>
            \\ <field name="Huge" w="10pt" h="5000pt"/><field name="Next" w="10pt" h="10pt"/></subform>
        , .{});
        defer l.deinit();
        try testing.expectEqual(@as(usize, 2), l.res.pages.len);
        try l.expectBox(0, "f.Huge", 0, .{ 0, 0, 10, 5000 });
    }
    // More pages than allowed.
    {
        const l = try Laid.xdp(
            \\<subform name="f" layout="tb"><pageSet><pageArea name="P"><contentArea w="100pt" h="0pt"/></pageArea></pageSet>
            \\ <subform name="R" layout="tb"><occur min="200" max="200"/><field name="X" w="10pt" h="10pt"/></subform></subform>
        , .{ .max_pages = 50 });
        defer l.deinit();
        try testing.expectEqual(@as(usize, 50), l.res.pages.len);
        try testing.expect(l.res.notes.len > 0);
    }
    // Page areas without content areas, and breaks to targets that do not exist.
    {
        const l = try Laid.xdp(
            \\<subform name="f" layout="tb"><pageSet><pageArea name="P"><draw name="D" w="5pt" h="5pt"/></pageArea></pageSet>
            \\ <field name="X" w="10pt" h="10pt"><breakBefore targetType="pageArea" target="nowhere"/></field></subform>
        , .{});
        defer l.deinit();
        try testing.expectEqual(@as(usize, 1), l.res.pages.len);
        try l.expectBox(0, "D", 0, .{ 0, 0, 5, 5 });
    }
    // A break before every item, each to a new page: a page each.
    {
        var t: std.ArrayList(u8) = .empty;
        defer t.deinit(testing.allocator);
        try t.appendSlice(testing.allocator, "<subform name=\"f\" layout=\"tb\"><pageSet><pageArea name=\"P\"><contentArea w=\"100pt\" h=\"100pt\"/></pageArea></pageSet>");
        for (0..5) |_| try t.appendSlice(testing.allocator, "<subform layout=\"tb\"><breakBefore targetType=\"contentArea\" startNew=\"1\"/><breakAfter targetType=\"pageArea\" startNew=\"1\"/><field name=\"X\" w=\"10pt\" h=\"10pt\"/></subform>");
        try t.appendSlice(testing.allocator, "</subform>");
        const l = try Laid.xdp(t.items, .{});
        defer l.deinit();
        try testing.expectEqual(@as(usize, 5), l.res.pages.len);
    }
}

/// The `nth` laid out box of the node at `path` on page `page`.
fn boxOf(l: *Laid, page: usize, path: []const u8, nth: usize) ?*const Box {
    var n = nth;
    const p = l.res.pages[page];
    for (p.content) |pl| if (findBox(pl.box, path, &n, 0)) |b| return b;
    return null;
}

fn findBox(b: *const Box, path: []const u8, n: *usize, depth: usize) ?*const Box {
    if (depth > 40) return null;
    var rest = path;
    if (b.node.name) |name| {
        if (!std.mem.startsWith(u8, path, name)) return null;
        rest = path[name.len..];
        if (rest.len == 0) {
            if (n.* == 0) return b;
            n.* -= 1;
            return null;
        }
        if (rest[0] != '.') return null;
        rest = rest[1..];
    }
    for (b.children) |c| if (findBox(c, rest, n, depth + 1)) |hit| return hit;
    return null;
}

test "overflow fixture: a leader heads each part after the first, as PDF.js has it" {
    const l = try Laid.fixture("layout-overflow.pdf");
    defer l.deinit();
    try testing.expectEqual(@as(usize, 3), l.res.pages.len);
    // 3in content areas: the title (0.4in) and eight 0.3in orders.
    try l.expectBox(0, "form1.Title", 0, .{ 36, 36, 252, 28.8 });
    try l.expectBox(0, "form1.Orders", 0, .{ 36, 64.8, 252, 172.8 });
    try l.expectBox(0, "form1.Orders.Order", 7, .{ 36, 216, 252, 21.6 });
    try l.missing(0, "form1.Orders.OrdersHead");
    // Then the leader (0.25in) and nine orders, the leader and seven.
    try l.expectBox(1, "form1.Orders.OrdersHead", 0, .{ 36, 36, 252, 18 });
    try l.expectBox(1, "form1.Orders.OrdersHead.H", 1, .{ 216, 36, 72, 18 });
    try l.expectBox(1, "form1.Orders.Order", 0, .{ 36, 54, 252, 21.6 });
    try l.expectBox(1, "form1.Orders", 0, .{ 36, 36, 252, 212.4 });
    try l.expectBox(2, "form1.Orders", 0, .{ 36, 36, 252, 169.2 });
    try l.expectBox(2, "form1.Orders.Order.Qty", 6, .{ 216, 183.6, 72, 21.6 });
}

test "leaders fixture: overflow, bookend and break leaders and trailers" {
    const l = try Laid.fixture("layout-leaders.pdf");
    defer l.deinit();
    try testing.expectEqual(@as(usize, 5), l.res.pages.len);
    // A 4in (288pt) content area. The bookend leader starts List; room is
    // kept for the overflow trailer (0.25in): six 0.5in entries fit, the
    // trailer goes under them.
    try l.expectBox(0, "form1.List.Start", 0, .{ 36, 36, 540, 21.6 });
    try l.expectBox(0, "form1.List.Entry", 0, .{ 36, 57.6, 540, 36 });
    try l.expectBox(0, "form1.List.Entry", 5, .{ 36, 237.6, 540, 36 });
    try l.expectBox(0, "form1.List.Foot", 0, .{ 36, 273.6, 540, 18 });
    try l.expectBox(0, "form1.List", 0, .{ 36, 36, 540, 255.6 });
    // The overflow leader heads the rest; the trailer was used up (occur
    // max 1), so no room is kept. The bookend trailer ends List.
    try l.expectBox(1, "form1.List.Head", 0, .{ 36, 36, 540, 21.6 });
    try l.expectBox(1, "form1.List.Entry", 3, .{ 36, 165.6, 540, 36 });
    try l.expectBox(1, "form1.List.End", 0, .{ 36, 201.6, 540, 21.6 });
    try l.missing(1, "form1.List.Foot");
    // Terms' break: its trailer goes down before the new page, its leader
    // first on the new page.
    try l.expectBox(1, "form1.Sign", 0, .{ 36, 223.2, 540, 28.8 });
    try l.expectBox(2, "form1.Title", 0, .{ 36, 36, 540, 36 });
    try l.expectBox(2, "form1.Terms.Body.Clause", 6, .{ 36, 288, 540, 36 });
    // Body overflows, with the leader it inherits from Terms; Plain's
    // leader="" stops the inheritance.
    try l.expectBox(3, "form1.Terms.Body.Head", 0, .{ 36, 36, 540, 21.6 });
    try l.expectBox(3, "form1.Terms.Body.Clause", 0, .{ 36, 57.6, 540, 36 });
    try l.expectBox(3, "form1.Terms.Plain", 0, .{ 36, 165.6, 540, 144 });
    try l.expectBox(4, "form1.Terms.Plain.Clause", 0, .{ 36, 36, 540, 36 });
    try l.missing(4, "form1.Terms.Plain.Head");
    try l.missing(4, "form1.Terms.Head");
}

test "leaders and trailers: targets, counts and hostile ones" {
    // A trailer taller than the content area, leaders that name
    // themselves, and targets that are not subforms: the layout ends.
    const l = try Laid.xdp(
        \\<subform name="f" layout="tb"><pageSet><pageArea name="P"><contentArea w="100pt" h="100pt"/></pageArea></pageSet>
        \\ <subform name="L" layout="tb"><overflow leader="#Lead nothing #F" trailer="Big"/><bookend leader="#Lead" trailer="$template.f.#proto[0].Big"/>
        \\  <field name="F" id="F" w="10pt" h="30pt"/><field name="F" w="10pt" h="30pt"/><field name="F" w="10pt" h="30pt"/><field name="F" w="10pt" h="30pt"/></subform>
        \\ <proto><subform name="Lead" id="Lead"><overflow leader="#Lead"/><bookend leader="#Lead"/><occur max="2"/><field name="X" w="10pt" h="10pt"/></subform>
        \\  <subform name="Big" layout="tb"><field name="Y" w="10pt" h="150pt"/></subform></proto>
        \\</subform>
    , .{ .max_pages = 20 });
    defer l.deinit();
    try testing.expect(l.res.pages.len > 1 and l.res.pages.len <= 20);
    // The bookend leader starts L; "nothing" and #F (a field) are passed
    // over for the overflow leader, used at most twice (occur max 2).
    try l.expectBox(0, "f.L.Lead", 0, .{ 0, 0, 10, 10 });
    var leads: usize = 0;
    for (0..l.res.pages.len) |p| {
        if (try l.find(p, "f.L.Lead", 0) != null) leads += 1;
    }
    try testing.expect(leads <= 3);
}

test "leaders and trailers: a name looked up once under each element, the lookups bounded" {
    const gpa = testing.allocator;
    const head = "<subform name=\"f\" layout=\"tb\"><pageSet><pageArea name=\"P\"><contentArea w=\"100pt\" h=\"100pt\"/></pageArea></pageSet>";
    // 6,000 subforms naming a leader no subform has: each looks among
    // the 6,000 children of f for it, once for all.
    {
        var t: std.ArrayList(u8) = .empty;
        defer t.deinit(gpa);
        try t.appendSlice(gpa, head);
        for (0..6000) |_| try t.appendSlice(gpa, "<subform layout=\"tb\"><bookend leader=\"nomatch\"/></subform>");
        try t.appendSlice(gpa, "</subform>");
        const l = try Laid.xdp(t.items, .{});
        defer l.deinit();
        try testing.expectEqual(@as(usize, 1), l.res.pages.len);
    }
    // A leader list of 6,000 names none has, among 3,000 children: too
    // much looking.
    {
        var t: std.ArrayList(u8) = .empty;
        defer t.deinit(gpa);
        try t.appendSlice(gpa, head);
        for (0..3000) |_| try t.appendSlice(gpa, "<field w=\"1pt\" h=\"1pt\"/>");
        try t.appendSlice(gpa, "<subform layout=\"tb\"><bookend leader=\"");
        for (0..6000) |i| try t.print(gpa, "n{d} ", .{i});
        try t.appendSlice(gpa, "\"/></subform></subform>");
        try testing.expectError(error.TooComplex, Laid.xdp(t.items, .{}));
    }
}

test "embedded values: by name and id, each looked up once from each place, the lookups bounded" {
    const gpa = testing.allocator;
    const head = "<subform name=\"f\" layout=\"tb\"><pageSet><pageArea name=\"P\"><contentArea w=\"600pt\" h=\"700pt\"/></pageArea></pageSet>";
    const ns = "xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"";
    {
        const l = try Laid.xdp(head ++
            \\<subform name="S" layout="tb"><field name="A" id="idA" w="10pt" h="10pt"><value><text>Ada</text></value></field></subform>
            \\<draw name="D" w="300pt" h="20pt"><value><exData contentType="text/html"><body xmlns="http://www.w3.org/1999/xhtml"><p>
        ++ "<span " ++ ns ++ " xfa:embed=\"A\" xfa:embedType=\"som\" xfa:embedMode=\"raw\"/> and <span " ++ ns ++ " xfa:embed=\"#idA\" xfa:embedType=\"uri\" xfa:embedMode=\"raw\"/>" ++
            \\</p></body></exData></value></draw></subform>
        , .{});
        defer l.deinit();
        const rich = boxOf(l, 0, "f.D", 0).?.node.rich.?;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (rich.paras[0].runs) |r| try text.appendSlice(gpa, r.text);
        try testing.expectEqualStrings("Ada and Ada", text.items);
    }
    // 3,000 fields named V; 300 draws showing V 50 times each: V is
    // looked up once.
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(gpa);
    try t.appendSlice(gpa, head);
    for (0..3000) |_| try t.appendSlice(gpa, "<subform name=\"S\"><field name=\"V\" w=\"1pt\" h=\"1pt\"/></subform>");
    const fields = t.items.len;
    for (0..300) |_| {
        try t.appendSlice(gpa, "<draw w=\"10pt\" h=\"1pt\"><value><exData contentType=\"text/html\"><body xmlns=\"http://www.w3.org/1999/xhtml\"><p>");
        for (0..50) |_| try t.appendSlice(gpa, "<span " ++ ns ++ " xfa:embed=\"V\"/>");
        try t.appendSlice(gpa, "</p></body></exData></value></draw>");
    }
    try t.appendSlice(gpa, "</subform>");
    {
        const l = try Laid.xdp(t.items, .{});
        defer l.deinit();
    }
    // Three draws naming each of the 3,000 in turn ("S[k].V"), from
    // three places: too much looking.
    t.shrinkRetainingCapacity(fields);
    for (0..3) |_| {
        try t.appendSlice(gpa, "<subform name=\"W\"><draw w=\"10pt\" h=\"1pt\"><value><exData contentType=\"text/html\"><body xmlns=\"http://www.w3.org/1999/xhtml\"><p>");
        for (0..3000) |k| try t.print(gpa, "<span " ++ ns ++ " xfa:embed=\"S[{d}].V\"/>", .{k});
        try t.appendSlice(gpa, "</p></body></exData></value></draw></subform>");
    }
    try t.appendSlice(gpa, "</subform>");
    try testing.expectError(error.TooComplex, Laid.xdp(t.items, .{}));
}

test "split fixture: text by lines, orphans and widows, consensus and keeps" {
    const l = try Laid.fixture("layout-split.pdf");
    defer l.deinit();
    try testing.expectEqual(@as(usize, 13), l.res.pages.len);
    // Two 3in (216pt) columns. Story: two paragraphs of four 10pt lines
    // (bottoms 10, 22, ..., 94). After a 1.8in gap, 86.4pt are left: the
    // seventh line would fit, but would leave one line of the paragraph
    // (widows 2): the split goes after the sixth.
    try l.expectBox(0, "form1.Text.Story", 0, .{ 36, 165.6, 252, 70 });
    try l.expectBox(0, "form1.Text.Story", 1, .{ 324, 36, 252, 24 });
    // Story2 has 61.2pt: the fifth line would leave one line of the
    // second paragraph above the split (orphans 2): it goes after the first.
    try l.expectBox(0, "form1.Text.Story2", 0, .{ 324, 190.8, 252, 46 });
    try l.expectBox(1, "form1.Text.Story2", 0, .{ 36, 36, 252, 48 });
    const part = boxOf(l, 1, "form1.Text.Story2", 0).?;
    try testing.expectEqual(@as(f64, 46), part.clip.?.offset);
    try testing.expectEqual(@as(f64, 94), part.clip.?.full);
    try testing.expect(part.above and !part.below);
    // A multi-line field splits between lines (72pt left: after the sixth).
    try l.expectBox(2, "form1.Field.Remarks", 0, .{ 36, 180, 252, 70 });
    try l.expectBox(2, "form1.Field.Remarks", 1, .{ 324, 36, 252, 24 });
    // A draw keeps intact by default: on the next page.
    try l.expectBox(3, "form1.Field.Whole", 0, .{ 36, 36, 252, 108 });
    // Board (positioned, 4in) splits above the rectangle (which cannot
    // split), at 2.5in; the rest goes on from there.
    try l.expectBox(4, "form1.Panel.Board", 0, .{ 36, 36, 252, 180 });
    try l.expectBox(4, "form1.Panel.Board.A", 0, .{ 36, 36, 252, 34 });
    try l.expectBox(4, "form1.Panel.Board", 1, .{ 324, 36, 252, 108 });
    try l.expectBox(4, "form1.Panel.Board.Box", 0, .{ 324, 36, 252, 72 });
    try l.expectBox(4, "form1.Panel.Board.C", 0, .{ 324, 115.2, 252, 28.8 });
    // Kept (keep intact contentArea) moves to the next column; PageKept
    // (pageArea) does not fit what is left of the page: the next page,
    // over both its columns.
    try l.expectBox(5, "form1.Keep.Kept", 0, .{ 324, 36, 252, 94 });
    try l.missing(5, "form1.Keep.PageKept");
    try l.expectBox(6, "form1.Keep.PageKept", 0, .{ 36, 36, 252, 216 });
    try l.expectBox(6, "form1.Keep.PageKept", 1, .{ 324, 36, 252, 72 });
    // lr-tb: a line splits where all in it may.
    try l.expectBox(7, "form1.Lines.Tiles.Long", 0, .{ 36, 216, 252, 34 });
    try l.expectBox(7, "form1.Lines.Tiles.Long", 1, .{ 324, 36, 252, 36 });
    try l.expectBox(7, "form1.Lines.Tiles.T", 3, .{ 450, 72, 126, 36 });
    // Keep next in tb: Heading goes on with Detail to the second column;
    // in lr-tb, the first line of Strip goes on with the second.
    try l.expectBox(8, "form1.Chain.Gap", 0, .{ 36, 36, 252, 165.6 });
    try l.expectBox(8, "form1.Chain.Heading", 0, .{ 324, 36, 252, 21.6 });
    try l.expectBox(8, "form1.Chain.Detail", 0, .{ 324, 57.6, 252, 36 });
    try l.missing(8, "form1.Chain.Strip");
    try l.expectBox(9, "form1.Chain.Strip.S", 0, .{ 36, 36, 126, 28.8 });
    try l.expectBox(9, "form1.Chain.Strip.S", 3, .{ 162, 64.8, 126, 28.8 });
    // Rows: Split (keep intact none) splits where both cells may; Whole
    // (a row keeps intact by default) moves on.
    try l.expectBox(10, "form1.Rows.Grid.Split", 0, .{ 36, 216, 252, 34 });
    try l.expectBox(10, "form1.Rows.Grid.Split.R", 1, .{ 450, 36, 126, 12 });
    try l.missing(10, "form1.Rows.Grid.Whole");
    try l.expectBox(11, "form1.Rows.Grid.Whole", 0, .{ 36, 36, 252, 46 });
    // Framed's parts: the first has more below, the second more above.
    const top = boxOf(l, 12, "form1.Open.Framed", 0).?;
    const bottom = boxOf(l, 12, "form1.Open.Framed", 1).?;
    try testing.expect(!top.above and top.below and bottom.above and !bottom.below);
    try testing.expectEqual(@as(f64, 36), top.h);
}

test "text splits keep orphans and widows unless the content area is empty" {
    // 10pt lines: bottoms 10, 22, 34, 46, 58 (one paragraph of five lines).
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(testing.allocator);
    try t.appendSlice(testing.allocator,
        \\<subform name="f" layout="tb"><pageSet><pageArea name="P"><contentArea w="40pt" h="40pt"/></pageArea></pageSet>
        \\ <field name="Gap" w="40pt" h="10pt"/>
        \\ <draw name="D" w="40pt"><keep intact="none"/><font typeface="Helvetica" size="10pt"/><para orphans="3" widows="3"/>
        \\  <value><text>WWW WWW WWW WWW WWW</text></value></draw>
        \\ <draw name="E" w="40pt"><keep intact="none"/><font typeface="Helvetica" size="10pt"/><para orphans="9" widows="9"/>
        \\  <value><text>WWW WWW WWW WWW WWW</text></value></draw>
        \\</subform>
    );
    const l = try Laid.xdp(t.items, .{});
    defer l.deinit();
    // D: 30pt left, room for two lines, but orphans 3: on the next page.
    // There no split meets both orphans and widows; in an empty content
    // area it splits where it can (after the third line).
    try l.missing(0, "f.D");
    try l.expectBox(1, "f.D", 0, .{ 0, 0, 40, 34 });
    try l.expectBox(2, "f.D", 0, .{ 0, 0, 40, 24 });
    // E (orphans and widows 9) does not split in the 16pt left, but on
    // a page of its own.
    try l.missing(2, "f.E");
    try l.expectBox(3, "f.E", 0, .{ 0, 0, 40, 34 });
    try l.expectBox(4, "f.E", 0, .{ 0, 0, 40, 24 });
}

test "rotate fixture: turned fields and draws, about their anchor" {
    const l = try Laid.fixture("layout-rotate.pdf");
    defer l.deinit();
    // F90 (1.5 x 0.3in at 1in, 2.5in in Board) turned counterclockwise
    // about its top left corner covers 0.3 x 1.5in above that point.
    try l.expectBox(0, "form1.Board.F0", 0, .{ 72, 72, 108, 21.6 });
    try l.expectBox(0, "form1.Board.F90", 0, .{ 108, 108, 21.6, 108 });
    try l.expectBox(0, "form1.Board.F180", 0, .{ 216, 86.4, 108, 21.6 });
    try l.expectBox(0, "form1.Board.F270", 0, .{ 374.4, 72, 21.6, 108 });
    try l.expectBox(0, "form1.Board.D90", 0, .{ 198, 216, 36, 72 });
    try l.expectBox(0, "form1.Board.D180", 0, .{ 324, 288, 72, 36 });
    try l.expectBox(0, "form1.Board.D270", 0, .{ 468, 108, 36, 72 });
    // In flowed layouts what turned content covers takes the space.
    try l.expectBox(0, "form1.Flowed.Up", 0, .{ 36, 324, 21.6, 108 });
    try l.expectBox(0, "form1.Flowed.Down", 0, .{ 36, 432, 21.6, 108 });
    try l.expectBox(0, "form1.Flowed.Row", 0, .{ 36, 540, 540, 72 });
    try l.expectBox(0, "form1.Flowed.Row.C", 0, .{ 129.6, 540, 72, 21.6 });
    // A turned subform turns what it holds.
    try l.expectBox(0, "form1.Flowed.Turned", 0, .{ 36, 612, 72, 144 });
    try l.expectBox(0, "form1.Flowed.Turned.In", 0, .{ 54, 630, 21.6, 108 });
    const t: Affine = (Affine{}).then(10, 20, 1);
    try testing.expectEqual([2]f64{ 10 + 5, 20 - 3 }, t.apply(3, 5));
}

test "turned content is not split" {
    const l = try Laid.xdp(
        \\<subform name="f" layout="tb"><pageSet><pageArea name="P"><contentArea w="200pt" h="100pt"/></pageArea></pageSet>
        \\ <field name="Gap" w="10pt" h="60pt"/>
        \\ <field name="T" w="80pt" h="10pt" rotate="270"><ui><textEdit multiLine="1"/></ui><keep intact="none"/><value><text>a b c d e f g h</text></value></field>
        \\</subform>
    , .{});
    defer l.deinit();
    try testing.expectEqual(@as(usize, 2), l.res.pages.len);
    try l.expectBox(1, "f.T", 0, .{ 0, 0, 10, 80 });
}

test "pages fixture: blank pages for occur minimums and a break to an odd page" {
    const l = try Laid.fixture("layout-pages.pdf");
    defer l.deinit();
    const want = [_]struct { []const u8, bool }{
        .{ "Cover", false }, .{ "Body", false }, .{ "Body", false }, .{ "Body", true }, .{ "Body", false }, .{ "Back", true },
    };
    try testing.expectEqual(want.len, l.res.pages.len);
    for (want, l.res.pages) |w, p| {
        try testing.expectEqualStrings(w[0], p.area.name.?);
        try testing.expectEqual(w[1], p.blank);
    }
    try l.expectBox(4, "form1.Chapter.Start", 0, .{ 36, 36, 540, 36 });
    // Blank pages have their page area's own content only.
    try testing.expectEqual(@as(usize, 0), l.res.pages[3].content.len);
    try l.expectBox(5, "Mark", 0, .{ 36, 360, 540, 21.6 });
}

test "duplex fixture: XFA 3.3 example 8.27, with first, last and blank page areas" {
    const l = try Laid.fixture("layout-duplex.pdf");
    defer l.deinit();
    const want = [_]struct { []const u8, bool }{
        .{ "First", false }, .{ "Even", false }, .{ "Odd", false }, .{ "Blank", true }, .{ "Last", false }, .{ "Blank", true },
    };
    try testing.expectEqual(want.len, l.res.pages.len);
    for (want, l.res.pages) |w, p| {
        try testing.expectEqualStrings(w[0], p.area.name.?);
        try testing.expectEqual(w[1], p.blank);
    }
    try l.expectBox(4, "form1.Z.Field", 0, .{ 36, 36, 540, 72 });
}

test "occur minimums of the page set, and simplex positions" {
    {
        const l = try Laid.xdp(
            \\<subform name="f" layout="tb"><pageSet><occur min="2" max="2"/>
            \\ <pageArea name="A"><occur min="1" max="1"/><contentArea w="100pt" h="100pt"/></pageArea>
            \\ <pageArea name="B"><occur min="2"/><contentArea w="100pt" h="100pt"/></pageArea></pageSet>
            \\ <field name="X" w="10pt" h="10pt"/></subform>
        , .{});
        defer l.deinit();
        const want = [_][]const u8{ "A", "B", "B", "A", "B", "B" };
        try testing.expectEqual(want.len, l.res.pages.len);
        for (want, l.res.pages, 0..) |w, p, i| {
            try testing.expectEqualStrings(w, p.area.name.?);
            try testing.expectEqual(i > 0, p.blank);
        }
    }
    const simplex =
        \\<subform name="f" layout="tb"><pageSet relation="simplexPaginated">
        \\ <pageArea name="Even" oddOrEven="even"><contentArea w="100pt" h="100pt"/></pageArea>
        \\ <pageArea name="Only" pagePosition="only"><contentArea w="100pt" h="100pt"/></pageArea>
        \\ <pageArea name="First" pagePosition="first"><contentArea w="100pt" h="100pt"/></pageArea>
        \\ <pageArea name="Rest" pagePosition="rest"><contentArea w="100pt" h="100pt"/></pageArea>
        \\ <pageArea name="Last" pagePosition="last"><contentArea w="100pt" h="100pt"/></pageArea></pageSet>
    ;
    // One page: the only page's page area. Simplex pages are all odd: Even is never used.
    {
        const l = try Laid.xdp(simplex ++ "<field name=\"X\" w=\"10pt\" h=\"10pt\"/></subform>", .{});
        defer l.deinit();
        try testing.expectEqual(@as(usize, 1), l.res.pages.len);
        try testing.expectEqualStrings("Only", l.res.pages[0].area.name.?);
        try l.expectBox(0, "f.X", 0, .{ 0, 0, 10, 10 });
    }
    {
        const l = try Laid.xdp(simplex ++ "<field name=\"X\" w=\"10pt\" h=\"80pt\"/><field name=\"X\" w=\"10pt\" h=\"80pt\"/><field name=\"X\" w=\"10pt\" h=\"80pt\"/></subform>", .{});
        defer l.deinit();
        const want = [_][]const u8{ "First", "Rest", "Last" };
        try testing.expectEqual(want.len, l.res.pages.len);
        for (want, l.res.pages) |w, p| try testing.expectEqualStrings(w, p.area.name.?);
        try l.expectBox(2, "f.X", 0, .{ 0, 0, 10, 80 });
    }
    // The last page's content does not fit the last page area: a blank last page after it.
    {
        const l = try Laid.xdp(
            \\<subform name="f" layout="tb"><pageSet relation="simplexPaginated">
            \\ <pageArea name="Rest"><contentArea w="100pt" h="100pt"/></pageArea>
            \\ <pageArea name="Last" pagePosition="last"><contentArea w="100pt" h="20pt"/><contentArea w="100pt" h="20pt"/></pageArea></pageSet>
            \\ <field name="X" w="10pt" h="80pt"/><field name="X" w="10pt" h="80pt"/></subform>
        , .{});
        defer l.deinit();
        const want = [_][]const u8{ "Rest", "Rest", "Last" };
        try testing.expectEqual(want.len, l.res.pages.len);
        for (want, l.res.pages) |w, p| try testing.expectEqualStrings(w, p.area.name.?);
        try testing.expect(l.res.pages[2].blank);
    }
}

test "rows fixture: a header row as overflow leader, spans and rl-row, as PDF.js has them" {
    const l = try Laid.fixture("layout-rows.pdf");
    defer l.deinit();
    try testing.expectEqual(@as(usize, 2), l.res.pages.len);
    // Columns 1.5in, 4in, 2in; 0.3in rows; 3in content areas: the header and nine rows.
    try l.expectBox(0, "form1.Table.Head.H", 1, .{ 144, 36, 288, 21.6 });
    try l.expectBox(0, "form1.Table.Row", 8, .{ 36, 230.4, 540, 21.6 });
    try l.missing(0, "form1.Table.Note");
    // The header heads the second page too, in the table's columns.
    try l.expectBox(1, "form1.Table.Head", 0, .{ 36, 36, 540, 21.6 });
    try l.expectBox(1, "form1.Table.Head.H", 2, .{ 432, 36, 144, 21.6 });
    try l.expectBox(1, "form1.Table.Row.Amount", 4, .{ 432, 144, 144, 21.6 });
    try l.expectBox(1, "form1.Table.Note.Text", 0, .{ 144, 165.6, 432, 21.6 });
    try l.expectBox(1, "form1.Table.Wide.Rest", 0, .{ 144, 187.2, 432, 21.6 });
    // rl-row: the first cell in the first column, from the right.
    try l.expectBox(1, "form1.Table.Back.C", 0, .{ 468, 208.8, 108, 21.6 });
    try l.expectBox(1, "form1.Table.Back.C", 2, .{ 36, 208.8, 144, 21.6 });
}

test "table columns: none given, and cells after one spanning the rest" {
    const l = try Laid.xdp(
        \\<subform name="f" layout="tb">
    ++ page_set ++
        \\ <subform name="T" layout="table">
        \\  <subform name="R" layout="row"><field name="A" w="20pt" h="10pt"/><field name="B" w="30pt" h="10pt"/></subform>
        \\  <subform name="R" layout="row"><field name="A" w="25pt" h="10pt"/><field name="B" w="5pt" h="10pt"/><field name="C" w="7pt" h="10pt"/></subform>
        \\  <subform name="S" layout="row"><field name="A" w="5pt" h="10pt"/><field name="Rest" colSpan="-1" h="10pt"/><field name="Gone" w="5pt" h="10pt"/></subform>
        \\ </subform>
        \\</subform>
    , .{});
    defer l.deinit();
    // No columnWidths: each column as wide as its widest cell (25, 30, 7).
    try l.expectBox(0, "f.T.R.A", 0, .{ 10, 20, 25, 10 });
    try l.expectBox(0, "f.T.R.B", 0, .{ 35, 20, 30, 10 });
    try l.expectBox(0, "f.T.R.C", 0, .{ 65, 30, 7, 10 });
    // colSpan -1 takes the rest; the cell after it is not shown.
    try l.expectBox(0, "f.T.S.Rest", 0, .{ 35, 40, 37, 10 });
    try l.missing(0, "f.T.S.Gone");
}

test "table fixture: every box, worked out from XFA 3.3" {
    const l = try Laid.fixture("layout-table.pdf");
    defer l.deinit();
    try testing.expectEqual(@as(usize, 1), l.res.pages.len);
    // The content area is at (36, 36). columnWidths "1in 3in -1": 72,
    // 216, and the widest single-column cell of the third column: Amount
    // (1.25in = 90; H is 72, Sum 72). The table is 378 wide.
    // Rows are as tall as their tallest cell: Head 0.25in, Row 0.3in, Total 0.4in.
    const boxes = [_]struct { []const u8, usize, [4]f64 }{
        .{ "form1", 0, .{ 36, 36, 378, 235.8 } },
        .{ "form1.Table", 0, .{ 36, 36, 378, 111.6 } },
        .{ "form1.Table.Head", 0, .{ 36, 36, 378, 18 } },
        .{ "form1.Table.Head.H", 0, .{ 36, 36, 72, 18 } },
        .{ "form1.Table.Head.H", 1, .{ 108, 36, 216, 18 } },
        .{ "form1.Table.Head.H", 2, .{ 324, 36, 90, 18 } },
        .{ "form1.Table.Row", 0, .{ 36, 54, 378, 21.6 } },
        .{ "form1.Table.Row.Code", 0, .{ 36, 54, 72, 21.6 } },
        .{ "form1.Table.Row.Description", 0, .{ 108, 54, 216, 21.6 } },
        .{ "form1.Table.Row.Amount", 0, .{ 324, 54, 90, 21.6 } },
        .{ "form1.Table.Row", 1, .{ 36, 75.6, 378, 21.6 } },
        .{ "form1.Table.Row.Code", 1, .{ 36, 75.6, 72, 21.6 } },
        .{ "form1.Table.Row.Description", 1, .{ 108, 75.6, 216, 21.6 } },
        .{ "form1.Table.Row.Amount", 1, .{ 324, 75.6, 90, 21.6 } },
        .{ "form1.Table.Row", 2, .{ 36, 97.2, 378, 21.6 } },
        .{ "form1.Table.Row.Code", 2, .{ 36, 97.2, 72, 21.6 } },
        .{ "form1.Table.Row.Description", 2, .{ 108, 97.2, 216, 21.6 } },
        .{ "form1.Table.Row.Amount", 2, .{ 324, 97.2, 90, 21.6 } },
        // colSpan 2: the first two columns.
        .{ "form1.Table.Total", 0, .{ 36, 118.8, 378, 28.8 } },
        .{ "form1.Table.Total.Label", 0, .{ 36, 118.8, 288, 28.8 } },
        .{ "form1.Table.Total.Sum", 0, .{ 324, 118.8, 90, 28.8 } },
        // Three lines of 9pt Helvetica in 2in: 9 + 2 x 10.8.
        .{ "form1.Wrapped", 0, .{ 36, 147.6, 144, 30.6 } },
        // minH 0.5in over one 9pt line.
        .{ "form1.Tall", 0, .{ 36, 178.2, 144, 36 } },
        // minW 3in around a 1in field.
        .{ "form1.Narrow", 0, .{ 36, 214.2, 216, 21.6 } },
        .{ "form1.Narrow.A", 0, .{ 36, 214.2, 72, 21.6 } },
        // Two lines of two 1.5in fields in 4in (0.6in), capped at maxH 0.5in.
        .{ "form1.Capped", 0, .{ 36, 235.8, 288, 36 } },
        .{ "form1.Capped.B", 0, .{ 36, 235.8, 108, 21.6 } },
        .{ "form1.Capped.B", 1, .{ 144, 235.8, 108, 21.6 } },
        .{ "form1.Capped.B", 2, .{ 36, 257.4, 108, 21.6 } },
        .{ "form1.Capped.B", 3, .{ 144, 257.4, 108, 21.6 } },
    };
    for (boxes) |b| try l.expectBox(0, b[0], b[1], b[2]);
    // Nothing else: 30 boxes in all.
    var json: std.Io.Writer.Allocating = .init(l.arena.allocator());
    try writeJson(l.res, &json.writer);
    try testing.expectEqual(boxes.len, std.mem.count(u8, json.written(), "\"kind\""));
}
