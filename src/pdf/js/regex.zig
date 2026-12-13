//! Regular expressions of the JavaScript interpreter, as ECMAScript 5.1
//! specifies them with the web-compatibility syntax of Annex B, and the
//! flags of later editions (y sticky, s dotAll, u unicode: code points,
//! \u{...}, simple case folding and the strict syntax): a backtracking
//! machine over UTF-16 code units. Quantifiers count with
//! registers (no unrolling), clear the captures inside them on every
//! iteration and stop an iteration that matches empty, exactly as the
//! specification's RepeatMatcher does. Lookaheads are atomic. The
//! matcher charges the step budget as it goes and keeps its backtrack
//! stack in the run's memory, so a hostile pattern stops like a hostile
//! loop.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sandbox = @import("../sandbox.zig");
const ustr = @import("str.zig");
const unicode = @import("unicode.zig");

/// Longest pattern compiled.
pub const max_pattern = 1 << 15;
const max_depth = 256;
const inf = std.math.maxInt(u32);

pub const Flags = struct {
    global: bool = false,
    ignore_case: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    sticky: bool = false,
    unicode: bool = false,
};

const Op = enum(u8) {
    char,
    char_i,
    any,
    any_all,
    class,
    nclass,
    class_i,
    nclass_i,
    split,
    jmp,
    save,
    bol,
    eol,
    word,
    nword,
    backref,
    backref_i,
    rep_enter,
    rep_loop,
    rep_loop_lazy,
    rep_body,
    rep_end,
    look,
    nlook,
    look_end,
    match,
};

const Inst = struct {
    op: Op,
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,
    d: u32 = 0,
};

pub const Regex = struct {
    prog: []const Inst,
    classes: []const []const [2]u21,
    /// Capture groups, group 0 (the whole match) included.
    ngroups: u32,
    nregs: u32,
    flags: Flags,
};

pub fn parseFlags(flags: []const u8) ?Flags {
    var f: Flags = .{};
    for (flags) |c| {
        const slot: *bool = switch (c) {
            'g' => &f.global,
            'i' => &f.ignore_case,
            'm' => &f.multiline,
            's' => &f.dot_all,
            'y' => &f.sticky,
            'u' => &f.unicode,
            else => return null,
        };
        if (slot.*) return null;
        slot.* = true;
    }
    return f;
}

// Canonicalize (ES5 15.10.2.8, non-unicode)

pub fn canonicalize(u: u16) u16 {
    if (u < 0x80) return if (u >= 'a' and u <= 'z') u - 32 else u;
    if (u >= 0xD800 and u < 0xE000) return u;
    var buf: [3]u21 = undefined;
    if (ustr.mapCase(u, true, &buf) != 1) return u;
    const cu = buf[0];
    if (cu > 0xFFFF or cu < 0x80) return u;
    return @intCast(cu);
}

/// The units whose canonical value is `c` other than `c` itself.
fn inverse(c: u16) []const [2]u16 {
    const t = &unicode.canon_inverse;
    var lo: usize = 0;
    var hi: usize = t.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (t[mid][0] < c) lo = mid + 1 else hi = mid;
    }
    var end = lo;
    while (end < t.len and t[end][0] == c) end += 1;
    return t[lo..end];
}

fn inRanges(ranges: []const [2]u21, u: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (u < ranges[mid][0]) {
            hi = mid;
        } else if (u > ranges[mid][1]) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

/// Whether some member of the class canonicalizes as `u` does.
fn inRangesI(ranges: []const [2]u21, u: u21) bool {
    if (u > 0xFFFF) return inRanges(ranges, u);
    const c = canonicalize(@intCast(u));
    if (canonicalize(c) == c and inRanges(ranges, c)) return true;
    for (inverse(c)) |p| if (inRanges(ranges, p[1])) return true;
    return false;
}

/// The same with simple case folding (the u flag).
fn inRangesFold(ranges: []const [2]u21, u: u21) bool {
    const f = ustr.simpleFold(u);
    if (inRanges(ranges, f)) return true;
    for (ustr.foldInverse(f)) |p| if (inRanges(ranges, p[1])) return true;
    return false;
}

/// Canonicalize: simple case folding with the u flag, else ES5's.
fn canon(unicode_: bool, u: u21) u21 {
    if (unicode_) return ustr.simpleFold(u);
    return if (u > 0xFFFF) u else canonicalize(@intCast(u));
}

fn isWord(u: u21) bool {
    return (u >= 'a' and u <= 'z') or (u >= 'A' and u <= 'Z') or (u >= '0' and u <= '9') or u == '_';
}

/// With the i and u flags, the characters that fold to word characters
/// are word characters too (U+017F, U+212A).
fn isWordFold(u: u21) bool {
    return isWord(u) or u == 0x17F or u == 0x212A;
}

fn isLineTerm(u: u21) bool {
    return u == '\n' or u == '\r' or u == 0x2028 or u == 0x2029;
}

// Parsing

const Node = union(enum) {
    empty,
    char: u21,
    any,
    class: struct { ranges: []const [2]u21, negate: bool },
    seq: []const *Node,
    alt: []const *Node,
    group: struct { index: ?u32, body: *Node },
    bol,
    eol,
    word: bool,
    backref: u32,
    look: struct { neg: bool, body: *Node },
    repeat: struct { body: *Node, min: u32, max: u32, greedy: bool, cap_lo: u32, cap_hi: u32 },
};

const ParseError = error{ BadPattern, OutOfMemory };

const Parser = struct {
    a: Allocator,
    src: []const u16,
    /// The u flag: code points and the strict syntax.
    unicode: bool = false,
    ignore_case: bool = false,
    i: usize = 0,
    groups: u32 = 1,
    total_groups: u32,
    depth: usize = 0,
    msg: []const u8 = "",

    fn fail(p: *Parser, msg: []const u8) ParseError {
        p.msg = msg;
        return error.BadPattern;
    }

    fn peek(p: *const Parser) ?u16 {
        return if (p.i < p.src.len) p.src[p.i] else null;
    }

    fn at(p: *const Parser, k: usize) ?u16 {
        return if (p.i + k < p.src.len) p.src[p.i + k] else null;
    }

    fn node(p: *Parser, n: Node) ParseError!*Node {
        const x = try p.a.create(Node);
        x.* = n;
        return x;
    }

    fn disjunction(p: *Parser) ParseError!*Node {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > max_depth) return p.fail("the pattern nests too deeply");
        var alts: std.ArrayList(*Node) = .empty;
        try alts.append(p.a, try p.alternative());
        while (p.peek() == '|') {
            p.i += 1;
            try alts.append(p.a, try p.alternative());
        }
        if (alts.items.len == 1) return alts.items[0];
        return p.node(.{ .alt = alts.items });
    }

    fn alternative(p: *Parser) ParseError!*Node {
        var terms: std.ArrayList(*Node) = .empty;
        while (p.peek()) |c| {
            if (c == '|' or c == ')') break;
            try terms.append(p.a, try p.term());
        }
        if (terms.items.len == 0) return p.node(.empty);
        if (terms.items.len == 1) return terms.items[0];
        return p.node(.{ .seq = terms.items });
    }

    fn term(p: *Parser) ParseError!*Node {
        const c = p.peek().?;
        const cap_lo = p.groups;
        var atom: *Node = undefined;
        var quantifiable = true;
        switch (c) {
            '^' => {
                p.i += 1;
                return p.node(.bol);
            },
            '$' => {
                p.i += 1;
                return p.node(.eol);
            },
            '\\' => {
                if (p.at(1) == 'b' or p.at(1) == 'B') {
                    p.i += 2;
                    return p.node(.{ .word = p.src[p.i - 1] == 'B' });
                }
                p.i += 1;
                atom = try p.atomEscape();
            },
            '(' => {
                p.i += 1;
                if (p.peek() == '?') {
                    const k = p.at(1) orelse return p.fail("invalid group");
                    p.i += 2;
                    switch (k) {
                        ':' => {
                            const body = try p.disjunction();
                            if (p.peek() != ')') return p.fail("missing )");
                            p.i += 1;
                            atom = try p.node(.{ .group = .{ .index = null, .body = body } });
                        },
                        '=', '!' => {
                            const body = try p.disjunction();
                            if (p.peek() != ')') return p.fail("missing )");
                            p.i += 1;
                            // Annex B: a lookahead may be quantified (not
                            // with the u flag).
                            atom = try p.node(.{ .look = .{ .neg = k == '!', .body = body } });
                            quantifiable = !p.unicode;
                        },
                        else => return p.fail("invalid group"),
                    }
                } else {
                    const index = p.groups;
                    p.groups += 1;
                    const body = try p.disjunction();
                    if (p.peek() != ')') return p.fail("missing )");
                    p.i += 1;
                    atom = try p.node(.{ .group = .{ .index = index, .body = body } });
                }
            },
            '.' => {
                p.i += 1;
                atom = try p.node(.any);
            },
            '[' => {
                p.i += 1;
                atom = try p.class();
            },
            '*', '+', '?' => return p.fail("nothing to repeat"),
            '{' => {
                if (p.bracedQuantifier() != null) return p.fail("nothing to repeat");
                if (p.unicode) return p.fail("lone quantifier bracket");
                p.i += 1;
                atom = try p.node(.{ .char = '{' });
            },
            '}', ']' => {
                if (p.unicode) return p.fail(if (c == ']') "lone ]" else "lone quantifier bracket");
                p.i += 1;
                atom = try p.node(.{ .char = c });
            },
            else => atom = try p.node(.{ .char = p.patternChar() }),
        }
        if (!quantifiable) {
            const q = p.peek() orelse return atom;
            if (q == '*' or q == '+' or q == '?' or (q == '{' and p.bracedQuantifier() != null))
                return p.fail("a lookahead cannot be repeated");
            return atom;
        }
        // Quantifier
        var min: u32 = 0;
        var max: u32 = inf;
        switch (p.peek() orelse return atom) {
            '*' => p.i += 1,
            '+' => {
                p.i += 1;
                min = 1;
            },
            '?' => {
                p.i += 1;
                max = 1;
            },
            '{' => {
                const q = p.bracedQuantifier() orelse return atom;
                p.i = q.end;
                min = q.min;
                max = q.max;
                if (min > max) return p.fail("numbers out of order in a quantifier");
            },
            else => return atom,
        }
        var greedy = true;
        if (p.peek() == '?') {
            p.i += 1;
            greedy = false;
        }
        return p.node(.{ .repeat = .{ .body = atom, .min = min, .max = max, .greedy = greedy, .cap_lo = cap_lo, .cap_hi = p.groups } });
    }

    const Braced = struct { min: u32, max: u32, end: usize };

    /// `{n}`, `{n,}` or `{n,m}` at the current position.
    fn bracedQuantifier(p: *const Parser) ?Braced {
        var j = p.i + 1;
        const min, j = digits(p.src, j) orelse return null;
        var max = min;
        if (j < p.src.len and p.src[j] == ',') {
            j += 1;
            if (digits(p.src, j)) |m| {
                max, j = m;
            } else max = inf;
        }
        if (j >= p.src.len or p.src[j] != '}') return null;
        return .{ .min = min, .max = max, .end = j + 1 };
    }

    fn digits(s: []const u16, start: usize) ?struct { u32, usize } {
        var j = start;
        var v: u64 = 0;
        while (j < s.len and s[j] >= '0' and s[j] <= '9') : (j += 1) {
            v = @min(v * 10 + (s[j] - '0'), inf);
        }
        if (j == start) return null;
        return .{ @intCast(v), j };
    }

    /// A pattern character: a code point with the u flag (a surrogate
    /// pair is one), else a code unit.
    fn patternChar(p: *Parser) u21 {
        const c = p.src[p.i];
        p.i += 1;
        if (p.unicode and c >= 0xD800 and c < 0xDC00 and p.i < p.src.len and p.src[p.i] >= 0xDC00 and p.src[p.i] < 0xE000) {
            const t = p.src[p.i];
            p.i += 1;
            return 0x10000 + ((@as(u21, c) - 0xD800) << 10) + (t - 0xDC00);
        }
        return c;
    }

    fn hex(p: *Parser, n: usize) ?u16 {
        if (p.i + n > p.src.len) return null;
        var v: u16 = 0;
        for (p.src[p.i .. p.i + n]) |c| {
            if (c > 0x7F) return null;
            const d = std.fmt.charToDigit(@intCast(c), 16) catch return null;
            v = v * 16 + d;
        }
        p.i += n;
        return v;
    }

    /// After `\` outside a class.
    fn atomEscape(p: *Parser) ParseError!*Node {
        const c = p.peek() orelse return p.fail("\\ at end of pattern");
        switch (c) {
            '1'...'9' => {
                // A back reference when there are that many groups, else
                // a legacy octal escape or the digit itself (Annex B).
                const start = p.i;
                var n: u32 = 0;
                while (p.peek()) |d| {
                    if (d < '0' or d > '9') break;
                    n = @min(n *| 10 + (d - '0'), inf);
                    p.i += 1;
                }
                if (n < p.total_groups) return p.node(.{ .backref = n });
                if (p.unicode) return p.fail("reference to a group that does not exist");
                p.i = start;
                if (c >= '8') {
                    p.i += 1;
                    return p.node(.{ .char = c });
                }
                return p.node(.{ .char = p.legacyOctal() });
            },
            'd', 'D', 's', 'S', 'w', 'W' => {
                p.i += 1;
                var ranges: std.ArrayList([2]u21) = .empty;
                try addClassEscape(p.a, &ranges, c, p.unicode, p.ignore_case);
                return p.node(.{ .class = .{ .ranges = ranges.items, .negate = false } });
            },
            else => return p.node(.{ .char = try p.characterEscape(false) }),
        }
    }

    /// `\0`, `\1`... legacy octal: up to three digits, value below 256.
    fn legacyOctal(p: *Parser) u16 {
        var v: u16 = p.src[p.i] - '0';
        p.i += 1;
        if (p.peek()) |d| if (d >= '0' and d <= '7') {
            v = v * 8 + (d - '0');
            p.i += 1;
            if (v < 32) if (p.peek()) |e| if (e >= '0' and e <= '7') {
                v = v * 8 + (e - '0');
                p.i += 1;
            };
        };
        return v;
    }

    /// A CharacterEscape (after `\`, not a class escape or back
    /// reference); `in_class` for the rules inside brackets.
    fn characterEscape(p: *Parser, in_class: bool) ParseError!u21 {
        if (p.unicode) return p.unicodeEscape(in_class);
        const c = p.src[p.i];
        p.i += 1;
        switch (c) {
            'f' => return 0x0C,
            'n' => return '\n',
            'r' => return '\r',
            't' => return '\t',
            'v' => return 0x0B,
            'c' => {
                if (p.peek()) |l| {
                    if ((l >= 'a' and l <= 'z') or (l >= 'A' and l <= 'Z')) {
                        p.i += 1;
                        return l % 32;
                    }
                    if (in_class and ((l >= '0' and l <= '9') or l == '_')) {
                        p.i += 1;
                        return l % 32;
                    }
                }
                // Annex B: `\c` stands for a backslash; the `c` follows.
                p.i -= 1;
                return '\\';
            },
            'x' => return p.hex(2) orelse 'x',
            'u' => return p.hex(4) orelse 'u',
            '0' => {
                if (p.peek()) |d| if (d >= '0' and d <= '9') {
                    p.i -= 1;
                    return p.legacyOctal();
                };
                return 0;
            },
            '1'...'7' => {
                p.i -= 1;
                return p.legacyOctal();
            },
            else => return c,
        }
    }

    /// A CharacterEscape with the u flag: no Annex B forms; `\u{...}`
    /// and escaped surrogate pairs give code points.
    fn unicodeEscape(p: *Parser, in_class: bool) ParseError!u21 {
        const c = p.src[p.i];
        p.i += 1;
        switch (c) {
            'f' => return 0x0C,
            'n' => return '\n',
            'r' => return '\r',
            't' => return '\t',
            'v' => return 0x0B,
            'c' => {
                const l = p.peek() orelse return p.fail("invalid escape");
                if (!((l >= 'a' and l <= 'z') or (l >= 'A' and l <= 'Z'))) return p.fail("invalid escape");
                p.i += 1;
                return l % 32;
            },
            'x' => return p.hex(2) orelse p.fail("invalid escape"),
            'u' => {
                if (p.peek() == '{') {
                    p.i += 1;
                    var v: u32 = 0;
                    const start = p.i;
                    while (p.peek()) |d| {
                        if (d == '}') break;
                        if (d > 0x7F) return p.fail("invalid escape");
                        const x = std.fmt.charToDigit(@intCast(d), 16) catch return p.fail("invalid escape");
                        v = v * 16 + x;
                        if (v > 0x10FFFF) return p.fail("invalid escape");
                        p.i += 1;
                    }
                    if (p.i == start or p.peek() != '}') return p.fail("invalid escape");
                    p.i += 1;
                    return @intCast(v);
                }
                const u = p.hex(4) orelse return p.fail("invalid escape");
                // A lead surrogate escape and a trail one: one code point.
                if (u >= 0xD800 and u < 0xDC00 and p.at(0) == '\\' and p.at(1) == 'u') {
                    const save = p.i;
                    p.i += 2;
                    if (p.hex(4)) |t| if (t >= 0xDC00 and t < 0xE000)
                        return 0x10000 + ((@as(u21, u) - 0xD800) << 10) + (t - 0xDC00);
                    p.i = save;
                }
                return u;
            },
            '0' => {
                if (p.peek()) |d| if (d >= '0' and d <= '9') return p.fail("invalid escape");
                return 0;
            },
            '^', '$', '\\', '.', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '/' => return c,
            '-' => if (in_class) return c else return p.fail("invalid escape"),
            else => return p.fail("invalid escape"),
        }
    }

    fn class(p: *Parser) ParseError!*Node {
        var negate = false;
        if (p.peek() == '^') {
            p.i += 1;
            negate = true;
        }
        var ranges: std.ArrayList([2]u21) = .empty;
        while (true) {
            const c = p.peek() orelse return p.fail("missing ]");
            if (c == ']') {
                p.i += 1;
                break;
            }
            const lo = try p.classAtom(&ranges);
            if (p.peek() == '-' and p.at(1) != null and p.at(1) != ']') {
                p.i += 1;
                const hi = try p.classAtom(&ranges);
                if (lo == null or hi == null) {
                    if (p.unicode) return p.fail("a class escape in a range");
                    // Annex B: a class escape at either end: the atoms and
                    // a dash.
                    if (lo) |x| try ranges.append(p.a, .{ x, x });
                    if (hi) |x| try ranges.append(p.a, .{ x, x });
                    try ranges.append(p.a, .{ '-', '-' });
                    continue;
                }
                if (lo.? > hi.?) return p.fail("range out of order in character class");
                try ranges.append(p.a, .{ lo.?, hi.? });
            } else if (lo) |x| try ranges.append(p.a, .{ x, x });
        }
        return p.node(.{ .class = .{ .ranges = try normalize(p.a, ranges.items), .negate = negate } });
    }

    /// One class atom: its character, or null for a class escape (added
    /// to `ranges` directly).
    fn classAtom(p: *Parser, ranges: *std.ArrayList([2]u21)) ParseError!?u21 {
        const c = p.src[p.i];
        if (c != '\\') return p.patternChar();
        p.i += 1;
        const e = p.peek() orelse return p.fail("\\ at end of pattern");
        switch (e) {
            'd', 'D', 's', 'S', 'w', 'W' => {
                p.i += 1;
                try addClassEscape(p.a, ranges, e, p.unicode, p.ignore_case);
                return null;
            },
            'b' => {
                p.i += 1;
                return 8;
            },
            '-' => {
                p.i += 1;
                return '-';
            },
            '8', '9' => {
                if (p.unicode) return p.fail("invalid escape");
                p.i += 1;
                return e;
            },
            else => return try p.characterEscape(true),
        }
    }
};

const digit_ranges = [_][2]u21{.{ '0', '9' }};
const word_ranges = [_][2]u21{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } };
const word_fold_ranges = [_][2]u21{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' }, .{ 0x17F, 0x17F }, .{ 0x212A, 0x212A } };
const space_ranges = [_][2]u21{
    .{ 9, 13 },          .{ 32, 32 },         .{ 0xA0, 0xA0 },     .{ 0x1680, 0x1680 },
    .{ 0x2000, 0x200A }, .{ 0x2028, 0x2029 }, .{ 0x202F, 0x202F }, .{ 0x205F, 0x205F },
    .{ 0x3000, 0x3000 }, .{ 0xFEFF, 0xFEFF },
};

fn addClassEscape(a: Allocator, out: *std.ArrayList([2]u21), c: u16, unicode_: bool, ignore_case: bool) !void {
    const set: []const [2]u21 = switch (c | 0x20) {
        'd' => &digit_ranges,
        's' => &space_ranges,
        else => if (unicode_ and ignore_case) &word_fold_ranges else &word_ranges,
    };
    if (c >= 'a') {
        try out.appendSlice(a, set);
        return;
    }
    // The complement, of the code points with the u flag.
    const top: u32 = if (unicode_) 0x10FFFF else 0xFFFF;
    var next: u32 = 0;
    for (set) |r| {
        if (r[0] > next) try out.append(a, .{ @intCast(next), r[0] - 1 });
        next = @as(u32, r[1]) + 1;
    }
    if (next <= top) try out.append(a, .{ @intCast(next), @intCast(top) });
}

/// Sort and merge ranges.
fn normalize(a: Allocator, ranges: [][2]u21) ![]const [2]u21 {
    std.mem.sort([2]u21, ranges, {}, struct {
        fn lt(_: void, x: [2]u21, y: [2]u21) bool {
            return x[0] < y[0];
        }
    }.lt);
    var out: std.ArrayList([2]u21) = .empty;
    for (ranges) |r| {
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (@as(u32, r[0]) <= @as(u32, last[1]) + 1) {
                last[1] = @max(last[1], r[1]);
                continue;
            }
        }
        try out.append(a, r);
    }
    return out.toOwnedSlice(a);
}

/// Count capturing groups (for telling back references from octal
/// escapes).
fn countGroups(src: []const u16) u32 {
    var n: u32 = 1;
    var i: usize = 0;
    var in_class = false;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            '\\' => i += 1,
            '[' => in_class = true,
            ']' => in_class = false,
            '(' => if (!in_class and !(i + 1 < src.len and src[i + 1] == '?')) {
                n += 1;
            },
            else => {},
        }
    }
    return n;
}

// Compiling

const Compiler = struct {
    a: Allocator,
    prog: std.ArrayList(Inst) = .empty,
    classes: std.ArrayList([]const [2]u21) = .empty,
    flags: Flags,
    nregs: u32,
    ngroups: u32,

    fn emit(c: *Compiler, i: Inst) !u32 {
        const at: u32 = @intCast(c.prog.items.len);
        try c.prog.append(c.a, i);
        return at;
    }

    fn here(c: *const Compiler) u32 {
        return @intCast(c.prog.items.len);
    }

    fn gen(c: *Compiler, n: *const Node) error{OutOfMemory}!void {
        switch (n.*) {
            .empty => {},
            .char => |u| {
                if (c.flags.ignore_case) {
                    _ = try c.emit(.{ .op = .char_i, .a = canon(c.flags.unicode, u) });
                } else _ = try c.emit(.{ .op = .char, .a = u });
            },
            .any => _ = try c.emit(.{ .op = if (c.flags.dot_all) .any_all else .any }),
            .class => |cl| {
                const idx: u32 = @intCast(c.classes.items.len);
                try c.classes.append(c.a, cl.ranges);
                const op: Op = if (c.flags.ignore_case)
                    (if (cl.negate) .nclass_i else .class_i)
                else if (cl.negate) .nclass else .class;
                _ = try c.emit(.{ .op = op, .a = idx });
            },
            .seq => |items| for (items) |x| try c.gen(x),
            .alt => |alts| {
                var jumps: std.ArrayList(u32) = .empty;
                for (alts, 0..) |x, i| {
                    if (i + 1 < alts.len) {
                        const split = try c.emit(.{ .op = .split });
                        c.prog.items[split].a = c.here();
                        try c.gen(x);
                        try jumps.append(c.a, try c.emit(.{ .op = .jmp }));
                        c.prog.items[split].b = c.here();
                    } else try c.gen(x);
                }
                for (jumps.items) |j| c.prog.items[j].a = c.here();
            },
            .group => |g| {
                if (g.index) |i| {
                    _ = try c.emit(.{ .op = .save, .a = 2 * i });
                    try c.gen(g.body);
                    _ = try c.emit(.{ .op = .save, .a = 2 * i + 1 });
                } else try c.gen(g.body);
            },
            .bol => _ = try c.emit(.{ .op = .bol }),
            .eol => _ = try c.emit(.{ .op = .eol }),
            .word => |neg| _ = try c.emit(.{ .op = if (neg) .nword else .word }),
            .backref => |i| _ = try c.emit(.{ .op = if (c.flags.ignore_case) .backref_i else .backref, .a = i }),
            .look => |l| {
                const at = try c.emit(.{ .op = if (l.neg) .nlook else .look });
                try c.gen(l.body);
                _ = try c.emit(.{ .op = .look_end });
                c.prog.items[at].b = c.here();
            },
            .repeat => |r| try c.genRepeat(r.body, r.min, r.max, r.greedy, r.cap_lo, r.cap_hi),
        }
    }

    fn genRepeat(c: *Compiler, body: *const Node, min: u32, max: u32, greedy: bool, cap_lo: u32, cap_hi: u32) !void {
        if (max == 0) return;
        if (min == 1 and max == 1) return c.gen(body);
        // Simple loops: no captures inside, never empty, unbounded.
        if (cap_lo == cap_hi and minLen(body) > 0 and max == inf and min <= 1) {
            if (min == 1) try c.gen(body);
            const loop = c.here();
            const split = try c.emit(.{ .op = .split });
            const body_pc = c.here();
            try c.gen(body);
            _ = try c.emit(.{ .op = .jmp, .a = loop });
            const exit = c.here();
            c.prog.items[split].a = if (greedy) body_pc else exit;
            c.prog.items[split].b = if (greedy) exit else body_pc;
            return;
        }
        if (max == 1 and cap_lo == cap_hi and min == 0) {
            // x? with no captures: a plain choice; the empty check only
            // matters for an iteration beyond min that matches empty,
            // which matches what skipping it would.
            const split = try c.emit(.{ .op = .split });
            const body_pc = c.here();
            try c.gen(body);
            const exit = c.here();
            c.prog.items[split].a = if (greedy) body_pc else exit;
            c.prog.items[split].b = if (greedy) exit else body_pc;
            return;
        }
        const reg = c.nregs;
        c.nregs += 2;
        _ = try c.emit(.{ .op = .rep_enter, .a = reg });
        const loop = try c.emit(.{ .op = if (greedy) .rep_loop else .rep_loop_lazy, .a = reg, .b = min, .c = max });
        const body_pc = try c.emit(.{ .op = .rep_body, .a = reg, .b = cap_lo, .c = cap_hi });
        try c.gen(body);
        _ = try c.emit(.{ .op = .rep_end, .a = reg, .b = min, .c = loop });
        c.prog.items[loop].d = c.here();
        _ = body_pc;
    }
};

/// The shortest match of a node.
fn minLen(n: *const Node) usize {
    return switch (n.*) {
        .empty, .bol, .eol, .word, .backref, .look => 0,
        .char, .any, .class => 1,
        .seq => |items| blk: {
            var t: usize = 0;
            for (items) |x| t += minLen(x);
            break :blk t;
        },
        .alt => |alts| blk: {
            var m: usize = std.math.maxInt(usize);
            for (alts) |x| m = @min(m, minLen(x));
            break :blk m;
        },
        .group => |g| minLen(g.body),
        .repeat => |r| if (r.min == 0) 0 else minLen(r.body) * @min(r.min, 2),
    };
}

/// Compile `pattern` (CESU-8) with `flags`; null (with `msg`) when it is
/// not valid.
pub fn compile(a: Allocator, pattern: []const u8, flags: []const u8, msg: *[]const u8) error{OutOfMemory}!?*const Regex {
    const f = parseFlags(flags) orelse {
        msg.* = "invalid flags";
        return null;
    };
    if (pattern.len > max_pattern) {
        msg.* = "the pattern is too long";
        return null;
    }
    const units = try ustr.toUnits(a, pattern);
    var p: Parser = .{ .a = a, .src = units, .total_groups = countGroups(units), .unicode = f.unicode, .ignore_case = f.ignore_case };
    const root = p.disjunction() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadPattern => {
            msg.* = p.msg;
            return null;
        },
    };
    if (p.i < units.len) {
        msg.* = "unmatched )";
        return null;
    }
    var c: Compiler = .{ .a = a, .flags = f, .nregs = 2 * p.groups, .ngroups = p.groups };
    _ = try c.emit(.{ .op = .save, .a = 0 });
    try c.gen(root);
    _ = try c.emit(.{ .op = .save, .a = 1 });
    _ = try c.emit(.{ .op = .match });
    const re = try a.create(Regex);
    re.* = .{
        .prog = try c.prog.toOwnedSlice(a),
        .classes = try c.classes.toOwnedSlice(a),
        .ngroups = p.groups,
        .nregs = c.nregs,
        .flags = f,
    };
    return re;
}

// Matching

pub const Error = sandbox.Stop;

const Entry = struct {
    /// A choice point (reg == none) or an undo record.
    reg: u32,
    /// The pc of a choice point, or the old register value.
    val: isize,
    pos: usize = 0,
};

const none = std.math.maxInt(u32);

const Matcher = struct {
    re: *const Regex,
    a: Allocator,
    input: []const u16,
    regs: []isize,
    stack: std.ArrayList(Entry) = .empty,
    budget: ?*sandbox.Budget,
    ticks: u32 = 0,
    depth: usize = 0,

    fn set(m: *Matcher, reg: u32, v: isize) !void {
        try m.stack.append(m.a, .{ .reg = reg, .val = m.regs[reg] });
        m.regs[reg] = v;
    }

    /// The character at `pos` and its length in units: with the u flag
    /// a surrogate pair is one character.
    inline fn charAt(m: *const Matcher, pos: usize) struct { u21, usize } {
        const u = m.input[pos];
        if (m.re.flags.unicode and u >= 0xD800 and u < 0xDC00 and pos + 1 < m.input.len) {
            const t = m.input[pos + 1];
            if (t >= 0xDC00 and t < 0xE000) return .{ 0x10000 + ((@as(u21, u) - 0xD800) << 10) + (t - 0xDC00), 2 };
        }
        return .{ u, 1 };
    }

    fn isWordAt(m: *const Matcher, pos: usize) bool {
        const u = m.input[pos];
        return if (m.re.flags.unicode and m.re.flags.ignore_case) isWordFold(u) else isWord(u);
    }

    /// Whether the back reference `sub` matches at `pos`; its length.
    fn backref(m: *const Matcher, sub: []const u16, pos: usize, icase: bool) ?usize {
        const in = m.input;
        const n = sub.len;
        if (pos + n > in.len) return null;
        if (!icase) {
            if (!std.mem.eql(u16, sub, in[pos .. pos + n])) return null;
        } else if (m.re.flags.unicode) {
            // By code point, folded.
            var i: usize = 0;
            while (i < n) {
                const x, const k = ustr.cpAt16(sub, i);
                const y, const l = m.charAt(pos + i);
                if (k != l or ustr.simpleFold(x) != ustr.simpleFold(y)) return null;
                i += k;
            }
        } else for (sub, in[pos .. pos + n]) |x, y| {
            if (canonicalize(x) != canonicalize(y)) return null;
        }
        // With the u flag a match may not end inside a surrogate pair.
        if (m.re.flags.unicode and n > 0 and pos + n < in.len) {
            const last = in[pos + n - 1];
            const next = in[pos + n];
            if (last >= 0xD800 and last < 0xDC00 and next >= 0xDC00 and next < 0xE000) return null;
        }
        return n;
    }

    fn tick(m: *Matcher) Error!void {
        m.ticks += 1;
        if (m.ticks == 256) {
            m.ticks = 0;
            if (m.budget) |b| try b.step(64);
        }
    }

    /// Run from `pc0` at `pos0` until `match` or `look_end`: true then
    /// (the stack above the entry level holds the path), false when every
    /// path failed (the stack and registers are back as they were).
    fn run(m: *Matcher, pc0: u32, pos0: usize) Error!bool {
        const base = m.stack.items.len;
        var pc = pc0;
        var pos = pos0;
        const prog = m.re.prog;
        const in = m.input;
        const uni = m.re.flags.unicode;
        while (true) {
            try m.tick();
            const inst = prog[pc];
            // The character at pos (for the ops that take one).
            var ch: u21 = 0;
            var w: usize = 1;
            if (pos < in.len) ch, w = m.charAt(pos);
            const ok: bool = switch (inst.op) {
                .char => pos < in.len and ch == inst.a,
                .char_i => pos < in.len and canon(uni, ch) == inst.a,
                .any => pos < in.len and !isLineTerm(ch),
                .any_all => pos < in.len,
                .class => pos < in.len and inRanges(m.re.classes[inst.a], ch),
                .nclass => pos < in.len and !inRanges(m.re.classes[inst.a], ch),
                .class_i => pos < in.len and (if (uni) inRangesFold(m.re.classes[inst.a], ch) else inRangesI(m.re.classes[inst.a], ch)),
                .nclass_i => pos < in.len and !(if (uni) inRangesFold(m.re.classes[inst.a], ch) else inRangesI(m.re.classes[inst.a], ch)),
                .split => {
                    try m.stack.append(m.a, .{ .reg = none, .val = inst.b, .pos = pos });
                    pc = inst.a;
                    continue;
                },
                .jmp => {
                    pc = inst.a;
                    continue;
                },
                .save => {
                    try m.set(inst.a, @intCast(pos));
                    pc += 1;
                    continue;
                },
                .bol, .eol, .word, .nword => blk: {
                    const holds = switch (inst.op) {
                        .bol => pos == 0 or (m.re.flags.multiline and isLineTerm(in[pos - 1])),
                        .eol => pos == in.len or (m.re.flags.multiline and isLineTerm(in[pos])),
                        else => ((pos > 0 and m.isWordAt(pos - 1)) != (pos < in.len and m.isWordAt(pos))) == (inst.op == .word),
                    };
                    if (!holds) break :blk false;
                    pc += 1;
                    continue;
                },
                .backref, .backref_i => blk: {
                    const s = m.regs[2 * inst.a];
                    const e = m.regs[2 * inst.a + 1];
                    if (s < 0 or e < 0) {
                        pc += 1;
                        continue;
                    }
                    const sub = in[@intCast(s)..@intCast(e)];
                    if (m.backref(sub, pos, inst.op == .backref_i)) |n| {
                        pos += n;
                        pc += 1;
                        continue;
                    }
                    break :blk false;
                },
                .rep_enter => {
                    try m.set(inst.a, 0);
                    pc += 1;
                    continue;
                },
                .rep_loop, .rep_loop_lazy => {
                    const count: u32 = @intCast(m.regs[inst.a]);
                    const body = pc + 1;
                    const exit = inst.d;
                    if (count < inst.b) {
                        pc = body;
                    } else if (count == inst.c) {
                        pc = exit;
                    } else if (inst.op == .rep_loop) {
                        try m.stack.append(m.a, .{ .reg = none, .val = exit, .pos = pos });
                        pc = body;
                    } else {
                        try m.stack.append(m.a, .{ .reg = none, .val = body, .pos = pos });
                        pc = exit;
                    }
                    continue;
                },
                .rep_body => {
                    try m.set(inst.a + 1, @intCast(pos));
                    var k = inst.b;
                    while (k < inst.c) : (k += 1) {
                        if (m.regs[2 * k] != -1) try m.set(2 * k, -1);
                        if (m.regs[2 * k + 1] != -1) try m.set(2 * k + 1, -1);
                    }
                    pc += 1;
                    continue;
                },
                .rep_end => blk: {
                    const count: u32 = @intCast(m.regs[inst.a]);
                    if (count >= inst.b and m.regs[inst.a + 1] == @as(isize, @intCast(pos))) break :blk false;
                    try m.set(inst.a, count + 1);
                    pc = inst.c;
                    continue;
                },
                .look, .nlook => blk: {
                    m.depth += 1;
                    defer m.depth -= 1;
                    if (m.depth > max_depth) return error.TooDeep;
                    if (m.budget) |b| try b.checkStack();
                    const sub_base = m.stack.items.len;
                    const found = try m.run(pc + 1, pos);
                    if (inst.op == .look) {
                        if (!found) break :blk false;
                        // Atomic: drop the choice points, keep the undo
                        // records.
                        var keep = sub_base;
                        for (m.stack.items[sub_base..]) |e| if (e.reg != none) {
                            m.stack.items[keep] = e;
                            keep += 1;
                        };
                        m.stack.items.len = keep;
                        pc = inst.b;
                        continue;
                    }
                    if (found) {
                        m.unwind(sub_base);
                        break :blk false;
                    }
                    pc = inst.b;
                    continue;
                },
                .look_end, .match => return true,
            };
            if (ok) {
                pos += w;
                pc += 1;
                continue;
            }
            // Backtrack.
            while (true) {
                if (m.stack.items.len == base) return false;
                const e = m.stack.pop().?;
                if (e.reg == none) {
                    pc = @intCast(e.val);
                    pos = e.pos;
                    break;
                }
                m.regs[e.reg] = e.val;
            }
        }
    }

    fn unwind(m: *Matcher, to: usize) void {
        while (m.stack.items.len > to) {
            const e = m.stack.pop().?;
            if (e.reg != none) m.regs[e.reg] = e.val;
        }
    }
};

/// Match at `start` (only there: the caller walks the positions as
/// RegExp.prototype.exec does). On a match `caps` (2 * ngroups) holds the
/// capture positions, -1 for undefined.
pub fn matchAt(re: *const Regex, a: Allocator, budget: ?*sandbox.Budget, input: []const u16, start: usize, caps: []isize) Error!bool {
    const regs = try a.alloc(isize, re.nregs);
    defer a.free(regs);
    @memset(regs, -1);
    var m: Matcher = .{ .re = re, .a = a, .input = input, .regs = regs, .budget = budget };
    defer m.stack.deinit(a);
    if (!try m.run(0, start)) return false;
    @memcpy(caps[0 .. 2 * re.ngroups], regs[0 .. 2 * re.ngroups]);
    return true;
}

/// The first match at or after `start` (only at `start` when sticky).
/// With the u flag the positions tried are those of code points, from
/// the one `start` is in; a match from inside a pair has `start` as its
/// index, as RegExpBuiltinExec has it.
pub fn exec(re: *const Regex, a: Allocator, budget: ?*sandbox.Budget, input: []const u16, start: usize, caps: []isize) Error!bool {
    const regs = try a.alloc(isize, re.nregs);
    defer a.free(regs);
    var m: Matcher = .{ .re = re, .a = a, .input = input, .regs = regs, .budget = budget };
    defer m.stack.deinit(a);
    var i = start;
    const inside = re.flags.unicode and insidePair(input, start);
    if (inside) i -= 1;
    while (i <= input.len) : (i = advance(re, input, i)) {
        @memset(regs, -1);
        m.stack.clearRetainingCapacity();
        if (try m.run(0, i)) {
            @memcpy(caps[0 .. 2 * re.ngroups], regs[0 .. 2 * re.ngroups]);
            if (inside and caps[0] == @as(isize, @intCast(start)) - 1) caps[0] = @intCast(start);
            return true;
        }
        if (re.flags.sticky) break;
        try m.tick();
    }
    return false;
}

fn insidePair(input: []const u16, i: usize) bool {
    return i > 0 and i < input.len and input[i - 1] >= 0xD800 and input[i - 1] < 0xDC00 and input[i] >= 0xDC00 and input[i] < 0xE000;
}

/// AdvanceStringIndex: the next position, past a whole surrogate pair
/// with the u flag.
pub fn advance(re: *const Regex, input: []const u16, i: usize) usize {
    if (re.flags.unicode and i + 1 < input.len and input[i] >= 0xD800 and input[i] < 0xDC00 and input[i + 1] >= 0xDC00 and input[i + 1] < 0xE000) return i + 2;
    return i + 1;
}

fn testMatch(pattern: []const u8, flags: []const u8, input: []const u8) !?[]const isize {
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var msg: []const u8 = "";
    const re = (try compile(arena.allocator(), pattern, flags, &msg)) orelse return error.BadPattern;
    const units = try ustr.toUnits(arena.allocator(), input);
    const caps = try arena.allocator().alloc(isize, 2 * re.ngroups);
    if (!try exec(re, arena.allocator(), null, units, 0, caps)) return null;
    return try a.dupe(isize, caps);
}

test "regex semantics" {
    const a = std.testing.allocator;
    {
        const c = (try testMatch("(z)((a+)?(b+)?(c))*", "", "zaacbbbcac")).?;
        defer a.free(c);
        try std.testing.expectEqualSlices(isize, &.{ 0, 10, 0, 1, 8, 10, 8, 9, -1, -1, 9, 10 }, c);
    }
    {
        const c = (try testMatch("(a*)*", "", "b")).?;
        defer a.free(c);
        try std.testing.expectEqualSlices(isize, &.{ 0, 0, -1, -1 }, c);
    }
    {
        const c = (try testMatch("(a*)b\\1+", "", "baaaac")).?;
        defer a.free(c);
        try std.testing.expectEqualSlices(isize, &.{ 0, 1, 0, 0 }, c);
    }
    {
        const c = (try testMatch("(?=(a+))a*b\\1", "", "baaabac")).?;
        defer a.free(c);
        try std.testing.expectEqualSlices(isize, &.{ 3, 6, 3, 4 }, c);
    }
    {
        const c = (try testMatch("(.*?)a(?!(a+)b\\2c)\\2(.*)", "", "baaabaac")).?;
        defer a.free(c);
        try std.testing.expectEqualSlices(isize, &.{ 0, 8, 0, 2, -1, -1, 3, 8 }, c);
    }
    {
        const c = (try testMatch("a{2,3}", "i", "xAaAa")).?;
        defer a.free(c);
        try std.testing.expectEqualSlices(isize, &.{ 1, 4 }, c);
    }
    try std.testing.expectEqual(@as(?[]const isize, null), try testMatch("^b", "", "ab"));
    try std.testing.expectError(error.BadPattern, testMatch("a**", "", ""));
}
