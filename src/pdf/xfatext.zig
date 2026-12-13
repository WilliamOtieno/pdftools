//! XFA text: the fonts and paragraphs of plain and rich text, and its
//! layout in lines (XFA 3.3 "Text", "Rich Text Reference"). xfalayout.zig
//! measures with it, xfapages.zig draws what it lays out.
//!
//! Fonts (the `<font>` element, or the styles of rich text): typeface,
//! weight and posture (resolved to a face of xfafont.zig, so characters
//! are measured with the font that draws them), size, colour, underline,
//! overline and line-through (single or double, all or by word),
//! baseline shift, letter spacing, horizontal and vertical scale, and
//! pair kerning.
//!
//! Paragraphs (the `<para>` element, or the styles of a rich text block):
//! alignment left, center, right, justify (every line but a paragraph's
//! last spread to the width), justifyAll and radix (the radix of a number
//! at radixOffset from the right); margins, text indent, space above and
//! below, line height, tab stops (left, center, right and decimal, with
//! dot or rule leaders) and the default tab interval.
//!
//! Rich text (exData text/html, XFA's XHTML subset): html, body, p, div,
//! h1-h6, span, b, strong, i, em, u, s, strike, del, sup, sub, br, ol, ul
//! and li, with the CSS properties font, font-family, font-size,
//! font-weight, font-style, color, text-decoration, vertical-align,
//! letter-spacing, kerning-mode, margin(-top, -bottom, -left, -right),
//! text-indent, text-align, line-height, tab-stops, tab-interval,
//! xfa-tab-count, xfa-spacerun, xfa-font-horizontal-scale and
//! xfa-font-vertical-scale. A span with xfa:embed shows another field's
//! value (embedType som or uri, embedMode formatted or raw).
//!
//! Lines break at spaces and after hyphens, inside a word only when it
//! does not fit a line of its own. Line heights follow the font (as XFA
//! viewers measure them): the first line of a block is
//! max(1, lineHeight - lineGap) font sizes high, the others
//! max(1.2, lineHeight) or the paragraph's lineHeight.
const std = @import("std");
const Allocator = std.mem.Allocator;
const xml = @import("xml.zig");
const std14 = @import("std14.zig");
const xfafont = @import("xfafont.zig");

pub const Error = error{ OutOfMemory, TooComplex };

/// Bytes of one text block, and lines of it.
pub const max_text = 1 << 16;
pub const max_lines = 4000;
/// Rich text elements nested deeper are read as their text.
const max_depth = 64;
/// Runs of one rich text, at most.
const max_runs = 1 << 14;

pub const Color = [3]f32;
pub const black: Color = .{ 0, 0, 0 };

// Fonts and paragraphs

pub const Font = struct {
    /// As the template names it.
    typeface: []const u8 = "Courier",
    bold: bool = false,
    italic: bool = false,
    /// The Standard 14 font standing for the face (no font programs).
    metrics: *const std14.Metrics = &std14.courier,
    face: ?*xfafont.Face = null,
    size: f64 = 10,
    color: Color = black,
    underline: u2 = 0,
    underline_word: bool = false,
    overline: u2 = 0,
    overline_word: bool = false,
    line_through: u2 = 0,
    line_through_word: bool = false,
    /// Points, up.
    baseline_shift: f64 = 0,
    /// Points added after each character.
    letter_spacing: f64 = 0,
    h_scale: f64 = 1,
    v_scale: f64 = 1,
    kerning: bool = false,

    pub fn glyph(f: Font, cp: u21) xfafont.Glyph {
        if (f.face) |fc| return fc.glyph(cp);
        const m = f.metrics;
        const code: u8 = if (m.isSymbolic())
            (if (cp < 0x80) @intCast(cp) else '?')
        else
            std14.unicodeToWinAnsi(cp) orelse std14.fallbackChar(cp) orelse '?';
        return .{ .key = code, .adv = @as(f64, @floatFromInt(m.widths[code])) / 1000 };
    }

    /// The advance of a glyph as drawn, points.
    pub fn advance(f: Font, g: xfafont.Glyph) f64 {
        return g.adv * f.size * f.h_scale + f.letter_spacing;
    }

    /// Width of UTF-8 text on one line, points.
    pub fn width(f: Font, s: []const u8) f64 {
        var w: f64 = 0;
        var it = Codepoints.init(s);
        var prev: ?xfafont.Glyph = null;
        while (it.next()) |cp| {
            const g = f.glyph(cp);
            w += f.advance(g);
            if (f.kerning) if (prev) |p| if (f.face) |fc| {
                w += fc.kerning(p, g) * f.size * f.h_scale;
            };
            prev = g;
        }
        return w;
    }

    /// Ascent above the baseline, points.
    pub fn ascent(f: Font) f64 {
        const asc = if (f.face) |fc| fc.ascent() else @as(f64, @floatFromInt(f.metrics.ascent)) / 1000;
        return asc * f.size * f.v_scale;
    }

    /// Descent below the baseline, points.
    pub fn descent(f: Font) f64 {
        const d = if (f.face) |fc| fc.descent() else @as(f64, @floatFromInt(@abs(f.metrics.descent))) / 1000;
        return d * f.size * f.v_scale;
    }

    /// First line and other lines' heights (without a paragraph line height).
    pub fn lineHeights(f: Font) [2]f64 {
        const lf = if (f.face) |fc| fc.lineFactors() else [2]f64{ 1.2, 0.2 };
        const s = f.size * f.v_scale;
        return .{ @max(1, lf[0] - lf[1]) * s, @max(1.2, lf[0]) * s };
    }

    /// Underline, line-through and overline positions (points above the
    /// baseline) and thickness.
    pub fn decorations(f: Font) struct { under: f64, strike: f64, over: f64, thick: f64, strike_thick: f64 } {
        const s = f.size * f.v_scale;
        if (f.face) |fc| if (fc.primary()) |p| return .{
            .under = p.underline_pos * s,
            .strike = p.strike_pos * s,
            .over = p.ascent * s,
            .thick = @max(0.25, p.underline_thickness * s),
            .strike_thick = @max(0.25, p.strike_thickness * s),
        };
        return .{ .under = -0.12 * s, .strike = 0.28 * s, .over = 0.75 * s, .thick = @max(0.5, s / 20), .strike_thick = @max(0.5, s / 20) };
    }

    pub fn decorated(f: Font) bool {
        return f.underline > 0 or f.overline > 0 or f.line_through > 0;
    }
};

pub const HAlign = enum { left, center, right, justify, justify_all, radix };
pub const VAlign = enum { top, middle, bottom };

pub const TabAlign = enum { left, center, right, decimal };
pub const Leader = enum { none, dot, rule };

pub const TabStop = struct {
    /// From the left margin, points.
    pos: f64,
    alignment: TabAlign = .left,
    leader: Leader = .none,
};

pub const Para = struct {
    h_align: HAlign = .left,
    v_align: VAlign = .top,
    margin_left: f64 = 0,
    margin_right: f64 = 0,
    space_above: f64 = 0,
    space_below: f64 = 0,
    indent: f64 = 0,
    line_height: ?f64 = null,
    /// hAlign radix: the radix lies this far from the right (points).
    radix_offset: f64 = 0,
    radix: u21 = '.',
    /// Tab stops every this many points after the last stop (null: half
    /// an inch).
    tab_default: ?f64 = null,
    tab_stops: []const TabStop = &.{},
};

// Text

pub const RunKind = enum { text, tab, br };

pub const Run = struct {
    kind: RunKind = .text,
    /// UTF-8 text (text runs).
    text: []const u8 = "",
    font: *const Font,
};

pub const Paragraph = struct {
    para: Para,
    /// Font of an empty paragraph's line.
    font: *const Font,
    runs: []const Run = &.{},
};

/// Text as paragraphs of runs: plain text (a paragraph per line, one
/// font), or rich text.
pub const Rich = struct {
    paras: []const Paragraph = &.{},
    /// The `<para>` of the field or draw: space above and below the whole
    /// text, and its margins on either side of every paragraph.
    above: f64 = 0,
    below: f64 = 0,
    pad_left: f64 = 0,
    pad_right: f64 = 0,
    /// Showing other fields' values (xfa:embed).
    embeds: bool = false,

    /// The text without styles: a line per paragraph.
    pub fn plainText(r: *const Rich, a: Allocator) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (r.paras, 0..) |p, i| {
            if (i > 0) try out.append(a, '\n');
            for (p.runs) |run| switch (run.kind) {
                .text => try out.appendSlice(a, run.text),
                .tab => try out.append(a, '\t'),
                .br => try out.append(a, '\n'),
            };
            if (out.items.len > max_text) break;
        }
        return out.items;
    }

    pub fn isEmpty(r: *const Rich) bool {
        for (r.paras) |p| for (p.runs) |run| switch (run.kind) {
            .text => if (run.text.len > 0) return false,
            else => return false,
        };
        return true;
    }
};

/// Plain text as paragraphs: one per line ('\n'), tabs as tabs, other
/// control characters dropped.
pub fn plain(a: Allocator, font: *const Font, para0: Para, s0: []const u8) Error!*Rich {
    const s = s0[0..@min(s0.len, max_text)];
    const para = inner(para0);
    var paras: std.ArrayList(Paragraph) = .empty;
    var lines = std.mem.splitScalar(u8, s, '\n');
    while (lines.next()) |line| {
        if (paras.items.len >= max_lines) break;
        var runs: std.ArrayList(Run) = .empty;
        var start: usize = 0;
        var i: usize = 0;
        while (i <= line.len) : (i += 1) {
            if (i < line.len and line[i] != '\t') continue;
            if (i > start) try runs.append(a, .{ .text = line[start..i], .font = font });
            if (i < line.len) try runs.append(a, .{ .kind = .tab, .font = font });
            start = i + 1;
        }
        try paras.append(a, .{ .para = para, .font = font, .runs = runs.items });
    }
    const r = try a.create(Rich);
    r.* = outer(para0, paras.items);
    return r;
}

/// A paragraph style with the block's spacing and margins taken out.
fn inner(p: Para) Para {
    var q = p;
    q.space_above = 0;
    q.space_below = 0;
    q.margin_left = 0;
    q.margin_right = 0;
    return q;
}

fn outer(p: Para, paras: []const Paragraph) Rich {
    return .{ .paras = paras, .above = p.space_above, .below = p.space_below, .pad_left = p.margin_left, .pad_right = p.margin_right };
}

/// UTF-8 code points; invalid bytes are read as Latin-1.
pub const Codepoints = struct {
    s: []const u8,
    i: usize = 0,

    pub fn init(s: []const u8) Codepoints {
        return .{ .s = s };
    }

    pub fn next(it: *Codepoints) ?u21 {
        if (it.i >= it.s.len) return null;
        const c = it.s[it.i];
        const n = std.unicode.utf8ByteSequenceLength(c) catch {
            it.i += 1;
            return c;
        };
        if (it.i + n > it.s.len) {
            it.i += 1;
            return c;
        }
        const cp = std.unicode.utf8Decode(it.s[it.i .. it.i + n]) catch {
            it.i += 1;
            return c;
        };
        it.i += n;
        return cp;
    }
};

// Layout

pub const ItemKind = enum { glyph, space, tab };

pub const Item = struct {
    kind: ItemKind,
    cp: u21,
    g: xfafont.Glyph,
    font: *const Font,
    /// From the start of the line, points.
    x: f64,
    /// Advance, points (kerning and letter spacing included).
    adv: f64,
    leader: Leader = .none,
};

pub const Line = struct {
    items: []const Item,
    /// Offset from the left of the text area: margin and indent.
    x: f64,
    /// Margin on the right of the text area.
    right: f64 = 0,
    /// Without trailing spaces.
    width: f64,
    h: f64,
    /// Below the baseline, points.
    descent: f64,
    para: *const Para,
    /// The last line of its paragraph.
    last: bool,
    /// Spaces between words (justification spreads them).
    gaps: usize,
};

pub const Block = struct {
    lines: []const Line = &.{},
    /// Widest line, with its margins.
    w: f64 = 0,
    /// All lines with paragraph spacing.
    h: f64 = 0,
    /// Space above each line, by line (paragraph spacing).
    above: []const f64 = &.{},
};

const Tok = struct {
    kind: ItemKind,
    cp: u21 = ' ',
    g: xfafont.Glyph = .{},
    font: *const Font,
    adv: f64 = 0,
    /// A line may break after this glyph (a hyphen).
    break_after: bool = false,
    /// A hard line break.
    br: bool = false,
};

/// Embedded field values (xfa:embed): the value a reference names (null:
/// none); error.TooComplex when the lookups have taken too much work.
pub const Resolver = struct {
    ctx: *anyopaque,
    resolve: *const fn (ctx: *anyopaque, ref: []const u8, uri: bool, raw: bool) Error!?[]const u8,
};

/// Lay out text in lines no wider than `wrap_w` (null: a line per
/// paragraph and line break).
pub fn layout(a: Allocator, rich: *const Rich, wrap_w: ?f64) Error!Block {
    var lines: std.ArrayList(Line) = .empty;
    var above: std.ArrayList(f64) = .empty;
    var h: f64 = rich.above;
    var block_above = rich.above;
    var maxw: f64 = 0;
    var first_line = true;
    var toks: std.ArrayList(Tok) = .empty;
    var budget: usize = max_text * 2;
    for (rich.paras) |*p| {
        if (lines.items.len >= max_lines) break;
        const para = &p.para;
        toks.clearRetainingCapacity();
        try tokens(a, p, &toks, &budget);
        var pending_above = para.space_above;
        const pad_l = rich.pad_left;
        const pad_r = rich.pad_right;
        var start: usize = 0;
        var para_first = true;
        while (true) {
            if (lines.items.len >= max_lines) break;
            const indent = if (para_first) para.indent else 0;
            const left = @max(0, pad_l + para.margin_left + indent);
            const avail: f64 = if (wrap_w) |ww| @max(0, ww - left - para.margin_right - pad_r) else std.math.inf(f64);
            const br = breakLine(toks.items, start, avail, para, indent);
            var ln = try buildLine(a, toks.items[start..br.end], para, p.font, left, indent, first_line);
            ln.last = br.hard or br.next >= toks.items.len;
            ln.right = para.margin_right + pad_r;
            try lines.append(a, ln);
            try above.append(a, block_above + pending_above);
            h += pending_above + ln.h;
            pending_above = 0;
            block_above = 0;
            maxw = @max(maxw, left + ln.width + para.margin_right + pad_r);
            first_line = false;
            para_first = br.hard;
            var next = br.next;
            // The spaces where the line broke start no line.
            if (!br.hard) while (next < toks.items.len and toks.items[next].kind == .space) {
                next += 1;
            };
            if (next >= toks.items.len) {
                if (br.hard and next == toks.items.len and br.end < toks.items.len) {
                    // A line break at the end leaves an empty line.
                    start = next;
                    continue;
                }
                break;
            }
            start = next;
        }
        h += para.space_below;
    }
    h += rich.below;
    return .{ .lines = lines.items, .w = maxw, .h = h, .above = above.items };
}

/// The glyphs of a paragraph.
fn tokens(a: Allocator, p: *const Paragraph, out: *std.ArrayList(Tok), budget: *usize) Error!void {
    for (p.runs) |run| {
        switch (run.kind) {
            .tab => try out.append(a, .{ .kind = .tab, .font = run.font }),
            .br => try out.append(a, .{ .kind = .space, .font = run.font, .br = true }),
            .text => {
                const s = run.text;
                var it = Codepoints.init(s);
                var prev: ?usize = null;
                while (it.next()) |cp0| {
                    if (budget.* == 0) return;
                    budget.* -= 1;
                    var cp = cp0;
                    if (cp == '\r') continue;
                    if (cp == '\n' or cp == 0x2028 or cp == 0x2029) {
                        try out.append(a, .{ .kind = .space, .font = run.font, .br = true });
                        prev = null;
                        continue;
                    }
                    if (cp == '\t') {
                        try out.append(a, .{ .kind = .tab, .font = run.font });
                        prev = null;
                        continue;
                    }
                    if (cp < 0x20 or (cp >= 0x7F and cp < 0xA0) or isInvisible(cp)) continue;
                    const space = cp == ' ' or cp == 0x3000;
                    if (cp == 0xA0) cp = 0xA0;
                    const f = run.font.*;
                    const g = f.glyph(cp);
                    var adv = f.advance(g);
                    if (f.kerning) if (prev) |pi| {
                        const pt = &out.items[pi];
                        if (pt.font == run.font) if (f.face) |fc| {
                            pt.adv += fc.kerning(pt.g, g) * f.size * f.h_scale;
                        };
                    };
                    if (!std.math.isFinite(adv)) adv = 0;
                    try out.append(a, .{
                        .kind = if (space) .space else .glyph,
                        .cp = cp,
                        .g = g,
                        .font = run.font,
                        .adv = adv,
                        .break_after = cp == '-' or cp == 0x2010 or cp == 0x2013 or cp == 0x200B,
                    });
                    prev = out.items.len - 1;
                }
            },
        }
    }
}

fn isInvisible(cp: u21) bool {
    return switch (cp) {
        0xAD, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0xFEFF => cp != 0x200B,
        else => false,
    };
}

const Break = struct { end: usize, next: usize, hard: bool = false };

/// Where the line starting at `start` ends: after the last word that
/// fits, or inside the first word when none does; at a line break.
fn breakLine(toks: []const Tok, start: usize, avail: f64, para: *const Para, indent: f64) Break {
    var x: f64 = 0;
    var last: ?Break = null;
    var i = start;
    while (i < toks.len) : (i += 1) {
        const t = toks[i];
        if (t.br) return .{ .end = i, .next = i + 1, .hard = true };
        var adv = t.adv;
        if (t.kind == .tab) adv = tabAdvance(toks, i, x, para, indent).adv;
        if (t.kind == .space) {
            if (x + adv > avail + 0.001 and i > start) return .{ .end = i, .next = i + 1 };
            last = .{ .end = i, .next = i + 1 };
            x += adv;
            continue;
        }
        if (x + adv > avail + 0.001 and i > start) {
            if (last) |l| return l;
            return .{ .end = i, .next = i };
        }
        x += adv;
        if (t.break_after and i + 1 < toks.len and toks[i + 1].kind == .glyph) last = .{ .end = i + 1, .next = i + 1 };
    }
    return .{ .end = toks.len, .next = toks.len };
}

const TabAdv = struct { adv: f64, leader: Leader };

/// The advance of the tab at toks[i], the line's text before it being
/// `x` wide.
fn tabAdvance(toks: []const Tok, i: usize, x: f64, para: *const Para, indent: f64) TabAdv {
    const pos = x + @max(0, indent);
    for (para.tab_stops) |st| {
        if (st.pos <= pos + 0.001) continue;
        var seg: f64 = 0;
        var before_radix: ?f64 = null;
        var j = i + 1;
        while (j < toks.len and toks[j].kind != .tab and !toks[j].br) : (j += 1) {
            if (st.alignment == .decimal and before_radix == null and toks[j].cp == para.radix) before_radix = seg;
            seg += toks[j].adv;
        }
        const w = switch (st.alignment) {
            .left => st.pos - pos,
            .right => st.pos - pos - seg,
            .center => st.pos - pos - seg / 2,
            .decimal => st.pos - pos - (before_radix orelse seg),
        };
        return .{ .adv = @max(0, w), .leader = st.leader };
    }
    const interval = para.tab_default orelse 36;
    if (interval <= 0.5) return .{ .adv = 0, .leader = .none };
    var last_stop: f64 = 0;
    for (para.tab_stops) |st| last_stop = @max(last_stop, st.pos);
    const base = @max(last_stop, 0);
    const n = @floor((pos - base) / interval) + 1;
    return .{ .adv = @max(0, base + n * interval - pos), .leader = .none };
}

fn buildLine(a: Allocator, toks: []const Tok, para: *const Para, pfont: *const Font, left: f64, indent: f64, first: bool) Error!Line {
    var items = try a.alloc(Item, toks.len);
    var x: f64 = 0;
    var h: f64 = 0;
    var desc: f64 = 0;
    var width: f64 = 0;
    var gaps: usize = 0;
    var seen_glyph = false;
    var pending_gaps: usize = 0;
    for (toks, 0..) |t, i| {
        var adv = t.adv;
        var leader: Leader = .none;
        if (t.kind == .tab) {
            const ta = tabAdvance(toks, i, x, para, indent);
            adv = ta.adv;
            leader = ta.leader;
            pending_gaps = 0;
            seen_glyph = false;
        }
        items[i] = .{ .kind = t.kind, .cp = t.cp, .g = t.g, .font = t.font, .x = x, .adv = adv, .leader = leader };
        x += adv;
        if (t.kind != .space) {
            width = x;
            if (t.kind == .glyph) {
                if (seen_glyph) gaps += pending_gaps;
                pending_gaps = 0;
                seen_glyph = true;
            }
        } else if (seen_glyph) pending_gaps += 1;
        const lh = t.font.lineHeights();
        h = @max(h, if (first) lh[0] else para.line_height orelse lh[1]);
        desc = @max(desc, t.font.descent());
    }
    if (toks.len == 0) {
        const lh = pfont.lineHeights();
        h = if (first) lh[0] else para.line_height orelse lh[1];
        desc = pfont.descent();
    }
    return .{ .items = items, .x = left, .width = width, .h = h, .descent = desc, .para = para, .last = false, .gaps = gaps };
}

/// How a line is placed in an area `avail` wide (its margins taken off):
/// where it starts, and the space added after each word gap and each
/// character (justification).
pub const Placement = struct { dx: f64, per_gap: f64 = 0, per_char: f64 = 0 };

pub fn place(ln: *const Line, avail: f64) Placement {
    const p = ln.para;
    const free = avail - ln.width;
    switch (p.h_align) {
        .left => return .{ .dx = 0 },
        .center => return .{ .dx = free / 2 },
        .right => return .{ .dx = free },
        .justify, .justify_all => {
            if (free <= 0) return .{ .dx = 0 };
            if (p.h_align == .justify and ln.last) return .{ .dx = 0 };
            if (ln.gaps > 0) return .{ .dx = 0, .per_gap = free / @as(f64, @floatFromInt(ln.gaps)) };
            if (p.h_align == .justify_all) {
                var chars: usize = 0;
                for (ln.items) |it| if (it.kind == .glyph and it.x + it.adv <= ln.width + 0.001) {
                    chars += 1;
                };
                if (chars > 1) return .{ .dx = 0, .per_char = free / @as(f64, @floatFromInt(chars - 1)) };
            }
            return .{ .dx = 0 };
        },
        .radix => {
            var rx = ln.width;
            for (ln.items) |it| if (it.cp == p.radix and it.kind == .glyph) {
                rx = it.x;
                break;
            };
            return .{ .dx = avail - p.radix_offset - rx };
        },
    }
}

/// The x of each item of a placed line (from the line start), with
/// justification.
pub fn positions(a: Allocator, ln: *const Line, pl: Placement) Error![]f64 {
    const xs = try a.alloc(f64, ln.items.len);
    var extra: f64 = 0;
    var seen_glyph = false;
    var pending: usize = 0;
    var chars: usize = 0;
    for (ln.items, xs) |it, *x| {
        if (it.kind == .glyph) {
            if (seen_glyph) extra += @as(f64, @floatFromInt(pending)) * pl.per_gap;
            pending = 0;
            if (chars > 0) extra += pl.per_char;
            chars += 1;
            seen_glyph = true;
        } else if (it.kind == .space and seen_glyph) {
            pending += 1;
        } else if (it.kind == .tab) {
            pending = 0;
            seen_glyph = false;
        }
        x.* = pl.dx + it.x + extra;
    }
    return xs;
}

/// Glyphs of one line of text in one font, not wrapped (comb fields,
/// barcode text).
pub fn shape(a: Allocator, font: *const Font, s: []const u8) Error![]Item {
    var items: std.ArrayList(Item) = .empty;
    var it = Codepoints.init(s[0..@min(s.len, max_text)]);
    var x: f64 = 0;
    while (it.next()) |cp| {
        if (cp < 0x20 or isInvisible(cp)) continue;
        const g = font.glyph(cp);
        const adv = font.advance(g);
        try items.append(a, .{ .kind = if (cp == ' ') .space else .glyph, .cp = cp, .g = g, .font = font, .x = x, .adv = adv });
        x += adv;
    }
    return items.items;
}

// Rich text

/// Fonts by typeface, weight and posture.
pub const FaceFn = struct {
    ctx: *anyopaque,
    face: *const fn (ctx: *anyopaque, typeface: []const u8, bold: bool, italic: bool) Error!?*xfafont.Face,
};

/// Give a font its face (and the Standard 14 font standing for it) by
/// its typeface, weight and posture.
pub fn resolve(f: *Font, faces: ?FaceFn) Error!void {
    f.metrics = xfafont.std14For(xfafont.classify(f.typeface), f.bold, f.italic);
    f.face = null;
    if (faces) |ff| f.face = try ff.face(ff.ctx, f.typeface, f.bold, f.italic);
}

const RichBuilder = struct {
    a: Allocator,
    faces: ?FaceFn,
    resolver: ?Resolver,
    paras: std.ArrayList(Paragraph) = .empty,
    runs: std.ArrayList(Run) = .empty,
    para: Para,
    para_font: *const Font,
    /// The paragraph has content (or was opened by a block element).
    open: bool = false,
    /// The last character added was a space (collapsing whitespace).
    space: bool = true,
    count: usize = 0,
    embeds: bool = false,
    list_depth: usize = 0,
    bytes: usize = 0,

    fn font(rb: *RichBuilder, st: *const Font) Error!*const Font {
        const f = try rb.a.create(Font);
        f.* = st.*;
        try resolve(f, rb.faces);
        return f;
    }

    fn addRun(rb: *RichBuilder, r: Run) Error!void {
        if (rb.count >= max_runs or rb.bytes >= max_text) return;
        rb.count += 1;
        rb.bytes += r.text.len;
        try rb.runs.append(rb.a, r);
        rb.open = true;
    }

    fn text(rb: *RichBuilder, s: []const u8, st: *const Font, pre: bool) Error!void {
        var out: std.ArrayList(u8) = .empty;
        for (s) |ch| {
            if (out.items.len + rb.bytes >= max_text) break;
            const ws = ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
            if (pre) {
                try out.append(rb.a, if (ch == '\n' or ch == '\r') ' ' else ch);
                rb.space = ch == ' ';
            } else if (ws) {
                if (!rb.space) try out.append(rb.a, ' ');
                rb.space = true;
            } else {
                try out.append(rb.a, ch);
                rb.space = false;
            }
        }
        if (out.items.len == 0) return;
        try rb.addRun(.{ .text = out.items, .font = try rb.font(st) });
    }

    fn breakLine(rb: *RichBuilder, st: *const Font) Error!void {
        try rb.trimEnd();
        try rb.addRun(.{ .kind = .br, .font = try rb.font(st) });
        rb.space = true;
    }

    fn trimEnd(rb: *RichBuilder) Error!void {
        // A space at the end of a line is not drawn.
        if (rb.runs.items.len == 0) return;
        const last = &rb.runs.items[rb.runs.items.len - 1];
        if (last.kind == .text and last.text.len > 0 and last.text[last.text.len - 1] == ' ') last.text = last.text[0 .. last.text.len - 1];
    }

    fn endPara(rb: *RichBuilder) Error!void {
        if (!rb.open and rb.runs.items.len == 0) return;
        try rb.trimEnd();
        try rb.paras.append(rb.a, .{ .para = rb.para, .font = rb.para_font, .runs = try rb.runs.toOwnedSlice(rb.a) });
        rb.open = false;
        rb.space = true;
    }
};

const ns_xfa_data = "http://www.xfa.org/schema/xfa-data/1.0/";

/// Rich text (an exData element's XHTML) as paragraphs, starting from the
/// field's or draw's font and paragraph; `resolver` gives the values of
/// other fields it shows (xfa:embed).
pub fn parseRich(a: Allocator, el: *const xml.Node, base: Font, para0: Para, faces: ?FaceFn, resolver: ?Resolver) Error!*Rich {
    const para = inner(para0);
    var rb: RichBuilder = .{ .a = a, .faces = faces, .resolver = resolver, .para = para, .para_font = undefined };
    rb.para_font = try rb.font(&base);
    try walk(&rb, el, base, para, 0);
    try rb.endPara();
    const r = try a.create(Rich);
    r.* = outer(para0, rb.paras.items);
    r.embeds = rb.embeds;
    return r;
}

fn isBlock(local: []const u8) bool {
    const blocks = [_][]const u8{ "p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "table", "blockquote", "pre", "dd", "dt" };
    for (blocks) |b| if (std.ascii.eqlIgnoreCase(local, b)) return true;
    return false;
}

fn walk(rb: *RichBuilder, n: *const xml.Node, st0: Font, para0: Para, depth: usize) Error!void {
    for (n.children.items) |c| {
        switch (c.kind) {
            .text, .cdata => {
                if (depth == 0 and std.mem.trim(u8, c.text, " \t\r\n").len == 0) continue;
                try rb.text(c.text, &st0, false);
            },
            .element => try element(rb, c, st0, para0, depth),
            else => {},
        }
    }
}

fn element(rb: *RichBuilder, c: *const xml.Node, st0: Font, para0: Para, depth: usize) Error!void {
    if (depth > max_depth) return;
    const local = c.localName();
    var st = st0;
    var para = para0;
    var spacerun = false;
    var tabs: usize = 0;
    // Element defaults.
    if (eqlI(local, "b") or eqlI(local, "strong")) st.bold = true;
    if (eqlI(local, "i") or eqlI(local, "em")) st.italic = true;
    if (eqlI(local, "u")) st.underline = 1;
    if (eqlI(local, "s") or eqlI(local, "strike") or eqlI(local, "del")) st.line_through = 1;
    if (eqlI(local, "sup") or eqlI(local, "sub")) {
        const up = eqlI(local, "sup");
        st.baseline_shift += (if (up) @as(f64, 0.33) else -0.15) * st.size;
        st.size *= 0.66;
    }
    if (local.len == 2 and (local[0] == 'h' or local[0] == 'H') and local[1] >= '1' and local[1] <= '6') {
        const scale = [_]f64{ 2, 1.5, 1.17, 1, 0.83, 0.67 };
        st.size *= scale[local[1] - '1'];
        st.bold = true;
    }
    const block = isBlock(local);
    const list = eqlI(local, "ol") or eqlI(local, "ul");
    // Margins are not inherited: a block's add to those around it.
    const outer_l = para.margin_left;
    const outer_r = para.margin_right;
    para.space_above = 0;
    para.space_below = 0;
    para.margin_left = 0;
    para.margin_right = 0;
    if (c.attr("style")) |style| try applyStyle(rb.a, style, &st, &para, &spacerun, &tabs, st0.size);
    if (block or list) {
        para.margin_left += outer_l;
        para.margin_right += outer_r;
    } else {
        para.space_above = para0.space_above;
        para.space_below = para0.space_below;
        para.margin_left = outer_l;
        para.margin_right = outer_r;
    }
    if (eqlI(local, "font")) {
        if (c.attr("face")) |f| st.typeface = firstFamily(f);
        if (c.attr("color")) |col| if (parseCssColor(col)) |v| {
            st.color = v;
        };
    }
    if (eqlI(local, "br")) return rb.breakLine(&st);
    if (eqlI(local, "span") or eqlI(local, "a") or eqlI(local, "font") or !block) {
        if (c.attrLocal("embed")) |ref| {
            const etype = c.attrLocal("embedType") orelse "uri";
            const mode = c.attrLocal("embedMode") orelse "formatted";
            rb.embeds = true;
            const r = rb.resolver orelse return;
            // Nothing more is shown past the limits: not looked up.
            if (rb.count >= max_runs or rb.bytes >= max_text) return;
            const v = (try r.resolve(r.ctx, ref, !eqlI(etype, "som"), eqlI(mode, "raw"))) orelse return;
            if (v.len == 0) return;
            try rb.addRun(.{ .text = v[0..@min(v.len, max_text)], .font = try rb.font(&st) });
            rb.space = v[v.len - 1] == ' ';
            return;
        }
    }
    if (tabs > 0) {
        for (0..@min(tabs, 64)) |_| try rb.addRun(.{ .kind = .tab, .font = try rb.font(&st) });
        rb.space = false;
    }
    if (list) {
        try rb.endPara();
        rb.list_depth += 1;
        defer rb.list_depth -= 1;
        var number: usize = 0;
        for (c.children.items) |li| {
            if (li.kind != .element) continue;
            if (!eqlI(li.localName(), "li")) {
                try element(rb, li, st, para, depth + 1);
                continue;
            }
            number += 1;
            var lst = st;
            var lpara = para;
            var sr = false;
            var tc: usize = 0;
            if (li.attr("style")) |s| try applyStyle(rb.a, s, &lst, &lpara, &sr, &tc, st.size);
            lpara.margin_left += 18 * @as(f64, @floatFromInt(rb.list_depth));
            lpara.indent = -18;
            lpara.tab_stops = &.{};
            try rb.endPara();
            rb.para = lpara;
            rb.para_font = try rb.font(&lst);
            const marker = if (eqlI(local, "ol")) try std.fmt.allocPrint(rb.a, "{d}.", .{number}) else "\u{2022}";
            try rb.addRun(.{ .text = marker, .font = try rb.font(&lst) });
            try rb.addRun(.{ .kind = .tab, .font = try rb.font(&lst) });
            rb.space = true;
            try walk(rb, li, lst, lpara, depth + 1);
            try rb.endPara();
        }
        return;
    }
    if (block) {
        try rb.endPara();
        rb.para = para;
        rb.para_font = try rb.font(&st);
        rb.open = true;
        try walk(rb, c, st, para, depth + 1);
        try rb.endPara();
        return;
    }
    if (eqlI(local, "body") or eqlI(local, "html")) {
        // Body styles are the defaults of its paragraphs.
        rb.para = para;
        rb.para_font = try rb.font(&st);
        try walk(rb, c, st, para, depth + 1);
        return;
    }
    if (spacerun) {
        for (c.children.items) |t| if (t.kind == .text or t.kind == .cdata) try rb.text(t.text, &st, true);
        return;
    }
    try walk(rb, c, st, para, depth + 1);
}

fn eqlI(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn firstFamily(s: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, s, ',');
    const f = std.mem.trim(u8, it.next() orelse s, " \t\r\n");
    if (f.len >= 2 and (f[0] == '\'' or f[0] == '"') and f[f.len - 1] == f[0]) return f[1 .. f.len - 1];
    return f;
}

/// A CSS length in points; `em` is relative to `font_size`, `%` too.
pub fn cssLength(s0: []const u8, font_size: f64) ?f64 {
    const s = std.mem.trim(u8, s0, " \t\r\n");
    var end: usize = 0;
    if (end < s.len and (s[end] == '-' or s[end] == '+')) end += 1;
    var digits = false;
    while (end < s.len and (std.ascii.isDigit(s[end]) or s[end] == '.')) : (end += 1) {
        if (s[end] != '.') digits = true;
    }
    if (!digits or end > 32) return null;
    const v = std.fmt.parseFloat(f64, s[0..end]) catch return null;
    const unit = std.mem.trim(u8, s[end..], " \t");
    const k: f64 = if (unit.len == 0 or eqlI(unit, "pt")) 1 else if (eqlI(unit, "in")) 72 else if (eqlI(unit, "mm")) 72.0 / 25.4 else if (eqlI(unit, "cm")) 72.0 / 2.54 else if (eqlI(unit, "px")) 0.75 else if (eqlI(unit, "pc")) 12 else if (eqlI(unit, "mp")) 0.001 else if (eqlI(unit, "em")) font_size else if (eqlI(unit, "%")) font_size / 100 else return null;
    const r = v * k;
    if (!std.math.isFinite(r)) return null;
    return std.math.clamp(r, -10_000, 10_000);
}

const named_colors = [_]struct { []const u8, [3]u8 }{
    .{ "black", .{ 0, 0, 0 } },          .{ "white", .{ 255, 255, 255 } },     .{ "red", .{ 255, 0, 0 } },
    .{ "green", .{ 0, 128, 0 } },        .{ "blue", .{ 0, 0, 255 } },          .{ "yellow", .{ 255, 255, 0 } },
    .{ "gray", .{ 128, 128, 128 } },     .{ "grey", .{ 128, 128, 128 } },      .{ "silver", .{ 192, 192, 192 } },
    .{ "maroon", .{ 128, 0, 0 } },       .{ "purple", .{ 128, 0, 128 } },      .{ "fuchsia", .{ 255, 0, 255 } },
    .{ "lime", .{ 0, 255, 0 } },         .{ "olive", .{ 128, 128, 0 } },       .{ "navy", .{ 0, 0, 128 } },
    .{ "teal", .{ 0, 128, 128 } },       .{ "aqua", .{ 0, 255, 255 } },        .{ "orange", .{ 255, 165, 0 } },
    .{ "magenta", .{ 255, 0, 255 } },    .{ "cyan", .{ 0, 255, 255 } },        .{ "brown", .{ 165, 42, 42 } },
    .{ "darkgray", .{ 169, 169, 169 } }, .{ "lightgray", .{ 211, 211, 211 } },
};

/// A CSS colour: #rgb, #rrggbb, rgb(r, g, b) or a name.
pub fn parseCssColor(s0: []const u8) ?Color {
    const s = std.mem.trim(u8, s0, " \t\r\n");
    if (s.len > 0 and s[0] == '#') {
        const h = s[1..];
        if (h.len == 6) {
            var c: Color = undefined;
            for (0..3) |i| c[i] = @as(f32, @floatFromInt(std.fmt.parseInt(u8, h[i * 2 .. i * 2 + 2], 16) catch return null)) / 255;
            return c;
        }
        if (h.len == 3) {
            var c: Color = undefined;
            for (0..3) |i| c[i] = @as(f32, @floatFromInt((std.fmt.parseInt(u8, h[i .. i + 1], 16) catch return null) * 17)) / 255;
            return c;
        }
        return null;
    }
    if (std.ascii.startsWithIgnoreCase(s, "rgb(") and s[s.len - 1] == ')') {
        var it = std.mem.splitScalar(u8, s[4 .. s.len - 1], ',');
        var c: Color = undefined;
        for (0..3) |i| {
            const part = std.mem.trim(u8, it.next() orelse return null, " \t");
            if (part.len > 0 and part[part.len - 1] == '%') {
                const v = std.fmt.parseFloat(f64, part[0 .. part.len - 1]) catch return null;
                c[i] = @floatCast(std.math.clamp(v / 100, 0, 1));
            } else {
                const v = std.fmt.parseFloat(f64, part) catch return null;
                c[i] = @floatCast(std.math.clamp(v, 0, 255) / 255);
            }
        }
        return c;
    }
    for (named_colors) |nc| if (eqlI(s, nc[0])) return .{ @as(f32, @floatFromInt(nc[1][0])) / 255, @as(f32, @floatFromInt(nc[1][1])) / 255, @as(f32, @floatFromInt(nc[1][2])) / 255 };
    return null;
}

/// Tab stops: "left 1in center 2in right leader(dot) 3in decimal 4in"
/// (alignments before and after are left and right; "align-" prefixes allowed).
pub fn parseTabStops(a: Allocator, s: []const u8, font_size: f64) Error![]const TabStop {
    var out: std.ArrayList(TabStop) = .empty;
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n,");
    var al: TabAlign = .left;
    var leader: Leader = .none;
    while (it.next()) |tok0| {
        if (out.items.len >= 64) break;
        var tok = tok0;
        if (std.ascii.startsWithIgnoreCase(tok, "align-")) tok = tok[6..];
        if (eqlI(tok, "left") or eqlI(tok, "before")) {
            al = .left;
        } else if (eqlI(tok, "right") or eqlI(tok, "after")) {
            al = .right;
        } else if (eqlI(tok, "center")) {
            al = .center;
        } else if (eqlI(tok, "decimal")) {
            al = .decimal;
        } else if (std.ascii.startsWithIgnoreCase(tok, "leader(")) {
            leader = if (lowerHas(tok, "dot")) .dot else if (lowerHas(tok, "rule")) .rule else .none;
        } else if (cssLength(tok, font_size)) |pos| {
            if (pos >= 0) try out.append(a, .{ .pos = pos, .alignment = al, .leader = leader });
            al = .left;
            leader = .none;
        }
    }
    std.mem.sort(TabStop, out.items, {}, struct {
        fn lt(_: void, x: TabStop, y: TabStop) bool {
            return x.pos < y.pos;
        }
    }.lt);
    return out.items;
}

fn lowerHas(s: []const u8, n: []const u8) bool {
    return std.ascii.findIgnoreCase(s, n) != null;
}

/// text-decoration: underline, overline, line-through, with double and
/// word.
fn decoration(v: []const u8, f: *Font) void {
    var it = std.mem.tokenizeAny(u8, v, " \t");
    var double = false;
    var word = false;
    var u = false;
    var o = false;
    var l = false;
    var none = false;
    while (it.next()) |t| {
        if (eqlI(t, "underline")) u = true else if (eqlI(t, "overline")) o = true else if (eqlI(t, "line-through")) l = true else if (eqlI(t, "double")) double = true else if (eqlI(t, "word")) word = true else if (eqlI(t, "none")) none = true;
    }
    if (none) {
        f.underline = 0;
        f.overline = 0;
        f.line_through = 0;
    }
    const n: u2 = if (double) 2 else 1;
    if (u) {
        f.underline = n;
        f.underline_word = word;
    }
    if (o) {
        f.overline = n;
        f.overline_word = word;
    }
    if (l) {
        f.line_through = n;
        f.line_through_word = word;
    }
}

fn applyStyle(a: Allocator, style: []const u8, st: *Font, para: *Para, spacerun: *bool, tabs: *usize, parent_size: f64) Error!void {
    // Font size first: em lengths of the other properties use it.
    var decls = std.mem.splitScalar(u8, style, ';');
    while (decls.next()) |d| {
        const colon = std.mem.indexOfScalar(u8, d, ':') orelse continue;
        const name = std.mem.trim(u8, d[0..colon], " \t\r\n");
        const v = std.mem.trim(u8, d[colon + 1 ..], " \t\r\n");
        if (eqlI(name, "font-size")) {
            if (cssLength(v, parent_size)) |s| if (s > 0) {
                st.size = @min(s, 1000);
            };
        } else if (eqlI(name, "font")) {
            // [style] [weight] size[/line-height] family
            var it = std.mem.tokenizeAny(u8, v, " \t");
            while (it.next()) |t| {
                if (eqlI(t, "italic") or eqlI(t, "oblique")) {
                    st.italic = true;
                } else if (eqlI(t, "bold") or eqlI(t, "bolder")) {
                    st.bold = true;
                } else if (cssLength(t[0 .. std.mem.indexOfScalar(u8, t, '/') orelse t.len], parent_size)) |s| {
                    if (s > 0) st.size = @min(s, 1000);
                    if (std.mem.indexOfScalar(u8, t, '/')) |sl| if (cssLength(t[sl + 1 ..], st.size)) |lh| if (lh > 0) {
                        para.line_height = lh;
                    };
                    st.typeface = firstFamily(it.rest());
                    break;
                }
            }
        }
    }
    decls = std.mem.splitScalar(u8, style, ';');
    const size = st.size;
    while (decls.next()) |d| {
        const colon = std.mem.indexOfScalar(u8, d, ':') orelse continue;
        const name = std.mem.trim(u8, d[0..colon], " \t\r\n");
        const v = std.mem.trim(u8, d[colon + 1 ..], " \t\r\n");
        if (v.len == 0) continue;
        if (eqlI(name, "font-family")) {
            st.typeface = firstFamily(v);
        } else if (eqlI(name, "font-weight")) {
            if (std.fmt.parseInt(u32, v, 10)) |wt| {
                st.bold = wt >= 600;
            } else |_| st.bold = eqlI(v, "bold") or eqlI(v, "bolder");
        } else if (eqlI(name, "font-style")) {
            st.italic = eqlI(v, "italic") or eqlI(v, "oblique");
        } else if (eqlI(name, "color")) {
            if (parseCssColor(v)) |c| st.color = c;
        } else if (eqlI(name, "text-decoration")) {
            decoration(v, st);
        } else if (eqlI(name, "vertical-align")) {
            if (eqlI(v, "super")) {
                st.baseline_shift += 0.33 * size;
                st.size *= 0.66;
            } else if (eqlI(v, "sub")) {
                st.baseline_shift -= 0.15 * size;
                st.size *= 0.66;
            } else if (eqlI(v, "baseline")) {
                st.baseline_shift = 0;
            } else if (cssLength(v, size)) |l| st.baseline_shift += l;
        } else if (eqlI(name, "letter-spacing")) {
            st.letter_spacing = if (eqlI(v, "normal")) 0 else cssLength(v, size) orelse st.letter_spacing;
        } else if (eqlI(name, "kerning-mode")) {
            st.kerning = eqlI(v, "pair");
        } else if (eqlI(name, "xfa-font-horizontal-scale")) {
            if (percent(v)) |p| st.h_scale = p;
        } else if (eqlI(name, "xfa-font-vertical-scale")) {
            if (percent(v)) |p| st.v_scale = p;
        } else if (eqlI(name, "margin-top")) {
            if (cssLength(v, size)) |l| para.space_above = @max(0, l);
        } else if (eqlI(name, "margin-bottom")) {
            if (cssLength(v, size)) |l| para.space_below = @max(0, l);
        } else if (eqlI(name, "margin-left")) {
            if (cssLength(v, size)) |l| para.margin_left = @max(0, l);
        } else if (eqlI(name, "margin-right")) {
            if (cssLength(v, size)) |l| para.margin_right = @max(0, l);
        } else if (eqlI(name, "margin")) {
            var vals: [4]f64 = undefined;
            var n: usize = 0;
            var it = std.mem.tokenizeAny(u8, v, " \t");
            while (it.next()) |t| {
                if (n == 4) break;
                vals[n] = @max(0, cssLength(t, size) orelse 0);
                n += 1;
            }
            if (n > 0) {
                const t = vals[0];
                const r = if (n > 1) vals[1] else t;
                const b = if (n > 2) vals[2] else t;
                const l = if (n > 3) vals[3] else r;
                para.space_above = t;
                para.margin_right = r;
                para.space_below = b;
                para.margin_left = l;
            }
        } else if (eqlI(name, "text-indent")) {
            if (cssLength(v, size)) |l| para.indent = l;
        } else if (eqlI(name, "text-align")) {
            para.h_align = if (eqlI(v, "center")) .center else if (eqlI(v, "right")) .right else if (eqlI(v, "justify")) .justify else if (eqlI(v, "justify-all") or eqlI(v, "justifyAll")) .justify_all else if (eqlI(v, "radix")) .radix else .left;
        } else if (eqlI(name, "line-height")) {
            if (eqlI(v, "normal")) {
                para.line_height = null;
            } else if (std.fmt.parseFloat(f64, v)) |m| {
                if (m > 0 and m < 100) para.line_height = m * size;
            } else |_| if (cssLength(v, size)) |l| if (l > 0) {
                para.line_height = @min(l, 1000);
            };
        } else if (eqlI(name, "tab-stops") or eqlI(name, "tab-stop")) {
            para.tab_stops = try parseTabStops(a, v, size);
        } else if (eqlI(name, "tab-interval")) {
            if (cssLength(v, size)) |l| if (l >= 0) {
                para.tab_default = l;
            };
        } else if (eqlI(name, "xfa-tab-count")) {
            tabs.* = std.fmt.parseInt(usize, v, 10) catch 0;
        } else if (eqlI(name, "xfa-spacerun")) {
            spacerun.* = eqlI(v, "yes");
        }
    }
}

fn percent(v: []const u8) ?f64 {
    const t = std.mem.trimEnd(u8, v, "% \t");
    const p = std.fmt.parseFloat(f64, t) catch return null;
    if (!std.math.isFinite(p) or p <= 0) return null;
    return std.math.clamp(p / 100, 0.01, 10);
}

// Tests

const testing = std.testing;

fn testFont() Font {
    return .{ .typeface = "Helvetica", .metrics = &std14.helvetica, .size = 10 };
}

test "plain text wraps at spaces, and inside words too long for a line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const font = testFont();
    // "aaaa" is 22.24pt wide in Helvetica 10pt.
    const tb = try layout(a, try plain(a, &font, .{}, "aaaa aaaa aaaa"), 50);
    try testing.expectEqual(@as(usize, 2), tb.lines.len);
    try testing.expectEqual(@as(usize, 9), tb.lines[0].items.len);
    try testing.expectApproxEqAbs(@as(f64, 22), tb.h, 1e-9);
    const long = try layout(a, try plain(a, &font, .{}, "aaaaaaaaaa"), 20);
    try testing.expect(long.lines.len >= 3);
    for (long.lines) |ln| try testing.expect(ln.width <= 20);
    const paras = try layout(a, try plain(a, &font, .{ .space_above = 2, .space_below = 3, .line_height = 15 }, "a\nb\nc"), null);
    try testing.expectEqual(@as(usize, 3), paras.lines.len);
    try testing.expectApproxEqAbs(@as(f64, 2 + 10 + 15 + 15 + 3), paras.h, 1e-9);
}

test "justified, radix and tabbed lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const font = testFont();
    const tb = try layout(a, try plain(a, &font, .{ .h_align = .justify }, "aa aa aa aa"), 40);
    try testing.expectEqual(@as(usize, 2), tb.lines.len);
    const pl = place(&tb.lines[0], 40);
    try testing.expect(pl.per_gap > 0);
    const xs = try positions(a, &tb.lines[0], pl);
    // The last character ends at the right edge.
    const last = tb.lines[0].items[tb.lines[0].items.len - 1];
    try testing.expectApproxEqAbs(@as(f64, 40), xs[xs.len - 1] + last.adv, 1e-6);
    // The last line is not spread.
    try testing.expectEqual(@as(f64, 0), place(&tb.lines[1], 40).per_gap);
    // Radix: the point 20pt from the right of a 100pt area.
    const rx = try layout(a, try plain(a, &font, .{ .h_align = .radix, .radix_offset = 20 }, "12.5"), null);
    const rp = place(&rx.lines[0], 100);
    try testing.expectApproxEqAbs(@as(f64, 80), rp.dx + rx.lines[0].items[2].x, 1e-9);
    // A right tab at 100pt: "x" ends there.
    const stops = [_]TabStop{.{ .pos = 100, .alignment = .right }};
    const tt = try layout(a, try plain(a, &font, .{ .tab_stops = &stops }, "a\tx"), null);
    const items = tt.lines[0].items;
    try testing.expectApproxEqAbs(@as(f64, 100), items[2].x + items[2].adv, 1e-9);
}

test "rich text: paragraphs, spans and styles" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try xml.parse(a,
        \\<exData contentType="text/html"><body xmlns="http://www.w3.org/1999/xhtml"><p style="margin-top:2pt;text-align:center">One <b>two</b>
        \\ <span style="font-size:14pt;color:#ff0000;text-decoration:underline">three</span></p>
        \\<p style="tab-stops: right 2in">a<span style="xfa-tab-count:1"/>b<br/>c <span style="xfa-spacerun:yes">  </span>d</p>
        \\<p><span xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/" xfa:embed="Name" xfa:embedType="som" xfa:embedMode="raw"/> e<sup>2</sup></p></body></exData>
    );
    var base = testFont();
    base.typeface = "Helvetica";
    const R = struct {
        fn resolve(_: *anyopaque, ref: []const u8, uri: bool, raw: bool) Error!?[]const u8 {
            return if (std.mem.eql(u8, ref, "Name") and !uri and raw) "Ada" else null;
        }
    };
    const r = try parseRich(a, doc.root().?, base, .{ .space_above = 1 }, null, .{ .ctx = undefined, .resolve = R.resolve });
    try testing.expectEqual(@as(f64, 1), r.above);
    try testing.expectEqual(@as(usize, 3), r.paras.len);
    try testing.expect(r.embeds);
    const p0 = r.paras[0];
    try testing.expectEqual(HAlign.center, p0.para.h_align);
    try testing.expectEqual(@as(f64, 2), p0.para.space_above);
    try testing.expectEqualStrings("One ", p0.runs[0].text);
    try testing.expectEqualStrings("two", p0.runs[1].text);
    try testing.expectEqualStrings("three", p0.runs[3].text);
    try testing.expectEqual(@as(f64, 14), p0.runs[3].font.size);
    try testing.expectEqual(@as(u2, 1), p0.runs[3].font.underline);
    try testing.expectEqual(@as(f32, 1), p0.runs[3].font.color[0]);
    const p1 = r.paras[1];
    try testing.expectEqual(@as(usize, 1), p1.para.tab_stops.len);
    try testing.expectEqual(TabAlign.right, p1.para.tab_stops[0].alignment);
    try testing.expectEqual(RunKind.tab, p1.runs[1].kind);
    try testing.expectEqual(RunKind.br, p1.runs[3].kind);
    try testing.expectEqualStrings("  ", p1.runs[5].text);
    const p2 = r.paras[2];
    try testing.expectEqualStrings("Ada", p2.runs[0].text);
    try testing.expect(p2.runs[2].font.baseline_shift > 0);
    // Laid out: the line break makes two lines of the second paragraph.
    const blk = try layout(a, r, null);
    try testing.expectEqual(@as(usize, 4), blk.lines.len);
    try testing.expectEqual(@as(u21, 'A'), blk.lines[3].items[0].cp);
    // The block's space above, then the first paragraph's margin.
    try testing.expectEqual(@as(f64, 3), blk.above[0]);
    const txt = try r.plainText(a);
    try testing.expect(std.mem.indexOf(u8, txt, "One two three") != null);
}

test "css values" {
    try testing.expectEqual(@as(?f64, 72), cssLength("1in", 10));
    try testing.expectEqual(@as(?f64, 15), cssLength("1.5em", 10));
    try testing.expectEqual(@as(?f64, null), cssLength("wide", 10));
    try testing.expectEqual(Color{ 1, 0, 0 }, parseCssColor("#f00").?);
    try testing.expectEqual(Color{ 0, 0, 1 }, parseCssColor("rgb(0, 0, 255)").?);
    try testing.expectEqual(Color{ 0, 0, 1 }, parseCssColor("Blue").?);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stops = try parseTabStops(arena.allocator(), "center 2in left leader(dot) 1in decimal 3in", 10);
    try testing.expectEqual(@as(usize, 3), stops.len);
    try testing.expectEqual(@as(f64, 72), stops[0].pos);
    try testing.expectEqual(Leader.dot, stops[0].leader);
    try testing.expectEqual(TabAlign.center, stops[1].alignment);
    try testing.expectEqual(TabAlign.decimal, stops[2].alignment);
}
