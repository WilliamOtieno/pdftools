//! Strings of the JavaScript interpreter. JavaScript strings are
//! sequences of UTF-16 code units; the interpreter keeps them as CESU-8:
//! each code unit as its own one to three byte UTF-8 style sequence, so
//! a supplementary character is two three-byte surrogates. Then byte
//! equality is string equality, concatenation is byte concatenation,
//! byte order is code unit order, and ASCII text is itself. Text from and
//! to the host is UTF-8 (WTF-8 for lone surrogates).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The items of `list`, its spare capacity given back when the
/// allocator can (an arena can, for its last allocation).
pub fn fit(comptime T: type, a: Allocator, list: *std.ArrayList(T)) []T {
    const all = list.allocatedSlice();
    if (all.len > list.items.len and a.resize(all, list.items.len)) list.capacity = list.items.len;
    return list.items;
}

/// WhiteSpace of ECMAScript (not line terminators).
pub fn isSpace(cp: u21) bool {
    return switch (cp) {
        9, 11, 12, 32, 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

pub fn isLineTerm(cp: u21) bool {
    return cp == '\n' or cp == '\r' or cp == 0x2028 or cp == 0x2029;
}

/// White space or a line terminator (what trim and ToNumber skip).
pub fn isTrim(cp: u21) bool {
    return isSpace(cp) or isLineTerm(cp);
}

pub fn isAscii(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

/// The length of the sequence starting with `c` (1 for a continuation
/// byte, which canonical strings never start a unit with).
inline fn seqLen(c: u8) usize {
    if (c < 0xC0) return 1;
    if (c < 0xE0) return 2;
    return 3;
}

/// Whether `s` is canonical CESU-8 already: one to three byte sequences,
/// none overlong, surrogates allowed, nothing beyond the BMP.
pub fn isCesu(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            i += 1;
            continue;
        }
        if (c < 0xC2 or c >= 0xF0) return false;
        if (c < 0xE0) {
            if (i + 1 >= s.len or s[i + 1] & 0xC0 != 0x80) return false;
            i += 2;
            continue;
        }
        if (i + 2 >= s.len or s[i + 1] & 0xC0 != 0x80 or s[i + 2] & 0xC0 != 0x80) return false;
        if (c == 0xE0 and s[i + 1] < 0xA0) return false;
        i += 3;
    }
    return true;
}

/// Append the code unit `u` (one sequence).
pub fn appendUnit(a: Allocator, out: *std.ArrayList(u8), u: u16) !void {
    if (u < 0x80) {
        try out.append(a, @intCast(u));
    } else if (u < 0x800) {
        try out.appendSlice(a, &.{ @intCast(0xC0 | (u >> 6)), @intCast(0x80 | (u & 0x3F)) });
    } else {
        try out.appendSlice(a, &.{ @intCast(0xE0 | (u >> 12)), @intCast(0x80 | ((u >> 6) & 0x3F)), @intCast(0x80 | (u & 0x3F)) });
    }
}

/// Append the code point `cp` (as two surrogates beyond the BMP).
pub fn appendCp(a: Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    if (cp >= 0x10000) {
        const v = cp - 0x10000;
        try appendUnit(a, out, @intCast(0xD800 + (v >> 10)));
        try appendUnit(a, out, @intCast(0xDC00 + (v & 0x3FF)));
    } else try appendUnit(a, out, @intCast(cp));
}

/// The code unit of the sequence at byte `i`, and the sequence length.
pub inline fn unitAt(s: []const u8, i: usize) struct { u16, usize } {
    const c = s[i];
    if (c < 0x80) return .{ c, 1 };
    if (c < 0xE0) {
        if (i + 1 >= s.len) return .{ c, 1 };
        return .{ (@as(u16, c & 0x1F) << 6) | (s[i + 1] & 0x3F), 2 };
    }
    if (i + 2 >= s.len) return .{ c, 1 };
    return .{ (@as(u16, c & 0x0F) << 12) | (@as(u16, s[i + 1] & 0x3F) << 6) | (s[i + 2] & 0x3F), 3 };
}

/// The number of code units.
pub fn length(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        if (c & 0xC0 != 0x80) n += 1;
    }
    return n;
}

/// The byte offset of code unit `k` (s.len past the end).
pub fn offset(s: []const u8, k: usize) usize {
    if (k >= s.len) return s.len;
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len and n < k) {
        i += seqLen(s[i]);
        n += 1;
    }
    return @min(i, s.len);
}

/// Code units `from..to` (indices in units).
pub fn slice(s: []const u8, from: usize, to: usize) []const u8 {
    if (from >= to) return "";
    const i = offset(s, from);
    var j = i;
    var n = from;
    while (j < s.len and n < to) {
        j += seqLen(s[j]);
        n += 1;
    }
    return s[i..@min(j, s.len)];
}

/// The code point at byte `i` (a surrogate pair together) and its length
/// in bytes.
pub fn cpAt(s: []const u8, i: usize) struct { u21, usize } {
    const u, const n = unitAt(s, i);
    if (u >= 0xD800 and u < 0xDC00 and i + n < s.len) {
        const v, const m = unitAt(s, i + n);
        if (v >= 0xDC00 and v < 0xE000) return .{ 0x10000 + ((@as(u21, u) - 0xD800) << 10) + (v - 0xDC00), n + m };
    }
    return .{ u, n };
}

/// The code point at unit `i` of UTF-16 and its length in units.
pub fn cpAt16(s: []const u16, i: usize) struct { u21, usize } {
    const u = s[i];
    if (u >= 0xD800 and u < 0xDC00 and i + 1 < s.len and s[i + 1] >= 0xDC00 and s[i + 1] < 0xE000)
        return .{ 0x10000 + ((@as(u21, u) - 0xD800) << 10) + (s[i + 1] - 0xDC00), 2 };
    return .{ u, 1 };
}

/// UTF-8 (lenient: an invalid byte stands for U+FFFD; WTF-8 surrogates
/// are kept) to CESU-8. Returns `s` itself when it is already canonical.
pub fn fromUtf8(a: Allocator, s: []const u8) ![]const u8 {
    if (isCesu(s)) return s;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacityPrecise(a, s.len + 8);
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            try out.append(a, c);
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch {
            try appendUnit(a, &out, 0xFFFD);
            i += 1;
            continue;
        };
        if (i + n > s.len) {
            try appendUnit(a, &out, 0xFFFD);
            i += 1;
            continue;
        }
        const cp: ?u21 = switch (n) {
            2 => std.unicode.utf8Decode2(s[i..][0..2].*) catch null,
            3 => decode3(s[i..][0..3].*),
            4 => std.unicode.utf8Decode4(s[i..][0..4].*) catch null,
            else => null,
        };
        if (cp) |x| {
            try appendCp(a, &out, x);
            i += n;
        } else {
            try appendUnit(a, &out, 0xFFFD);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

/// A three byte sequence, surrogates allowed.
fn decode3(b: [3]u8) ?u21 {
    if ((b[1] & 0xC0) != 0x80 or (b[2] & 0xC0) != 0x80) return null;
    const cp = (@as(u21, b[0] & 0x0F) << 12) | (@as(u21, b[1] & 0x3F) << 6) | (b[2] & 0x3F);
    return if (cp < 0x800) null else cp;
}

/// CESU-8 to UTF-8: surrogate pairs become four byte sequences; a lone
/// surrogate stays (WTF-8). Returns `s` itself when nothing changes.
pub fn toUtf8(a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, 0xED) == null) return s;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacityPrecise(a, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const cp, const n = cpAt(s, i);
        if (cp >= 0x10000) {
            var buf: [4]u8 = undefined;
            _ = std.unicode.utf8Encode(cp, &buf) catch unreachable;
            try out.appendSlice(a, &buf);
        } else try out.appendSlice(a, s[i .. i + n]);
        i += n;
    }
    return out.toOwnedSlice(a);
}

/// The code units of `s`.
pub fn toUnits(a: Allocator, s: []const u8) ![]u16 {
    const out = try a.alloc(u16, length(s));
    var i: usize = 0;
    var k: usize = 0;
    while (i < s.len) : (k += 1) {
        const u, const n = unitAt(s, i);
        out[k] = u;
        i += n;
    }
    return out[0..k];
}

pub fn fromUnits(a: Allocator, units: []const u16) ![]const u8 {
    var n: usize = 0;
    for (units) |u| n += if (u < 0x80) 1 else if (u < 0x800) 2 else 3;
    var out: std.ArrayList(u8) = try .initCapacity(a, n);
    for (units) |u| out.appendSliceAssumeCapacity(switch (u) {
        0...0x7F => &.{@intCast(u)},
        0x80...0x7FF => &.{ @intCast(0xC0 | (u >> 6)), @intCast(0x80 | (u & 0x3F)) },
        else => &.{ @intCast(0xE0 | (u >> 12)), @intCast(0x80 | ((u >> 6) & 0x3F)), @intCast(0x80 | (u & 0x3F)) },
    });
    return out.items;
}

/// One code unit as a string.
pub fn ofUnit(a: Allocator, u: u16) ![]const u8 {
    if (u < 0x80) return ascii_chars[u .. u + 1];
    var out: std.ArrayList(u8) = .empty;
    try appendUnit(a, &out, u);
    return out.toOwnedSlice(a);
}

const ascii_chars: [128]u8 = blk: {
    var t: [128]u8 = undefined;
    for (&t, 0..) |*c, i| c.* = i;
    break :blk t;
};

/// Trim white space and line terminators.
pub fn trim(s: []const u8, front: bool, back: bool) []const u8 {
    var i: usize = 0;
    var j: usize = s.len;
    if (front) while (i < j) {
        const u, const n = unitAt(s, i);
        if (!isTrim(u)) break;
        i += n;
    };
    if (back) while (j > i) {
        var k = j - 1;
        while (k > i and s[k] & 0xC0 == 0x80) k -= 1;
        const u, _ = unitAt(s, k);
        if (!isTrim(u)) break;
        j = k;
    };
    return s[i..j];
}

/// Find `needle` in `hay` at or after code unit `from`: the unit index.
pub fn indexOf(hay: []const u8, needle: []const u8, from: usize) ?usize {
    const start = offset(hay, from);
    if (start > hay.len) return null;
    const at = find(hay, needle, start) orelse return null;
    // A match starts on a sequence boundary: CESU-8 sequences are
    // self-synchronizing, and a needle starting with a continuation byte
    // cannot occur in canonical strings.
    if (isAscii(hay[0..at])) return at;
    return length(hay[0..at]);
}

/// The last match of `needle` starting at or before code unit `from`.
pub fn lastIndexOf(hay: []const u8, needle: []const u8, from: usize) ?usize {
    const limit = offset(hay, from);
    const end = @min(hay.len, limit + needle.len);
    const at = findLast(hay[0..end], needle) orelse return null;
    return length(hay[0..at]);
}

// Substring search. Scripts choose both the text and what they look for,
// so the search must take linear time whatever they are:
// std.mem.indexOf's Boyer-Moore-Horspool takes up to len(hay) times
// len(needle) comparisons ("aaa...a" for "aa...ab"). Needles of up to
// four bytes use it (at most four comparisons a byte); longer ones the
// Two-Way algorithm (Crochemore and Perrin, as glibc and musl have it),
// which makes fewer than 2·len(hay) + len(needle) comparisons and needs
// no memory.

/// Needles this short are searched for with std.mem (linear for them).
const short_needle = 4;

/// The byte index of the first `needle` in `hay` at or after byte
/// `start` (null when none).
pub fn find(hay: []const u8, needle: []const u8, start: usize) ?usize {
    if (start > hay.len) return null;
    if (needle.len <= short_needle) return std.mem.indexOfPos(u8, hay, start, needle);
    var f: Finder = .init(needle);
    return f.next(hay, start);
}

/// The byte index of the last `needle` in `hay` (null when none).
pub fn findLast(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len > hay.len) return null;
    if (needle.len <= short_needle) return std.mem.lastIndexOf(u8, hay, needle);
    const at = TwoWay(true).search(hay, needle, TwoWay(true).factor(needle)) orelse return null;
    // The match's place counted from the end.
    return hay.len - needle.len - at;
}

/// A needle searched for in a text again and again (split, replace):
/// factored once.
pub const Finder = struct {
    needle: []const u8,
    split: Split,

    pub fn init(needle: []const u8) Finder {
        return .{ .needle = needle, .split = if (needle.len > short_needle) TwoWay(false).factor(needle) else .{ .suffix = 0, .period = 0, .periodic = false } };
    }

    /// The byte index of the first match at or after byte `start`.
    pub fn next(f: *const Finder, hay: []const u8, start: usize) ?usize {
        if (start > hay.len) return null;
        if (f.needle.len <= short_needle) return std.mem.indexOfPos(u8, hay, start, f.needle);
        const at = TwoWay(false).search(hay[start..], f.needle, f.split) orelse return null;
        return start + at;
    }
};

/// A needle's critical factorization: the right half starts at `suffix`;
/// `period` is the needle's period when it is `periodic` (the left half
/// recurs in the right), else the shift after a mismatch in the left half.
const Split = struct { suffix: usize, period: usize, periodic: bool };

/// The Two-Way search, over the bytes as they are or (`rev`) backwards:
/// the first match in the reversed texts is the last one.
fn TwoWay(comptime rev: bool) type {
    return struct {
        inline fn at(s: []const u8, i: usize) u8 {
            return if (rev) s[s.len - 1 - i] else s[i];
        }

        /// The maximal suffix of `n` for the order `less` (true: bytes in
        /// ascending order, false: descending): where it starts (minus
        /// one, wrapping) and its period.
        fn maxSuffix(n: []const u8, comptime less: bool) struct { usize, usize } {
            var ms: usize = std.math.maxInt(usize);
            var j: usize = 0;
            var k: usize = 1;
            var p: usize = 1;
            while (j + k < n.len) {
                const a = at(n, j + k);
                const b = at(n, ms +% k);
                if (if (less) a < b else b < a) {
                    // The suffix is smaller: the period is all of it so far.
                    j += k;
                    k = 1;
                    p = j -% ms;
                } else if (a == b) {
                    // Through a repetition of the period.
                    if (k != p) {
                        k += 1;
                    } else {
                        j += p;
                        k = 1;
                    }
                } else {
                    // The suffix is larger: start again from here.
                    ms = j;
                    j += 1;
                    k = 1;
                    p = 1;
                }
            }
            return .{ ms, p };
        }

        fn factor(n: []const u8) Split {
            var suffix: usize = undefined;
            var period: usize = undefined;
            if (n.len < 3) {
                suffix = n.len - 1;
                period = 1;
            } else {
                const ms, const p = maxSuffix(n, true);
                const ms_rev, const p_rev = maxSuffix(n, false);
                // The shorter of the two suffixes.
                if (ms_rev +% 1 < ms +% 1) {
                    suffix = ms +% 1;
                    period = p;
                } else {
                    suffix = ms_rev +% 1;
                    period = p_rev;
                }
            }
            // Periodic: the left half recurs `period` further on.
            var periodic = period + suffix <= n.len;
            if (periodic) for (0..suffix) |i| {
                if (at(n, i) != at(n, i + period)) {
                    periodic = false;
                    break;
                }
            };
            if (!periodic) period = @max(suffix, n.len - suffix) + 1;
            return .{ .suffix = suffix, .period = period, .periodic = periodic };
        }

        /// The first match of `n` in `h` (indices of the texts as read).
        fn search(h: []const u8, n: []const u8, sp: Split) ?usize {
            const m = n.len;
            if (m > h.len) return null;
            const suffix = sp.suffix;
            var j: usize = 0;
            if (sp.periodic) {
                // A mismatch in the left half moves by the period: what of
                // the period matched (`memory`) is not compared again.
                var memory: usize = 0;
                while (j <= h.len - m) {
                    var i = @max(suffix, memory);
                    while (i < m and at(n, i) == at(h, i + j)) i += 1;
                    if (i >= m) {
                        i = suffix;
                        while (i > memory and at(n, i - 1) == at(h, i - 1 + j)) i -= 1;
                        if (i <= memory) return j;
                        j += sp.period;
                        memory = m - sp.period;
                    } else {
                        j += i - suffix + 1;
                        memory = 0;
                    }
                }
            } else {
                while (j <= h.len - m) {
                    var i = suffix;
                    while (i < m and at(n, i) == at(h, i + j)) i += 1;
                    if (i >= m) {
                        i = suffix;
                        while (i > 0 and at(n, i - 1) == at(h, i - 1 + j)) i -= 1;
                        if (i == 0) return j;
                        j += sp.period;
                    } else j += i - suffix + 1;
                }
            }
            return null;
        }
    };
}

test "substring search is linear and right" {
    // Against the obvious search, for every needle and text of a small
    // alphabet up to some length (the corner cases of the factorization).
    const alphabet = "ab";
    var hay_buf: [10]u8 = undefined;
    var needle_buf: [7]u8 = undefined;
    for (0..needle_buf.len + 1) |nl| {
        const needles = std.math.pow(usize, alphabet.len, nl);
        for (0..needles) |ni| {
            var x = ni;
            for (needle_buf[0..nl]) |*c| {
                c.* = alphabet[x % alphabet.len];
                x /= alphabet.len;
            }
            const needle = needle_buf[0..nl];
            for ([_]usize{ 0, 3, 7, 10 }) |hl| {
                const hays = std.math.pow(usize, alphabet.len, hl);
                for (0..hays) |hi| {
                    var y = hi;
                    for (hay_buf[0..hl]) |*c| {
                        c.* = alphabet[y % alphabet.len];
                        y /= alphabet.len;
                    }
                    const hay = hay_buf[0..hl];
                    for (0..hl + 2) |start| {
                        try std.testing.expectEqual(std.mem.indexOfPosLinear(u8, hay, start, needle), find(hay, needle, start));
                    }
                    try std.testing.expectEqual(std.mem.lastIndexOfLinear(u8, hay, needle), findLast(hay, needle));
                }
            }
        }
    }
    // Longer texts with three letters, pseudo-random.
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var big: [300]u8 = undefined;
    var nd: [40]u8 = undefined;
    for (0..3000) |_| {
        const hl = r.uintLessThan(usize, big.len);
        const nl = r.uintLessThan(usize, nd.len) + 1;
        for (big[0..hl]) |*c| c.* = "abc"[r.uintLessThan(usize, if (r.boolean()) 2 else 3)];
        for (nd[0..nl]) |*c| c.* = "abc"[r.uintLessThan(usize, 2)];
        // Often a piece of the text itself.
        if (hl > nl and r.boolean()) {
            const s = r.uintLessThan(usize, hl - nl);
            @memcpy(nd[0..nl], big[s..][0..nl]);
        }
        const start = r.uintLessThan(usize, hl + 1);
        try std.testing.expectEqual(std.mem.indexOfPosLinear(u8, big[0..hl], start, nd[0..nl]), find(big[0..hl], nd[0..nl], start));
        try std.testing.expectEqual(std.mem.lastIndexOfLinear(u8, big[0..hl], nd[0..nl]), findLast(big[0..hl], nd[0..nl]));
    }
    // The case Boyer-Moore-Horspool takes quadratic time on: a 1 MiB text
    // of one letter and half of it with another at the end, both ways.
    const a = std.testing.allocator;
    const hay = try a.alloc(u8, 1 << 20);
    defer a.free(hay);
    @memset(hay, 'a');
    const needle = try a.alloc(u8, 1 << 19);
    defer a.free(needle);
    @memset(needle, 'a');
    needle[needle.len - 1] = 'b';
    try std.testing.expectEqual(@as(?usize, null), find(hay, needle, 0));
    needle[needle.len - 1] = 'a';
    needle[0] = 'b';
    try std.testing.expectEqual(@as(?usize, null), findLast(hay, needle));
    hay[hay.len - 1] = 'b';
    @memset(needle, 'a');
    needle[needle.len - 1] = 'b';
    try std.testing.expectEqual(@as(?usize, hay.len - needle.len), find(hay, needle, 0));
    const f: Finder = .init(needle);
    try std.testing.expectEqual(@as(?usize, hay.len - needle.len), f.next(hay, 5));
    try std.testing.expectEqual(@as(?usize, null), f.next(hay, hay.len - needle.len + 1));
}

test "canonical decomposition" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "\u{f6}", "o\u{308}" },
        .{ "a\u{308}\u{323}", "a\u{323}\u{308}" },
        .{ "\u{d4db}", "\u{1111}\u{1171}\u{11b6}" },
        .{ "\u{1e69}", "s\u{323}\u{307}" },
        .{ "\u{2126}", "\u{3a9}" },
        .{ "abc", "abc" },
    };
    for (cases) |c| {
        const want = try fromUtf8(a, c[1]);
        try std.testing.expectEqualStrings(want, try nfd(a, try fromUtf8(a, c[0])));
    }
    // The other forms (as Python's unicodedata has them).
    const forms = [_]struct { Form, []const u8, []const u8 }{
        .{ .nfc, "o\u{308}", "\u{f6}" },
        .{ .nfkc, "\u{fb01}", "fi" },
        .{ .nfkd, "\u{1e9b}\u{323}", "s\u{323}\u{307}" },
        .{ .nfc, "\u{1e9b}\u{323}", "\u{1e9b}\u{323}" },
        .{ .nfkc, "\u{1e9b}\u{323}", "\u{1e69}" },
        .{ .nfc, "\u{1111}\u{1171}\u{11b6}", "\u{d4db}" },
        .{ .nfc, "\u{958}", "\u{915}\u{93c}" },
        .{ .nfkc, "\u{2460}\u{bd}", "11\u{2044}2" },
        .{ .nfc, "\u{301}a\u{301}", "\u{301}\u{e1}" },
    };
    for (forms) |c| {
        const want = try fromUtf8(a, c[2]);
        try std.testing.expectEqualStrings(want, try normalize(a, try fromUtf8(a, c[1]), c[0], 100));
    }
    try std.testing.expectError(error.TooLong, normalize(a, try fromUtf8(a, "\u{fdfa}"), .nfkd, 10));
    try std.testing.expectEqual(@as(u21, 'k'), simpleFold(0x212A));
    try std.testing.expectEqual(@as(u21, 0xDF), simpleFold(0x1E9E));
    try std.testing.expectEqual(@as(u21, 0x130), simpleFold(0x130));
}

test "cesu-8 round trips" {
    const a = std.testing.allocator;
    const s = try fromUtf8(a, "a\u{1F600}b");
    defer a.free(s);
    try std.testing.expectEqual(@as(usize, 4), length(s));
    const back = try toUtf8(a, s);
    defer a.free(back);
    try std.testing.expectEqualStrings("a\u{1F600}b", back);
    try std.testing.expectEqualStrings("b", slice(s, 3, 4));
    try std.testing.expectEqual(@as(?usize, 3), indexOf(s, "b", 0));
}

const unicode = @import("unicode.zig");

fn findRun(runs: []const unicode.Run, cp: u21) ?u21 {
    var lo: usize = 0;
    var hi: usize = runs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const r = runs[mid];
        if (cp < r.first) {
            hi = mid;
        } else if (cp > r.last) {
            lo = mid + 1;
        } else {
            if ((cp - r.first) % r.stride != 0) return null;
            return @intCast(@as(i32, cp) + r.delta);
        }
    }
    return null;
}

fn findMulti(multi: []const unicode.Multi, cp: u21) ?*const unicode.Multi {
    var lo: usize = 0;
    var hi: usize = multi.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < multi[mid].cp) {
            hi = mid;
        } else if (cp > multi[mid].cp) {
            lo = mid + 1;
        } else return &multi[mid];
    }
    return null;
}

/// The full (unconditional) case mapping of `cp` into `out`: the number
/// of code points.
pub fn mapCase(cp: u21, upper: bool, out: *[3]u21) usize {
    if (cp < 0x80) {
        const c: u8 = @intCast(cp);
        out[0] = if (upper) std.ascii.toUpper(c) else std.ascii.toLower(c);
        return 1;
    }
    const multi: []const unicode.Multi = if (upper) &unicode.upper_multi else &unicode.lower_multi;
    if (findMulti(multi, cp)) |m| {
        for (0..m.len) |i| out[i] = m.to[i];
        return m.len;
    }
    out[0] = findRun(if (upper) &unicode.upper_runs else &unicode.lower_runs, cp) orelse cp;
    return 1;
}

/// Simple case folding (CaseFolding.txt, C and S), for regular
/// expressions with the i and u flags.
pub fn simpleFold(cp: u21) u21 {
    if (cp < 0x80) return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
    return findRun(&unicode.fold_runs, cp) orelse cp;
}

/// The characters other than `f` that fold to `f`.
pub fn foldInverse(f: u21) []const [2]u21 {
    const t = &unicode.fold_inverse;
    var lo: usize = 0;
    var hi: usize = t.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (t[mid][0] < f) lo = mid + 1 else hi = mid;
    }
    var end = lo;
    while (end < t.len and t[end][0] == f) end += 1;
    return t[lo..end];
}

/// The canonical combining class of `cp`.
pub fn combiningClass(cp: u21) u8 {
    if (cp < 0x300) return 0;
    const t = &unicode.ccc;
    var lo: usize = 0;
    var hi: usize = t.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < t[mid].first) {
            hi = mid;
        } else if (cp > t[mid].last) {
            lo = mid + 1;
        } else return t[mid].class;
    }
    return 0;
}

/// The full canonical decomposition of `cp`, Hangul syllables aside;
/// null when it has none.
fn decomposition(cp: u21) ?[]const u21 {
    if (cp < 0xC0) return null;
    const t = &unicode.decomp;
    var lo: usize = 0;
    var hi: usize = t.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < t[mid].cp) {
            hi = mid;
        } else if (cp > t[mid].cp) {
            lo = mid + 1;
        } else return unicode.decomp_data[t[mid].off..][0..t[mid].len];
    }
    return null;
}

/// Normalization Form D of a string (CESU-8): canonical decomposition
/// and canonical order. Returns `s` itself when nothing changes.
pub fn nfd(a: Allocator, s: []const u8) ![]const u8 {
    return normalize(a, s, .nfd, std.math.maxInt(usize)) catch |e| switch (e) {
        error.TooLong => unreachable,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

pub const Form = enum { nfc, nfd, nfkc, nfkd };

/// A string (CESU-8) in a Normalization Form; `s` itself when nothing
/// changes. TooLong past `max` code points.
pub fn normalize(a: Allocator, s: []const u8, form: Form, max: usize) error{ OutOfMemory, TooLong }![]const u8 {
    if (isAscii(s)) return s;
    const compat = form == .nfkc or form == .nfkd;
    var cps: std.ArrayList(u21) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const cp, const n = cpAt(s, i);
        i += n;
        if (cp >= 0xAC00 and cp <= 0xD7A3) {
            // Hangul syllables: L V (T).
            const k = cp - 0xAC00;
            try cps.append(a, 0x1100 + k / 588);
            try cps.append(a, 0x1161 + (k % 588) / 28);
            if (k % 28 != 0) try cps.append(a, 0x11A7 + k % 28);
        } else {
            var one: [1]u21 = undefined;
            const d = (if (compat) compatDecomposition(cp, &one) else null) orelse decomposition(cp);
            if (d) |x| try cps.appendSlice(a, x) else try cps.append(a, cp);
        }
        if (cps.items.len > max) return error.TooLong;
    }
    // Canonical order: each run of non-zero classes sorted, stably, by
    // class (a block sort, so that a long run costs n log n).
    const v = cps.items;
    var j: usize = 0;
    while (j < v.len) {
        if (combiningClass(v[j]) == 0) {
            j += 1;
            continue;
        }
        var end = j + 1;
        while (end < v.len and combiningClass(v[end]) != 0) end += 1;
        if (end - j > 1) std.sort.block(u21, v[j..end], {}, byClass);
        j = end;
    }
    if (form == .nfc or form == .nfkc) composeAll(&cps);
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacityPrecise(a, s.len + cps.items.len);
    for (cps.items) |cp| try appendCp(a, &out, cp);
    if (std.mem.eql(u8, out.items, s)) return s;
    return out.items;
}

fn byClass(_: void, x: u21, y: u21) bool {
    return combiningClass(x) < combiningClass(y);
}

/// The compatibility decomposition of `cp` when it differs from the
/// canonical one (a single character in `one`).
fn compatDecomposition(cp: u21, one: *[1]u21) ?[]const u21 {
    if (cp < 0xA0) return null;
    const t = &unicode.compat;
    var lo: usize = 0;
    var hi: usize = t.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < t[mid].cp) {
            hi = mid;
        } else if (cp > t[mid].cp) {
            lo = mid + 1;
        } else return unicode.compat_data[t[mid].off..][0..t[mid].len];
    }
    const r = &unicode.compat_runs;
    lo = 0;
    hi = r.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < r[mid].first) {
            hi = mid;
        } else if (cp > r[mid].last) {
            lo = mid + 1;
        } else {
            one[0] = @intCast(@as(i32, cp) + r[mid].delta);
            return one[0..1];
        }
    }
    return null;
}

/// The canonical composite of a starter and the character after it.
fn composePair(x: u21, y: u21) ?u21 {
    // Hangul: L V, then LV T.
    if (x >= 0x1100 and x < 0x1100 + 19 and y >= 0x1161 and y < 0x1161 + 21)
        return 0xAC00 + ((x - 0x1100) * 21 + (y - 0x1161)) * 28;
    if (x >= 0xAC00 and x < 0xAC00 + 11172 and (x - 0xAC00) % 28 == 0 and y > 0x11A7 and y < 0x11A7 + 28)
        return x + (y - 0x11A7);
    const t = &unicode.compose;
    var lo: usize = 0;
    var hi: usize = t.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const e = t[mid];
        if (x < e[0] or (x == e[0] and y < e[1])) {
            hi = mid;
        } else if (x > e[0] or y > e[1]) {
            lo = mid + 1;
        } else return e[2];
    }
    return null;
}

/// Canonical composition (UAX #15) of a decomposed, ordered sequence.
fn composeAll(list: *std.ArrayList(u21)) void {
    const v = list.items;
    if (v.len == 0) return;
    var starter_pos: usize = 0;
    var starter = v[0];
    // A sequence that starts with a mark composes nothing into it.
    var last: u16 = if (combiningClass(starter) == 0) 0 else 256;
    var w: usize = 1;
    for (v[1..]) |ch| {
        const cc: u16 = combiningClass(ch);
        if (composePair(starter, ch)) |comp| if (last < cc or last == 0) {
            v[starter_pos] = comp;
            starter = comp;
            continue;
        };
        if (cc == 0) {
            starter_pos = w;
            starter = ch;
        }
        last = cc;
        v[w] = ch;
        w += 1;
    }
    list.items.len = w;
}

/// The value of hex digits (no sign, no prefix: std.fmt.parseInt takes
/// "+1").
pub fn hexValue(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 8) return null;
    var v: u32 = 0;
    for (s) |c| v = v * 16 + (std.fmt.charToDigit(c, 16) catch return null);
    return v;
}

/// The Cased and Case_Ignorable properties (for the final sigma).
pub fn isCased(cp: u21) bool {
    return inTable(&unicode.cased, cp);
}

pub fn isCaseIgnorable(cp: u21) bool {
    return inTable(&unicode.case_ignorable, cp);
}

/// Whether `cp` is in a sorted table of ranges.
pub fn inTable(table: []const [2]u21, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < table[mid][0]) {
            hi = mid;
        } else if (cp > table[mid][1]) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

/// String.prototype.toUpperCase / toLowerCase.
pub fn changeCase(a: Allocator, s: []const u8, upper: bool) ![]const u8 {
    if (isAscii(s)) {
        var changes = false;
        for (s) |c| if ((if (upper) std.ascii.isLower(c) else std.ascii.isUpper(c))) {
            changes = true;
            break;
        };
        if (!changes) return s;
        const out = try a.alloc(u8, s.len);
        for (s, out) |c, *o| o.* = if (upper) std.ascii.toUpper(c) else std.ascii.toLower(c);
        return out;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacityPrecise(a, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const cp, const n = cpAt(s, i);
        var buf: [3]u21 = undefined;
        if (!upper and cp == 0x3A3) {
            // Final sigma: after a cased letter, not before one.
            if (finalSigma(s, i, n)) {
                try appendCp(a, &out, 0x3C2);
                i += n;
                continue;
            }
        }
        const k = if (cp >= 0xD800 and cp < 0xE000) blk: {
            buf[0] = cp;
            break :blk 1;
        } else mapCase(cp, upper, &buf);
        for (buf[0..k]) |c| try appendCp(a, &out, c);
        i += n;
    }
    return out.toOwnedSlice(a);
}

fn finalSigma(s: []const u8, i: usize, n: usize) bool {
    // Before: a cased letter, skipping case-ignorable ones.
    var j = i;
    var before = false;
    while (j > 0) {
        var k = j - 1;
        while (k > 0 and s[k] & 0xC0 == 0x80) k -= 1;
        var cp, _ = cpAt(s, k);
        // A low surrogate: step over its pair.
        if (cp >= 0xDC00 and cp < 0xE000 and k >= 3) {
            const p, const pn = cpAt(s, k - 3);
            if (pn == 6) {
                cp = p;
                k -= 3;
            }
        }
        if (isCaseIgnorable(cp)) {
            j = k;
            continue;
        }
        before = isCased(cp);
        break;
    }
    if (!before) return false;
    j = i + n;
    while (j < s.len) {
        const cp, const m = cpAt(s, j);
        if (isCaseIgnorable(cp)) {
            j += m;
            continue;
        }
        return !isCased(cp);
    }
    return true;
}
