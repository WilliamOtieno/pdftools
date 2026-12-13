//! Numbers of the JavaScript interpreter: conversions to and from text
//! exactly as ECMAScript specifies them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ustr = @import("str.zig");
const lex = @import("lex.zig");

pub fn jsMod(x: f64, y: f64) f64 {
    // Small integers (the common case) without fmod.
    if (@abs(x) < 2147483648.0 and @abs(y) < 2147483648.0 and @trunc(x) == x and @trunc(y) == y and y != 0 and x > 0) {
        const r = @rem(@as(i64, @intFromFloat(x)), @as(i64, @intFromFloat(y)));
        return @floatFromInt(r);
    }
    if (std.math.isNan(x) or std.math.isNan(y) or std.math.isInf(x) or y == 0) return std.math.nan(f64);
    if (std.math.isInf(y)) return x;
    if (x == 0) return x;
    return @rem(x, y);
}

pub fn uint32(x: f64) u32 {
    if (std.math.isNan(x) or std.math.isInf(x)) return 0;
    if (x >= 0 and x < 4294967296.0) return @intFromFloat(@trunc(x));
    const m = @mod(@trunc(x), 4294967296.0);
    return @intFromFloat(m);
}

pub fn int32(x: f64) i32 {
    return @bitCast(uint32(x));
}

pub fn uint16(x: f64) u16 {
    return @truncate(uint32(x));
}

/// ToIntegerOrInfinity (ES5 ToInteger; -0 becomes +0).
pub fn toInteger(x: f64) f64 {
    if (std.math.isNan(x)) return 0;
    if (std.math.isInf(x)) return x;
    const t = @trunc(x);
    return if (t == 0) 0 else t;
}

/// ToNumber of a string (CESU-8).
pub fn stringToNumber(s0: []const u8) f64 {
    const s = ustr.trim(s0, true, true);
    if (s.len == 0) return 0;
    if (s.len > 2 and s[0] == '0') {
        const radix: u8 = switch (s[1] | 0x20) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => 0,
        };
        if (radix != 0) {
            for (s[2..]) |c| _ = std.fmt.charToDigit(c, radix) catch return std.math.nan(f64);
            return lex.parseRadix(s[2..], radix);
        }
    }
    const n = decimalPrefix(s);
    if (n != s.len) return std.math.nan(f64);
    return parseDecimalText(s);
}

/// The length of the longest StrDecimalLiteral at the start of `s`
/// (0 when none).
pub fn decimalPrefix(s: []const u8) usize {
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    if (std.mem.startsWith(u8, s[i..], "Infinity")) return i + 8;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        if (digits == 0 and !(i + 1 < s.len and std.ascii.isDigit(s[i + 1]))) return 0;
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    }
    if (digits == 0) return 0;
    if (i < s.len and (s[i] | 0x20) == 'e') {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        if (j < s.len and std.ascii.isDigit(s[j])) {
            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
            i = j;
        }
    }
    return i;
}

/// The value of a StrDecimalLiteral.
pub fn parseDecimalText(s: []const u8) f64 {
    var t = s;
    var neg = false;
    if (t.len > 0 and (t[0] == '+' or t[0] == '-')) {
        neg = t[0] == '-';
        t = t[1..];
    }
    const v: f64 = if (std.mem.eql(u8, t, "Infinity")) std.math.inf(f64) else lex.parseDecimal(t);
    return if (neg) -v else v;
}

/// Number::toString(10).
pub fn toString(a: Allocator, x: f64) ![]const u8 {
    if (std.math.isNan(x)) return "NaN";
    if (x == 0) return "0";
    if (std.math.isInf(x)) return if (x > 0) "Infinity" else "-Infinity";
    if (x < 0) {
        const pos = try toString(a, -x);
        return std.mem.concat(a, u8, &.{ "-", pos });
    }
    if (x < 1e15 and @trunc(x) == x) {
        if (x < 10) return digit_strs[@intFromFloat(x)..][0..1];
        return std.fmt.allocPrint(a, "{d}", .{@as(u64, @intFromFloat(x))});
    }
    var digits: [32]u8 = undefined;
    var k: usize = 0;
    var e: i32 = 0;
    shortest(x, &digits, &k, &e);
    const n: i32 = e + 1;
    const ki: i32 = @intCast(k);
    var out: std.ArrayList(u8) = .empty;
    if (ki <= n and n <= 21) {
        try out.appendSlice(a, digits[0..k]);
        try out.appendNTimes(a, '0', @intCast(n - ki));
    } else if (0 < n and n <= 21) {
        try out.appendSlice(a, digits[0..@intCast(n)]);
        try out.append(a, '.');
        try out.appendSlice(a, digits[@intCast(n)..k]);
    } else if (-6 < n and n <= 0) {
        try out.appendSlice(a, "0.");
        try out.appendNTimes(a, '0', @intCast(-n));
        try out.appendSlice(a, digits[0..k]);
    } else {
        try out.append(a, digits[0]);
        if (k > 1) {
            try out.append(a, '.');
            try out.appendSlice(a, digits[1..k]);
        }
        try out.print(a, "e{s}{d}", .{ if (n - 1 >= 0) "+" else "-", @abs(n - 1) });
    }
    return out.toOwnedSlice(a);
}

const digit_strs = "0123456789";

/// The shortest digits that read back as `x` (> 0), and the decimal
/// exponent of the first.
pub fn shortest(x: f64, digits: *[32]u8, k: *usize, e: *i32) void {
    var buf: [64]u8 = undefined;
    const s = std.fmt.float.render(&buf, x, .{ .mode = .scientific }) catch unreachable;
    const epos = std.mem.indexOfScalar(u8, s, 'e') orelse s.len;
    var n: usize = 0;
    for (s[0..epos]) |c| if (std.ascii.isDigit(c)) {
        digits[n] = c;
        n += 1;
    };
    while (n > 1 and digits[n - 1] == '0') n -= 1;
    k.* = n;
    e.* = if (epos < s.len) std.fmt.parseInt(i32, s[epos + 1 ..], 10) catch 0 else 0;
}

/// Number::toString(radix) for radix other than 10 (the algorithm V8
/// uses: the shortest digits that read back, rounding to even).
pub fn toRadixString(a: Allocator, value: f64, radix: u8) ![]const u8 {
    if (std.math.isNan(value)) return "NaN";
    if (std.math.isInf(value)) return if (value > 0) "Infinity" else "-Infinity";
    if (value == 0) return "0";
    const chars = "0123456789abcdefghijklmnopqrstuvwxyz";
    const size = 2200;
    var buffer: [size]u8 = undefined;
    var integer_cursor: usize = size / 2;
    var fraction_cursor: usize = integer_cursor;
    const negative = value < 0;
    const v = @abs(value);
    var integer = @floor(v);
    var fraction = v - integer;
    const r: f64 = @floatFromInt(radix);
    var delta = 0.5 * (std.math.nextAfter(f64, v, std.math.inf(f64)) - v);
    delta = @max(std.math.nextAfter(f64, 0.0, 1.0), delta);
    if (fraction >= delta) {
        buffer[fraction_cursor] = '.';
        fraction_cursor += 1;
        while (true) {
            fraction *= r;
            delta *= r;
            const digit: usize = @intFromFloat(fraction);
            buffer[fraction_cursor] = chars[digit];
            fraction_cursor += 1;
            fraction -= @floatFromInt(digit);
            if (fraction > 0.5 or (fraction == 0.5 and (digit & 1) == 1)) {
                if (fraction + delta > 1) {
                    while (true) {
                        fraction_cursor -= 1;
                        if (fraction_cursor == size / 2) {
                            integer += 1;
                            break;
                        }
                        const c = buffer[fraction_cursor];
                        const d: usize = if (c > '9') c - 'a' + 10 else c - '0';
                        if (d + 1 < radix) {
                            buffer[fraction_cursor] = chars[d + 1];
                            fraction_cursor += 1;
                            break;
                        }
                    }
                    break;
                }
            }
            if (!(fraction >= delta) or fraction_cursor >= size - 2) break;
        }
    }
    // Integer digits; digits below the precision are zeros.
    while (integer / r >= 9007199254740992.0) {
        integer /= r;
        integer_cursor -= 1;
        buffer[integer_cursor] = '0';
    }
    while (true) {
        const rem = @mod(integer, r);
        integer_cursor -= 1;
        buffer[integer_cursor] = chars[@intFromFloat(rem)];
        integer = (integer - rem) / r;
        if (!(integer > 0)) break;
    }
    if (negative) {
        integer_cursor -= 1;
        buffer[integer_cursor] = '-';
    }
    return a.dupe(u8, buffer[integer_cursor..fraction_cursor]);
}

// Exact decimal digits. f64 values are m * 2^e exactly; these work on
// big integers so every rounding is of the exact value, ties away from
// zero (the larger n, as the specification asks).

const Big = u2048;

fn pow10(k: u32) Big {
    var p: Big = 1;
    for (0..k) |_| p *= 10;
    return p;
}

fn parts(x: f64) struct { u64, i32 } {
    const bits: u64 = @bitCast(x);
    const exp_bits: i32 = @intCast((bits >> 52) & 0x7FF);
    const frac_bits = bits & ((@as(u64, 1) << 52) - 1);
    if (exp_bits == 0) return .{ frac_bits, -1074 };
    return .{ frac_bits | (@as(u64, 1) << 52), exp_bits - 1075 };
}

/// round_half_up(x * 10^k) for x >= 0 (k may be negative).
fn scaledRound(x: f64, k: i32) Big {
    const m, const e = parts(x);
    var num: Big = m;
    var den: Big = 1;
    if (e >= 0) num <<= @intCast(e) else den <<= @intCast(-e);
    if (k >= 0) num *= pow10(@intCast(k)) else den *= pow10(@intCast(-k));
    return (2 * num + den) / (2 * den);
}

fn bigDigits(a: Allocator, n: Big) ![]u8 {
    return std.fmt.allocPrint(a, "{d}", .{n});
}

/// Whether x (> 0) >= 10^e.
fn atLeastPow10(x: f64, e: i32) bool {
    const m, const q = parts(x);
    var num: Big = m;
    var den: Big = 1;
    if (q >= 0) num <<= @intCast(q) else den <<= @intCast(-q);
    if (e >= 0) den *= pow10(@intCast(e)) else num *= pow10(@intCast(-e));
    return num >= den;
}

/// `p` significant digits of x (> 0) rounded, and the exponent of the
/// first digit: n and e with 10^(p-1) <= n < 10^p and n * 10^(e-p+1)
/// nearest x (the larger on a tie).
fn precisionDigits(a: Allocator, x: f64, p: u32) !struct { []u8, i32 } {
    // e = floor(log10(x)) exactly.
    var e: i32 = @intFromFloat(@floor(std.math.log10(x)));
    while (!atLeastPow10(x, e)) e -= 1;
    while (atLeastPow10(x, e + 1)) e += 1;
    var n = scaledRound(x, @as(i32, @intCast(p)) - 1 - e);
    if (n >= pow10(p)) {
        n = pow10(p - 1);
        e += 1;
    }
    return .{ try bigDigits(a, n), e };
}

/// Number.prototype.toFixed.
pub fn toFixedExact(a: Allocator, x: f64, f: u7) ![]const u8 {
    if (std.math.isNan(x)) return "NaN";
    if (@abs(x) >= 1e21 or std.math.isInf(x)) return toString(a, x);
    const neg = x < 0;
    const n = scaledRound(@abs(x), f);
    var digits = try bigDigits(a, n);
    if (digits.len <= f) {
        const padded = try a.alloc(u8, @as(usize, f) + 1);
        @memset(padded[0 .. f + 1 - digits.len], '0');
        @memcpy(padded[f + 1 - digits.len ..], digits);
        digits = padded;
    }
    var out: std.ArrayList(u8) = .empty;
    if (neg and n != 0 or neg and x != 0) try out.append(a, '-');
    try out.appendSlice(a, digits[0 .. digits.len - f]);
    if (f > 0) {
        try out.append(a, '.');
        try out.appendSlice(a, digits[digits.len - f ..]);
    }
    return out.toOwnedSlice(a);
}

/// Number.prototype.toPrecision (p in 1..100).
pub fn toPrecision(a: Allocator, x: f64, p: u32) ![]const u8 {
    if (!std.math.isFinite(x)) return toString(a, x);
    var out: std.ArrayList(u8) = .empty;
    if (x < 0) try out.append(a, '-');
    var digits: []u8 = undefined;
    var e: i32 = 0;
    if (x == 0) {
        digits = try a.alloc(u8, p);
        @memset(digits, '0');
    } else {
        digits, e = try precisionDigits(a, @abs(x), p);
    }
    const pi: i32 = @intCast(p);
    if (e < -6 or e >= pi) {
        try out.append(a, digits[0]);
        if (p > 1) {
            try out.append(a, '.');
            try out.appendSlice(a, digits[1..p]);
        }
        try out.print(a, "e{s}{d}", .{ if (e >= 0) "+" else "-", @abs(e) });
    } else if (e == pi - 1) {
        try out.appendSlice(a, digits[0..p]);
    } else if (e >= 0) {
        const k: usize = @intCast(e + 1);
        try out.appendSlice(a, digits[0..k]);
        try out.append(a, '.');
        try out.appendSlice(a, digits[k..p]);
    } else {
        try out.appendSlice(a, "0.");
        try out.appendNTimes(a, '0', @intCast(-(e + 1)));
        try out.appendSlice(a, digits[0..p]);
    }
    return out.toOwnedSlice(a);
}

/// Number.prototype.toExponential; `f` null for as many digits as
/// needed.
pub fn toExponential(a: Allocator, x: f64, f: ?u32) ![]const u8 {
    if (!std.math.isFinite(x)) return toString(a, x);
    var digits: []u8 = undefined;
    var e: i32 = 0;
    if (f) |ff| {
        if (x == 0) {
            digits = try a.alloc(u8, ff + 1);
            @memset(digits, '0');
        } else digits, e = try precisionDigits(a, @abs(x), ff + 1);
    } else if (x == 0) {
        digits = try a.dupe(u8, "0");
    } else {
        var buf: [32]u8 = undefined;
        var k: usize = 0;
        shortest(@abs(x), &buf, &k, &e);
        digits = try a.dupe(u8, buf[0..k]);
    }
    var out: std.ArrayList(u8) = .empty;
    if (x < 0) try out.append(a, '-');
    try out.append(a, digits[0]);
    if (digits.len > 1) {
        try out.append(a, '.');
        try out.appendSlice(a, digits[1..]);
    }
    try out.print(a, "e{s}{d}", .{ if (e >= 0) "+" else "-", @abs(e) });
    return out.toOwnedSlice(a);
}

pub fn groupThousands(a: Allocator, s: []const u8, sep: u8, point: u8) ![]const u8 {
    var neg = false;
    var t = s;
    if (t.len > 0 and t[0] == '-') {
        neg = true;
        t = t[1..];
    }
    const dot = std.mem.indexOfScalar(u8, t, '.') orelse t.len;
    var out: std.ArrayList(u8) = .empty;
    if (neg) try out.append(a, '-');
    for (t[0..dot], 0..) |ch, i| {
        if (i > 0 and (dot - i) % 3 == 0 and sep != 0) try out.append(a, sep);
        try out.append(a, ch);
    }
    if (dot < t.len) {
        try out.append(a, point);
        try out.appendSlice(a, t[dot + 1 ..]);
    }
    return out.toOwnedSlice(a);
}

/// An array index key ("0", "17"; not "01"), below 2^32 - 1.
pub fn arrayIndex(key: []const u8) ?u32 {
    if (key.len == 0 or key.len > 10) return null;
    if (key.len > 1 and key[0] == '0') return null;
    var v: u64 = 0;
    for (key) |c| {
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
    }
    if (v >= 4294967295) return null;
    return @intCast(v);
}

test "exact number text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("3", try toPrecision(a, 2.5, 1));
    try std.testing.expectEqualStrings("9.999999999999999e-22", try toPrecision(a, 1e-21, 16));
    try std.testing.expectEqualStrings("1.00e+21", try toPrecision(a, 1e21, 3));
    try std.testing.expectEqualStrings("0.000123", try toPrecision(a, 0.000123, 3));
    try std.testing.expectEqualStrings("1.3", try toFixedExact(a, 1.25, 1));
    try std.testing.expectEqualStrings("1.0e+0", try toExponential(a, 1, 1));
    try std.testing.expectEqualStrings("ff.8", try toRadixString(a, 255.5, 16));
    try std.testing.expectEqualStrings("1e+21", try toString(a, 1e21));
}
