//! XFA form layout (XFA 3.3, "Layout for Growable Objects" and "Layout
//! for Dynamic Forms"): the form merged with its data (xfa.formView) is
//! laid out on the pages of its page set, as an XFA viewer shows it.
//! The result is a tree of boxes per page; xfapages.zig draws them as PDF
//! page content.
//!
//! Laid out:
//!   - positioned content (x, y, anchorType) and the flowed layouts tb,
//!     lr-tb, rl-tb, table (columnWidths, -1 for the widest cell), row and
//!     rl-row (colSpan); growable containers, fields and draws (w or h
//!     left out, minW, maxW, minH, maxH);
//!   - pages: the page areas of the page set in order (orderedOccurrence,
//!     each used as often as its occur allows, the page set repeating), or
//!     by pagePosition and oddOrEven (simplexPaginated, duplexPaginated);
//!     the content areas of each page in order; content that does not fit
//!     goes to the next content area or page, or to its overflow target;
//!     breakBefore, breakAfter and the older break element (contentArea or
//!     pageArea, target and startNew); keep intact, and keep next and
//!     previous between the children of a flowed subform;
//!   - presence: hidden and inactive take no space, invisible takes space
//!     and is not drawn.
//! Not laid out: leaders and trailers (overflow, bookend), text split
//! across pages, rotate, and pages added for occur min.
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
};

fn breakKindOf(s: ?[]const u8) BreakKind {
    const v = s orelse return .auto;
    if (eql(v, "contentArea")) return .content_area;
    // pageEven and pageOdd start a new page too (without a blank page
    // to get the parity right).
    if (eql(v, "pageArea") or eql(v, "pageEven") or eql(v, "pageOdd")) return .page_area;
    return .auto;
}

fn breakOf(el: *const xml.Node) ?Break {
    const b: Break = .{
        .kind = breakKindOf(el.attr("targetType")),
        .target = nonEmpty(el.attr("target")),
        .start_new = eql(el.attr("startNew") orelse "", "1"),
    };
    return if (b.kind == .auto) null else b;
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
    keep_next: Keep = .none,
    keep_previous: Keep = .none,
    before: ?Break = null,
    after: ?Break = null,
    overflow: ?[]const u8 = null,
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
    looks: std.AutoHashMapUnmanaged(*const xml.Node, *const Look) = .empty,
    deep: bool = false,
    faces: ?xfatext.FaceFn = null,
    embeds: ?*Embeds = null,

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

    fn newNode(b: *Builder, n: Node) Error!*Node {
        b.count += 1;
        if (b.count > max_nodes) return error.TooComplex;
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
            if (parseBorder(el.child("border"))) |bd| {
                const p = try b.a.create(Border);
                p.* = bd;
                n.border = p;
            }
        }
        return n;
    }

    /// The children of a container in template order: its draws, and the
    /// instances of its containers and fields (subform sets flattened).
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
        return out.toOwnedSlice(b.a);
    }

    fn add(b: *Builder, out: *std.ArrayList(*Node), v: *const xfa.ViewNode, depth: usize, radio: bool) Error!void {
        switch (v.kind) {
            .page_set => {}, // laid out as the pages
            .subform_set => try out.appendSlice(b.a, try b.children(v, depth + 1)),
            else => try out.append(b.a, try b.view(v, depth, radio)),
        }
    }
};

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
            n.keep_next = keepOf(c.attr("next"));
            n.keep_previous = keepOf(c.attr("previous"));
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
            if (!after_set and ak != .auto) n.after = .{ .kind = ak, .target = nonEmpty(c.attr("afterTarget")), .start_new = start_new };
            if (n.overflow == null) n.overflow = nonEmpty(c.attr("overflowTarget"));
        } else if (eql(local, "overflow")) {
            n.overflow = nonEmpty(c.attr("target"));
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
pub const Embeds = struct {
    a: Allocator,
    root: *const xfa.ViewNode,
    /// Fields and exclusion groups by SOM path without "[0]" (made when
    /// first needed).
    entries: ?[]const Entry = null,

    const Entry = struct { path: []const u8, node: *const xfa.ViewNode };

    pub const Scope = struct { embeds: *Embeds, scope: []const u8 };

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
        e.entries = out.items;
        return out.items;
    }

    /// The value `ref` names: a SOM expression (relative to the scope:
    /// the nearest match wins) or, for embedType uri, "#id".
    pub fn resolve(ctx: *const anyopaque, ref0: []const u8, uri: bool, raw: bool) ?[]const u8 {
        const sc: *const Scope = @ptrCast(@alignCast(ctx));
        const entries = sc.embeds.list() catch return null;
        var ref = std.mem.trim(u8, ref0, " \t\r\n");
        var best: ?*const xfa.ViewNode = null;
        if (uri) {
            if (std.mem.startsWith(u8, ref, "#")) ref = ref[1..];
            for (entries) |en| if (eql(en.node.el.attr("id") orelse "", ref)) {
                best = en.node;
                break;
            };
        }
        if (best == null) {
            for ([_][]const u8{ "xfa.form.", "$form.", "$." }) |pre| if (std.mem.startsWith(u8, ref, pre)) {
                ref = ref[pre.len..];
            };
            if (ref.len == 0 or ref[0] == '$' or ref.len > 1024) return null;
            var buf: [1024]u8 = undefined;
            const want = normalSomBuf(&buf, ref);
            var score: usize = 0;
            for (entries) |en| {
                const p = en.path;
                const hit = eql(p, want) or (p.len > want.len and std.mem.endsWith(u8, p, want) and p[p.len - want.len - 1] == '.');
                if (!hit) continue;
                const common = std.mem.indexOfDiff(u8, p, sc.scope) orelse p.len;
                if (best == null or common > score) {
                    best = en.node;
                    score = common;
                }
            }
        }
        const v = best orelse return null;
        if (raw or v.display.len == 0) return v.value;
        return v.display;
    }
};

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
    /// for the root, the page's for page area content).
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
    children: []const *Box = &.{},
};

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

pub const PageArea = struct {
    /// Its own content (drawn on each of its pages).
    node: *const Node,
    name: ?[]const u8 = null,
    id: ?[]const u8 = null,
    w: f64 = 612,
    h: f64 = 792,
    areas: []const ContentArea = &.{},
    /// Pages it may have; null: any number.
    max: ?usize = null,
    position: PagePosition = .any,
    parity: Parity = .any,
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

const Status = enum { done, overflow, brk };

/// Where to resume a container split across content areas: at child
/// `index`, inside it at `child`.
const Resume = struct {
    index: usize = 0,
    /// The break before child `index` was taken.
    skip_break: bool = false,
    child: ?*const Resume = null,
};

const Frag = struct {
    box: ?*Box = null,
    status: Status = .done,
    brk: ?Break = null,
    next: ?*const Resume = null,
};

const Mode = struct {
    /// Laid out into a content area (else measured in unbounded height).
    split: bool = false,
    /// A table cell's width.
    force_w: ?f64 = null,
    /// A row's column widths.
    columns: ?[]const f64 = null,
    depth: usize = 0,
};

const Saved = struct { area_empty: bool, overflow: ?[]const u8 };

const Target = union(enum) {
    next_area,
    area: usize,
    page: struct { page: usize, area: usize },
};

const Layouter = struct {
    a: Allocator,
    notes: std.ArrayList([]const u8) = .empty,
    work: usize = 0,
    /// Nothing is in the current content area yet: what comes next goes
    /// in whatever its size.
    area_empty: bool = true,
    overflow_target: ?[]const u8 = null,
    areas: []const PageArea = &.{},
    cur_page: usize = 0,
    cur_area: usize = 0,
    deep: bool = false,
    /// Table column widths, measured once per table.
    columns: std.AutoHashMapUnmanaged(*const Node, ?[]const f64) = .empty,

    fn spend(L: *Layouter, n: usize) Error!void {
        L.work += n;
        if (L.work > max_work) return error.TooComplex;
    }

    fn note(L: *Layouter, comptime fmt: []const u8, args: anytype) Error!void {
        try L.notes.append(L.a, try std.fmt.allocPrint(L.a, fmt, args));
    }

    fn save(L: *const Layouter) Saved {
        return .{ .area_empty = L.area_empty, .overflow = L.overflow_target };
    }

    fn restore(L: *Layouter, s: Saved) void {
        L.area_empty = s.area_empty;
        L.overflow_target = s.overflow;
    }

    fn resumeAt(L: *Layouter, index: usize, skip_break: bool, child: ?*const Resume) Error!*const Resume {
        const r = try L.a.create(Resume);
        r.* = .{ .index = index, .skip_break = skip_break, .child = child };
        return r;
    }

    fn newBox(L: *Layouter, n: *const Node, w: f64, h: f64, kids: []const *Box) Error!*Box {
        const b = try L.a.create(Box);
        b.* = .{ .node = n, .w = w, .h = h, .children = kids };
        return b;
    }

    fn layoutNode(L: *Layouter, n: *const Node, start: ?*const Resume, avail_w: f64, avail_h: f64, mode: Mode) Error!Frag {
        try L.spend(1);
        switch (n.kind) {
            .field => return .{ .box = try L.fieldBox(n, avail_w, mode.force_w) },
            .draw => return .{ .box = try L.drawBox(n, avail_w, mode.force_w) },
            else => {},
        }
        if (mode.depth > max_depth) {
            if (!L.deep) try L.note("the form nests too deeply: its innermost content is left out", .{});
            L.deep = true;
            return .{ .box = try L.newBox(n, 0, 0, &.{}) };
        }
        const lay: LayoutKind = if (n.kind == .area or n.kind == .page_area) .position else n.layout;
        return switch (lay) {
            .position => L.flowPosition(n, start, avail_w, mode),
            .tb, .table => L.flowTb(n, start, avail_w, avail_h, mode),
            .lr_tb, .rl_tb => L.flowLr(n, start, avail_w, avail_h, mode),
            .row, .rl_row => L.flowRow(n, avail_w, mode),
        };
    }

    /// The fragment of container `n` holding `kids`, whose content is
    /// content_w x content_h.
    fn finish(L: *Layouter, n: *const Node, kids: []const *Box, content_w: f64, content_h: f64, mode: Mode, start: ?*const Resume, f: Frag) Error!Frag {
        var out = f;
        if (f.status == .overflow and L.overflow_target == null) L.overflow_target = n.overflow;
        if (kids.len == 0 and (f.status != .done or start != null)) return out;
        const m = n.margin;
        const own_w = mode.force_w orelse n.w;
        const w = if (own_w) |fw| @max(fw, content_w + m.horizontal()) else grow(content_w + m.horizontal(), n.min_w, n.max_w);
        const whole = start == null and f.status == .done;
        const h = if (!whole) content_h + m.vertical() else if (n.h) |fh| @max(fh, content_h + m.vertical()) else grow(content_h + m.vertical(), n.min_h, n.max_h);
        out.box = try L.newBox(n, w, h, try L.a.dupe(*Box, kids));
        return out;
    }

    /// Positioned content: each child at its x, y. Splits only at breaks.
    fn flowPosition(L: *Layouter, n: *const Node, start: ?*const Resume, avail_w: f64, mode: Mode) Error!Frag {
        const m = n.margin;
        const inner_w = @max(0, (mode.force_w orelse n.w orelse avail_w) - m.horizontal());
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
                return L.finish(n, kids.items, right, bottom, mode, start, .{ .status = .brk, .brk = b, .next = try L.resumeAt(i, true, null) });
            };
            const fr = try L.layoutNode(c, resume_child, inner_w, inf, .{ .split = mode.split, .depth = mode.depth + 1 });
            if (fr.box) |b| {
                const p = anchored(c.anchor, c.x, c.y, b.w, b.h);
                b.x = m.l + p[0];
                b.y = m.t + p[1];
                right = @max(right, p[0] + b.w);
                bottom = @max(bottom, p[1] + b.h);
                try kids.append(L.a, b);
                L.area_empty = false;
            }
            switch (fr.status) {
                .done => if (mode.split) if (c.after) |b| if (L.wantBreak(b)) {
                    return L.finish(n, kids.items, right, bottom, mode, start, .{ .status = .brk, .brk = b, .next = try L.resumeAt(i + 1, false, null) });
                },
                .overflow, .brk => return L.finish(n, kids.items, right, bottom, mode, start, .{
                    .status = fr.status,
                    .brk = fr.brk,
                    .next = try L.resumeAt(i, skip and fr.next == null, fr.next),
                }),
            }
        }
        return L.finish(n, kids.items, right, bottom, mode, start, .{});
    }

    /// Top to bottom (tb, and table: rows of columns).
    fn flowTb(L: *Layouter, n: *const Node, start: ?*const Resume, avail_w: f64, avail_h: f64, mode: Mode) Error!Frag {
        const m = n.margin;
        const inner_w = @max(0, (mode.force_w orelse @min(n.w orelse inf, avail_w)) - m.horizontal());
        const inner_h = if (mode.split) avail_h - m.vertical() else inf;
        var cols: ?[]const f64 = null;
        if (n.layout == .table) {
            if (L.columns.get(n)) |c| {
                cols = c;
            } else {
                cols = try L.tableColumns(n, inner_w, mode);
                try L.columns.put(L.a, n, cols);
            }
        }
        var kids: std.ArrayList(*Box) = .empty;
        var y: f64 = 0;
        var cw: f64 = 0;
        var i: usize = if (start) |s| s.index else 0;
        var resume_child: ?*const Resume = if (start) |s| s.child else null;
        var skip = if (start) |s| s.skip_break else false;
        // The child placed last, when it was placed whole.
        var last_whole: ?usize = null;
        while (i < n.children.len) : ({
            i += 1;
            resume_child = null;
            skip = false;
        }) {
            const c = n.children[i];
            if (!c.takesSpace()) continue;
            if (mode.split and !skip and resume_child == null) if (c.before) |b| if (L.wantBreak(b)) {
                return L.finish(n, kids.items, cw, y, mode, start, .{ .status = .brk, .brk = b, .next = try L.resumeAt(i, true, null) });
            };
            const can_split = mode.split and splittable(c);
            const space = inner_h - y;
            const saved = L.save();
            const row = c.layout == .row or c.layout == .rl_row;
            const fr = try L.layoutNode(c, resume_child, inner_w, if (can_split) space else inf, .{
                .split = mode.split,
                .columns = if (row) cols else null,
                .depth = mode.depth + 1,
            });
            if (fr.box) |b| {
                if (mode.split and resume_child == null and !saved.area_empty and !fits(b.h, space)) {
                    L.restore(saved);
                    // Keep the child with the one before it.
                    if (last_whole) |li| if (kids.items.len >= 2 and (n.children[li].keep_next != .none or c.keep_previous != .none)) {
                        const prev = kids.pop().?;
                        return L.finish(n, kids.items, cw, y - prev.h, mode, start, .{ .status = .overflow, .next = try L.resumeAt(li, true, null) });
                    };
                    return L.finish(n, kids.items, cw, y, mode, start, .{ .status = .overflow, .next = try L.resumeAt(i, skip, resume_child) });
                }
                b.x = m.l;
                b.y = m.t + y;
                try kids.append(L.a, b);
                y += b.h;
                cw = @max(cw, b.w);
                L.area_empty = false;
                last_whole = if (resume_child == null and fr.status == .done) i else null;
            }
            switch (fr.status) {
                .done => if (mode.split) if (c.after) |b| if (L.wantBreak(b)) {
                    return L.finish(n, kids.items, cw, y, mode, start, .{ .status = .brk, .brk = b, .next = try L.resumeAt(i + 1, false, null) });
                },
                .overflow, .brk => return L.finish(n, kids.items, cw, y, mode, start, .{
                    .status = fr.status,
                    .brk = fr.brk,
                    .next = try L.resumeAt(i, skip and fr.next == null, fr.next),
                }),
            }
        }
        return L.finish(n, kids.items, cw, y, mode, start, .{});
    }

    /// Left to right (or right to left) in lines, top to bottom. Splits
    /// between lines.
    fn flowLr(L: *Layouter, n: *const Node, start: ?*const Resume, avail_w: f64, avail_h: f64, mode: Mode) Error!Frag {
        const m = n.margin;
        const rl = n.layout == .rl_tb;
        const inner_w = @max(0, (mode.force_w orelse @min(n.w orelse inf, avail_w)) - m.horizontal());
        const inner_h = if (mode.split) avail_h - m.vertical() else inf;
        var kids: std.ArrayList(*Box) = .empty;
        var line: std.ArrayList(*Box) = .empty;
        var y: f64 = 0;
        var cw: f64 = 0;
        var i: usize = if (start) |s| s.index else 0;
        var skip = if (start) |s| s.skip_break else false;
        var result: Frag = .{};
        lines: while (i < n.children.len) {
            line.clearRetainingCapacity();
            const line_start = i;
            const line_skip = skip;
            const saved = L.save();
            var x: f64 = 0;
            var lh: f64 = 0;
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
                const fr = try L.layoutNode(c, null, inner_w, inf, .{ .depth = mode.depth + 1 });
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
                i += 1;
                skip = false;
                if (mode.split) if (c.after) |a| if (L.wantBreak(a)) {
                    pending = .{ .status = .brk, .brk = a, .next = try L.resumeAt(i, false, null) };
                    break;
                };
            }
            if (line.items.len > 0) {
                if (mode.split and !saved.area_empty and !fits(lh, inner_h - y)) {
                    L.restore(saved);
                    result = .{ .status = .overflow, .next = try L.resumeAt(line_start, line_skip, null) };
                    break :lines;
                }
                for (line.items) |b| {
                    b.y = m.t + y;
                    try kids.append(L.a, b);
                }
                y += lh;
                cw = @max(cw, x);
                L.area_empty = false;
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
        return L.finish(n, kids.items, cw, y, mode, start, result);
    }

    /// A table row: each child in the next columns, all as tall as the tallest.
    fn flowRow(L: *Layouter, n: *const Node, avail_w: f64, mode: Mode) Error!Frag {
        const m = n.margin;
        const cols = mode.columns orelse &.{};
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
            const fr = try L.layoutNode(c, null, w orelse @max(0, avail_w - m.horizontal() - x), inf, .{ .force_w = w, .depth = mode.depth + 1 });
            const b = fr.box orelse continue;
            b.x = x;
            b.y = m.t;
            x += b.w;
            rh = @max(rh, b.h);
            try kids.append(L.a, b);
        }
        for (kids.items) |b| {
            b.h = rh;
            b.x = if (n.layout == .rl_row) m.l + x - b.x - b.w else m.l + b.x;
        }
        return L.finish(n, kids.items, x, rh, mode, null, .{});
    }

    /// A table's column widths, the -1 ones as wide as their widest cell.
    fn tableColumns(L: *Layouter, n: *const Node, inner_w: f64, mode: Mode) Error!?[]const f64 {
        if (n.columns.len == 0) return null;
        const cols = try L.a.dupe(f64, n.columns);
        var auto = false;
        for (cols) |c| if (c < 0) {
            auto = true;
        };
        if (!auto) return cols;
        const widest = try L.a.alloc(f64, cols.len);
        @memset(widest, 0);
        for (n.children) |row| {
            if (!row.takesSpace() or (row.layout != .row and row.layout != .rl_row)) continue;
            var col: usize = 0;
            for (row.children) |cell| {
                if (!cell.takesSpace()) continue;
                if (col >= cols.len) break;
                const span: usize = if (cell.col_span < 0) cols.len - col else @intCast(cell.col_span);
                if (span == 1 and cols[col] < 0) {
                    const fr = try L.layoutNode(cell, null, inner_w, inf, .{ .depth = mode.depth + 2 });
                    if (fr.box) |b| widest[col] = @max(widest[col], b.w);
                }
                col +|= span;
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

    fn findPage(L: *const Layouter, target: ?[]const u8) ?usize {
        const t = targetName(target orelse return null);
        for (L.areas, 0..) |pa, i| if (pa.id) |id| if (eql(id, t.text)) return i;
        if (t.id_only) return null;
        for (L.areas, 0..) |pa, i| if (pa.name) |nm| if (eql(nm, t.text)) return i;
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
            .page_area => return if (L.findPage(b.target)) |p| .{ .page = .{ .page = p, .area = 0 } } else .{ .page = .{ .page = L.cur_page, .area = 0 } },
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
        const t = L.overflow_target orelse return .next_area;
        if (L.findContentArea(t)) |ca| return L.areaTarget(ca);
        if (L.findPage(t)) |p| return .{ .page = .{ .page = p, .area = 0 } };
        return .next_area;
    }

    /// The page area's own content, positioned on the page.
    fn master(L: *Layouter, pa: *const PageArea) Error!?*const Box {
        const fr = try L.layoutNode(pa.node, null, pa.w, inf, .{});
        return fr.box;
    }

    fn paginate(L: *Layouter, root: *const Node, opts: Options, ordered: bool, set_max: ?usize) Error![]const Page {
        var pages: std.ArrayList(Page) = .empty;
        var seq = try Seq.init(L.a, L.areas);
        seq.ordered = ordered;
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
        var pa: usize = 0;
        // A break before the root, or before its first child, picks the first page area.
        var first_break = root.before;
        for (root.children) |c| if (c.takesSpace()) {
            if (first_break == null) first_break = c.before;
            break;
        };
        if (first_break) |b| if (b.kind == .page_area) if (L.findPage(b.target)) |p| {
            pa = p;
        };
        seq.use(pa);
        var res: ?*const Resume = null;
        var start_area: usize = 0;
        var stalled: usize = 0;
        while (true) {
            if (pages.items.len >= opts.max_pages) {
                try L.note("the form has more than {d} pages: the rest is left out", .{opts.max_pages});
                break;
            }
            const area = &L.areas[pa];
            var content: std.ArrayList(Placed) = .empty;
            var next_page: ?Target = null;
            var finished = false;
            var ca = start_area;
            L.cur_page = pa;
            while (ca < area.areas.len) {
                L.cur_area = ca;
                L.area_empty = true;
                L.overflow_target = null;
                const c = area.areas[ca];
                const fr = try L.layoutNode(root, res, c.w, c.h, .{ .split = true });
                if (fr.box) |b| {
                    b.x = 0;
                    b.y = 0;
                    try content.append(L.a, .{ .x = c.x, .y = c.y, .box = b });
                }
                if (fr.status == .done) {
                    finished = true;
                    break;
                }
                res = fr.next;
                const t = if (fr.status == .brk) L.breakTarget(fr.brk.?) else L.overflowTarget();
                switch (t) {
                    .next_area => ca += 1,
                    .area => |j| ca = j,
                    .page => {
                        next_page = t;
                        break;
                    },
                }
            }
            if (area.areas.len == 0) {
                // A page of its own content only (a cover page, say).
                try pages.append(L.a, .{ .area = area, .w = area.w, .h = area.h, .master = masters[pa] });
                stalled += 1;
                if (stalled > 8) {
                    try L.note("the form's page areas have no content areas for its content: the rest is left out", .{});
                    break;
                }
            } else if (content.items.len > 0) {
                try pages.append(L.a, .{ .area = area, .w = area.w, .h = area.h, .master = masters[pa], .content = content.items });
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
            if (finished) break;
            start_area = 0;
            if (next_page) |np| {
                pa = np.page.page;
                start_area = np.page.area;
                seq.use(pa);
            } else pa = seq.next(pages.items.len + 1);
        }
        if (pages.items.len == 0 and L.areas.len > 0) {
            try pages.append(L.a, .{ .area = &L.areas[0], .w = L.areas[0].w, .h = L.areas[0].h, .master = masters[0] });
        }
        return pages.items;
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

/// Containers that may split across content areas: flowed subforms and
/// exclusion groups not kept intact.
fn splittable(c: *const Node) bool {
    return switch (c.kind) {
        .subform, .excl_group => switch (c.layout) {
            .tb, .table, .lr_tb, .rl_tb => c.keep_intact == .none,
            else => false,
        },
        else => false,
    };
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
    ordered: bool = true,
    set_max: ?usize = null,
    set_uses: usize = 1,

    fn init(a: Allocator, areas: []const PageArea) Error!Seq {
        const uses = try a.alloc(usize, areas.len);
        @memset(uses, 0);
        return .{ .areas = areas, .uses = uses };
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

    /// The page area of page `number` (1-based).
    fn next(s: *Seq, number: usize) usize {
        if (!s.ordered) {
            const j = s.pick(number);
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

    /// simplexPaginated, duplexPaginated: by pagePosition and oddOrEven.
    fn pick(s: *const Seq, number: usize) usize {
        const parity: Parity = if (number % 2 == 0) .even else .odd;
        const pos: PagePosition = if (number <= 1) .first else .rest;
        for (s.areas, 0..) |pa, j| if ((pa.position == pos or (pos == .first and pa.position == .only)) and (pa.parity == parity or pa.parity == .any)) return j;
        for (s.areas, 0..) |pa, j| if (pa.position == .any and pa.parity == parity) return j;
        for (s.areas, 0..) |pa, j| if (pa.position == .any and pa.parity == .any) return j;
        return 0;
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
    if (ordered) if (el.child("occur")) |o| {
        const min = parseInt(o.attr("min"));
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
pub fn layout(a: Allocator, view: xfa.View, opts: Options) Error!Result {
    var notes: std.ArrayList([]const u8) = .empty;
    var b: Builder = .{ .a = a, .notes = &notes };
    if (opts.fonts) |book| b.faces = .{ .ctx = book, .face = bookFace };
    const embeds = try a.create(Embeds);
    embeds.* = .{ .a = a, .root = view.root };
    b.embeds = embeds;
    const root = try b.view(view.root, 0, false);
    var areas: std.ArrayList(PageArea) = .empty;
    var set_max: ?usize = null;
    var ordered = true;
    for (view.root.children) |c| if (c.kind == .page_set) {
        const rel = c.el.attr("relation") orelse "orderedOccurrence";
        ordered = !eql(rel, "simplexPaginated") and !eql(rel, "duplexPaginated");
        if (c.el.child("occur")) |o| if (parseInt(o.attr("max"))) |m| {
            set_max = if (m < 0) null else @intCast(std.math.clamp(m, 1, 1 << 30));
        };
        try collectPageAreas(&b, c, ordered, &areas, 0);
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
    var L: Layouter = .{ .a = a, .areas = areas.items, .notes = notes };
    const pages = try L.paginate(root, opts, ordered, set_max);
    return .{ .pages = pages, .notes = L.notes.items };
}

// Checking the layout

/// The laid out form as JSON, to check the layout:
/// {"pages":[{"width":612,"height":792,"pageArea":"Page1","boxes":[
///   {"kind":"field","path":"form1.Order.Name","x":18,"y":18,"w":340.16,"h":22.68}, ...]}]}
/// Boxes are named containers, fields and draws, in points from the
/// page's top left corner; a path joins the names of the named
/// containers around a node (page area content starts below the page area).
pub fn writeJson(res: Result, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var path: [1024]u8 = undefined;
    try w.writeAll("{\"pages\":[");
    for (res.pages, 0..) |p, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("\n{{\"width\":{d:.2},\"height\":{d:.2},\"pageArea\":", .{ p.w, p.h });
        try jsonString(w, p.area.name orelse "");
        try w.writeAll(",\"boxes\":[");
        var first = true;
        if (p.master) |m| for (m.children) |c| try jsonBox(w, c, 0, 0, &path, 0, &first, 0);
        for (p.content) |pl| try jsonBox(w, pl.box, pl.x, pl.y, &path, 0, &first, 0);
        try w.writeAll("]}");
    }
    try w.writeAll("\n],\"notes\":[");
    for (res.notes, 0..) |n, i| {
        if (i > 0) try w.writeByte(',');
        try jsonString(w, n);
    }
    try w.writeAll("]}\n");
}

fn jsonBox(w: *std.Io.Writer, b: *const Box, ox: f64, oy: f64, path: *[1024]u8, len: usize, first: *bool, depth: usize) std.Io.Writer.Error!void {
    if (depth > max_depth + 4) return;
    const x = ox + b.x;
    const y = oy + b.y;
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
        try w.print(",\"x\":{d:.2},\"y\":{d:.2},\"w\":{d:.2},\"h\":{d:.2}}}", .{ x, y, b.w, b.h });
    }
    for (b.children) |c| try jsonBox(w, c, x, y, path, plen, first, depth + 1);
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
        const view = (try xfa.formView(l.doc, l.arena.allocator(), .{})) orelse return error.NoXfa;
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
