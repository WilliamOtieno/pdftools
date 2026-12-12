//! XFA picture clauses (XFA 3.3 chapter 28, "Picture Clause
//! Specification") and the date, time and number arithmetic behind
//! FormCalc's date functions.
//!
//! Supported: the date symbols (D DD J JJJ M MM MMM MMMM E EEE EEEE e G YY
//! YYYY w WW), the time symbols (h hh k kk H HH K KK M MM S SS FFF A Z z
//! zz), numeric pictures (9 Z z 8 , . V v $ S s + - % ( ) CR cr DB db, E
//! for an exponent), text pictures (A X O 0 9 t), quoted literals,
//! `date{}`, `time{}`, `datetime{}`, `num{}`, `text{}`, `null{}` and
//! `zero{}` categories, alternatives separated by `|`, and the locale
//! patterns `date.short{}` ... `num.currency{}`. Locale data is en_US only:
//! other locales fall back to it.
//!
//! Dates are FormCalc day numbers (1 = January 1, 1900, proleptic
//! Gregorian); times are milliseconds since midnight.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Longest picture or value handled; longer ones do not format.
pub const max_len = 4096;

pub const Date = struct { year: i32, month: u8, day: u8 };

/// Days since 1970-01-01 of a proleptic Gregorian date.
pub fn civilDays(y: i64, m: u8, d: u8) i64 {
    const yy = if (m <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp: i64 = @mod(@as(i64, m) + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub fn civilFromDays(days: i64) Date {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = @intCast(if (m <= 2) y + 1 else y), .month = @intCast(m), .day = @intCast(d) };
}

const epoch_1900 = civilDays(1900, 1, 1);

/// The FormCalc day number of a date (1 for 1900-01-01).
pub fn dayNumber(d: Date) i64 {
    return civilDays(d.year, d.month, d.day) - epoch_1900 + 1;
}

/// Day numbers FormCalc handles: 1900-01-01 to 9999-12-31.
pub const max_day = 2958465;

pub fn fromDayNumber(n: i64) Date {
    return civilFromDays(std.math.clamp(n, -1_000_000, 10_000_000) - 1 + epoch_1900);
}

pub fn isLeap(y: i32) bool {
    return @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
}

pub fn daysInMonth(y: i32, m: u8) u8 {
    return switch (m) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeap(y)) 29 else 28,
        else => 0,
    };
}

pub fn validDate(d: Date) bool {
    return d.year >= 1 and d.year <= 9999 and d.month >= 1 and d.month <= 12 and d.day >= 1 and d.day <= daysInMonth(d.year, d.month);
}

/// 1 (Sunday) to 7 (Saturday).
pub fn weekday(d: Date) u8 {
    // 1900-01-01 was a Monday.
    return @intCast(@mod(dayNumber(d), 7) + 1);
}

fn dayOfYear(d: Date) u16 {
    return @intCast(civilDays(d.year, d.month, d.day) - civilDays(d.year, 1, 1) + 1);
}

pub const ms_per_day = 86_400_000;

/// A time of day.
pub const Time = struct {
    /// Milliseconds since midnight.
    ms: i64,
    /// Offset from GMT in minutes, when the text gave one.
    zone: ?i32 = null,
};

pub const Locale = struct {
    name: []const u8,
    months: [12][]const u8,
    short_months: [12][]const u8,
    days: [7][]const u8,
    short_days: [7][]const u8,
    am: []const u8,
    pm: []const u8,
    /// short, medium, long, full.
    date_formats: [4][]const u8,
    time_formats: [4][]const u8,
    num_integer: []const u8,
    num_decimal: []const u8,
    num_currency: []const u8,
    num_percent: []const u8,
    currency: []const u8,
    radix: u8,
    grouping: u8,
};

pub const en_us: Locale = .{
    .name = "en_US",
    .months = .{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" },
    .short_months = .{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" },
    .days = .{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" },
    .short_days = .{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" },
    .am = "AM",
    .pm = "PM",
    .date_formats = .{ "M/D/YY", "MMM D, YYYY", "MMMM D, YYYY", "EEEE, MMMM D, YYYY" },
    .time_formats = .{ "h:MM A", "h:MM:SS A", "h:MM:SS A Z", "h:MM:SS A Z" },
    .num_integer = "z,zzz,zzz,zzz,zzz,zzz",
    .num_decimal = "z,zzz,zzz,zzz,zzz,zz9.zzz",
    .num_currency = "$z,zzz,zzz,zzz,zzz,zz9.99|($z,zzz,zzz,zzz,zzz,zz9.99)",
    .num_percent = "z,zzz,zzz,zzz,zzz,zz9%",
    .currency = "$",
    .radix = '.',
    .grouping = ',',
};

/// The locale called `name` (en_US for any other).
pub fn locale(name: ?[]const u8) *const Locale {
    _ = name;
    return &en_us;
}

/// Is `name` a locale the functions know (or a plausible locale name)?
pub fn knownLocale(name: []const u8) bool {
    return name.len >= 2 and name.len <= 16;
}

// Numbers as decimal digits

/// A finite number as decimal digits: value = 0.d1 d2 ... dn * 10^exp.
pub const Dec = struct {
    neg: bool = false,
    digits: [40]u8 = undefined,
    len: usize = 0,
    exp: i32 = 0,

    /// `x` with at most `sig` significant digits (rounded half away from
    /// zero from its shortest representation), so that 1.005 stays
    /// 1.005 and 0.1 + 0.2 reads 0.3 at 15 digits.
    pub fn fromFloat(x: f64, sig: usize) Dec {
        var d: Dec = .{ .neg = x < 0 or (x == 0 and std.math.signbit(x)) };
        if (x == 0 or !std.math.isFinite(x)) return d;
        var buf: [64]u8 = undefined;
        const s = std.fmt.float.render(&buf, @abs(x), .{ .mode = .scientific }) catch return d;
        // "d.ddddde-12" or "de3"
        const e_at = std.mem.indexOfScalar(u8, s, 'e') orelse s.len;
        for (s[0..e_at]) |c| if (c >= '0' and c <= '9') {
            if (d.len < d.digits.len) {
                d.digits[d.len] = c;
                d.len += 1;
            }
        };
        const e10 = if (e_at < s.len) std.fmt.parseInt(i32, s[e_at + 1 ..], 10) catch 0 else 0;
        d.exp = e10 + 1;
        d.trimZeros();
        if (d.len > sig) d.roundAt(sig);
        return d;
    }

    fn trimZeros(d: *Dec) void {
        while (d.len > 0 and d.digits[d.len - 1] == '0') d.len -= 1;
        var lead: usize = 0;
        while (lead < d.len and d.digits[lead] == '0') lead += 1;
        if (lead > 0) {
            std.mem.copyForwards(u8, d.digits[0 .. d.len - lead], d.digits[lead..d.len]);
            d.len -= lead;
            d.exp -= @intCast(lead);
        }
        if (d.len == 0) d.exp = 0;
    }

    /// Keep `n` significant digits, rounding half away from zero.
    fn roundAt(d: *Dec, n: usize) void {
        if (n >= d.len) return;
        const up = d.digits[n] >= '5';
        d.len = n;
        if (up) {
            var i = n;
            while (true) {
                if (i == 0) {
                    // 999 -> 1000
                    std.mem.copyBackwards(u8, d.digits[1 .. d.len + 1], d.digits[0..d.len]);
                    d.digits[0] = '1';
                    d.len += 1;
                    d.exp += 1;
                    break;
                }
                i -= 1;
                if (d.digits[i] == '9') {
                    d.digits[i] = '0';
                } else {
                    d.digits[i] += 1;
                    break;
                }
            }
        }
        d.trimZeros();
    }

    /// Round to `frac` digits after the decimal point.
    pub fn roundFrac(d: *Dec, frac: i32) void {
        if (d.len == 0) return;
        const keep = d.exp + frac;
        if (keep < 0) {
            d.len = 0;
            d.exp = 0;
            return;
        }
        if (keep == 0) {
            // 0.0d...: rounds to one unit in the last place, or to zero.
            const up = d.digits[0] >= '5';
            d.len = 0;
            if (up) {
                d.digits[0] = '1';
                d.len = 1;
                d.exp = 1 - frac;
            } else d.exp = 0;
            return;
        }
        d.roundAt(@intCast(keep));
    }

    pub fn isZero(d: *const Dec) bool {
        return d.len == 0;
    }

    /// Digits before the point ("0" for none).
    pub fn intDigits(d: *const Dec, buf: []u8) []const u8 {
        if (d.exp <= 0) {
            buf[0] = '0';
            return buf[0..1];
        }
        const n: usize = @intCast(d.exp);
        if (n > buf.len) return buf[0..0];
        for (0..n) |i| buf[i] = if (i < d.len) d.digits[i] else '0';
        return buf[0..n];
    }

    /// Digit `i` after the point ('0' past the end).
    pub fn fracDigit(d: *const Dec, i: usize) u8 {
        const pos = @as(i64, d.exp) * -1;
        // Digit index in `digits` of the i-th fraction digit.
        const k = @as(i64, @intCast(i)) - pos;
        if (k < 0 or k >= d.len) return '0';
        return d.digits[@intCast(k)];
    }

    /// Fraction digits present (without trailing zeros).
    pub fn fracLen(d: *const Dec) usize {
        const n = @as(i64, @intCast(d.len)) - d.exp;
        return if (n > 0) @intCast(n) else 0;
    }

    /// Plain decimal notation, with `min_frac` to `max_frac` fraction digits.
    pub fn write(d: *const Dec, w: *std.Io.Writer, min_frac: usize) !void {
        if (d.neg and d.len > 0) try w.writeByte('-');
        var ib: [400]u8 = undefined;
        const ip = d.intDigits(&ib);
        try w.writeAll(ip);
        const fl = @max(d.fracLen(), min_frac);
        if (fl > 0) {
            try w.writeByte('.');
            for (0..fl) |i| try w.writeByte(d.fracDigit(i));
        }
    }
};

/// A number as text: plain decimal notation with up to 15 significant
/// digits ("0.3", "1234567.89", "-2"); exponent notation beyond 1e21 and
/// below 1e-10. FormCalc's number-to-string conversion.
pub fn numberText(a: Allocator, x: f64) Allocator.Error![]u8 {
    return numberTextW(a, x) catch return error.OutOfMemory;
}

fn numberTextW(a: Allocator, x: f64) ![]u8 {
    if (std.math.isNan(x)) return a.dupe(u8, "NaN");
    if (std.math.isInf(x)) return a.dupe(u8, if (x < 0) "-Infinity" else "Infinity");
    const d = Dec.fromFloat(x, 15);
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    if (d.len > 0 and (d.exp > 21 or d.exp < -9)) {
        if (d.neg) try aw.writer.writeByte('-');
        try aw.writer.writeByte(d.digits[0]);
        if (d.len > 1) {
            try aw.writer.writeByte('.');
            try aw.writer.writeAll(d.digits[1..d.len]);
        }
        try aw.writer.print("e{s}{d}", .{ if (d.exp - 1 >= 0) "+" else "-", @abs(d.exp - 1) });
    } else try d.write(&aw.writer, 0);
    return aw.toOwnedSlice();
}

/// Round half away from zero to `frac` decimal places (on the 15-digit
/// decimal value).
pub fn roundTo(x: f64, frac: i32) f64 {
    if (!std.math.isFinite(x)) return x;
    var d = Dec.fromFloat(x, 15);
    d.roundFrac(frac);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    d.write(&w, 0) catch return x;
    return std.fmt.parseFloat(f64, w.buffered()) catch x;
}

/// A number from text in the canonical form (`-123.45`, `1e3`, leading
/// and trailing blanks allowed); null when it is not one.
pub fn parseNumber(s: []const u8) ?f64 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len == 0 or t.len > 400) return null;
    for (t) |c| switch (c) {
        '0'...'9', '.', '-', '+', 'e', 'E' => {},
        else => return null,
    };
    if (std.mem.indexOfAny(u8, t, "0123456789") == null) return null;
    return std.fmt.parseFloat(f64, t) catch null;
}

// Canonical dates and times

/// YYYY-MM-DD, YYYYMMDD, YYYY-MM, YYYYMM or YYYY (an ISO 8601 date,
/// optionally followed by a time after `T`).
pub fn parseIsoDate(s0: []const u8) ?Date {
    var s = std.mem.trim(u8, s0, " ");
    if (std.mem.indexOfScalar(u8, s, 'T')) |t| s = s[0..t];
    if (s.len < 4) return null;
    const y = digitsVal(s[0..4]) orelse return null;
    var rest = s[4..];
    var m: u32 = 1;
    var d: u32 = 1;
    if (rest.len > 0) {
        const dash = rest[0] == '-';
        if (dash) rest = rest[1..];
        if (rest.len < 2) return null;
        m = digitsVal(rest[0..2]) orelse return null;
        rest = rest[2..];
        if (rest.len > 0) {
            if (dash) {
                if (rest[0] != '-') return null;
                rest = rest[1..];
            }
            if (rest.len != 2) return null;
            d = digitsVal(rest) orelse return null;
        }
    }
    const date: Date = .{ .year = @intCast(y), .month = @intCast(@min(m, 255)), .day = @intCast(@min(d, 255)) };
    return if (validDate(date)) date else null;
}

fn digitsVal(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 9) return null;
    var v: u32 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
    }
    return v;
}

/// HH[:MM[:SS[.FFF]]][Z|+hh[:mm]|-hh[:mm]] or the same without colons,
/// alone or after a date and `T`.
pub fn parseIsoTime(s0: []const u8) ?Time {
    var s = std.mem.trim(u8, s0, " ");
    if (std.mem.indexOfScalar(u8, s, 'T')) |t| s = s[t + 1 ..];
    if (s.len < 2) return null;
    var zone: ?i32 = null;
    var end = s.len;
    for (s, 0..) |c, i| if (c == 'Z' or c == '+' or (c == '-' and i > 0)) {
        end = i;
        break;
    };
    if (end < s.len) {
        const z = s[end..];
        if (z[0] == 'Z') {
            if (z.len != 1) return null;
            zone = 0;
        } else {
            const sign: i32 = if (z[0] == '-') -1 else 1;
            var zs = z[1..];
            if (zs.len < 2) return null;
            const zh = digitsVal(zs[0..2]) orelse return null;
            zs = zs[2..];
            if (zs.len > 0 and zs[0] == ':') zs = zs[1..];
            const zm = if (zs.len == 0) 0 else digitsVal(zs) orelse return null;
            if (zh > 23 or zm > 59) return null;
            zone = sign * @as(i32, @intCast(zh * 60 + zm));
        }
    }
    var t = s[0..end];
    var parts: [3]u32 = .{ 0, 0, 0 };
    var ms: u32 = 0;
    var i: usize = 0;
    while (i < 3 and t.len > 0) : (i += 1) {
        if (i > 0 and t[0] == ':') t = t[1..];
        if (t.len < 2) return null;
        parts[i] = digitsVal(t[0..2]) orelse return null;
        t = t[2..];
        if (i == 2 and t.len > 0 and (t[0] == '.' or t[0] == ',')) {
            const frac = t[1..@min(t.len, 4)];
            ms = digitsVal(frac) orelse return null;
            var n = frac.len;
            while (n < 3) : (n += 1) ms *= 10;
            t = t[1 + frac.len ..];
            if (t.len > 0) return null;
        }
    }
    if (t.len > 0) return null;
    if (parts[0] > 24 or parts[1] > 59 or parts[2] > 59) return null;
    return .{ .ms = (@as(i64, parts[0]) * 3600 + parts[1] * 60 + parts[2]) * 1000 + ms, .zone = zone };
}

// Picture clauses

pub const Category = enum { date, time, datetime, num, text, zero, null_ };

/// One alternative of a picture clause.
const Pattern = struct {
    category: Category,
    body: []const u8,
};

/// Split a picture clause into its alternatives, resolving the locale
/// patterns (`date.short{}`) and inferring the category of a bare
/// pattern from `hint` or its symbols.
fn alternatives(a: Allocator, picture: []const u8, hint: ?Category, loc: *const Locale) ![]Pattern {
    var out: std.ArrayList(Pattern) = .empty;
    var i: usize = 0;
    const p = picture;
    while (i < p.len) {
        // A category word, optional .style and (locale), then {body}.
        var j = i;
        while (j < p.len and (std.ascii.isAlphabetic(p[j]) or p[j] == '.')) j += 1;
        var k = j;
        if (k < p.len and p[k] == '(') {
            k = std.mem.indexOfScalarPos(u8, p, k, ')') orelse p.len;
            if (k < p.len) k += 1;
        }
        if (j > i and k < p.len and p[k] == '{') {
            const word = p[i..j];
            const close = closeBrace(p, k) orelse return error.BadPicture;
            const body = p[k + 1 .. close];
            const dot = std.mem.indexOfScalar(u8, word, '.');
            const cat_word = if (dot) |d| word[0..d] else word;
            const style = if (dot) |d| word[d + 1 ..] else "";
            const cat = categoryOf(cat_word) orelse return error.BadPicture;
            if (style.len > 0) {
                const from_locale = localePattern(loc, cat, style) orelse return error.BadPicture;
                // num.currency has alternatives of its own.
                var it = std.mem.splitScalar(u8, from_locale, '|');
                while (it.next()) |alt| try out.append(a, .{ .category = cat, .body = alt });
            } else try out.append(a, .{ .category = cat, .body = body });
            i = close + 1;
            if (i < p.len and p[i] == '|') i += 1;
            continue;
        }
        // A bare pattern up to the next top-level `|`.
        var e = i;
        var quoted = false;
        while (e < p.len) : (e += 1) {
            if (p[e] == '\'') quoted = !quoted;
            if (!quoted and p[e] == '|') break;
        }
        const body = p[i..e];
        try out.append(a, .{ .category = hint orelse inferCategory(body), .body = body });
        i = if (e < p.len) e + 1 else e;
    }
    if (out.items.len == 0) try out.append(a, .{ .category = hint orelse .text, .body = "" });
    return out.toOwnedSlice(a);
}

fn closeBrace(p: []const u8, open: usize) ?usize {
    var quoted = false;
    var i = open + 1;
    while (i < p.len) : (i += 1) {
        if (p[i] == '\'') quoted = !quoted;
        if (!quoted and p[i] == '}') return i;
    }
    return null;
}

fn categoryOf(w: []const u8) ?Category {
    const map = [_]struct { []const u8, Category }{
        .{ "date", .date }, .{ "time", .time }, .{ "datetime", .datetime }, .{ "num", .num },
        .{ "text", .text }, .{ "zero", .zero }, .{ "null", .null_ },
    };
    for (map) |m| if (std.mem.eql(u8, w, m[0])) return m[1];
    return null;
}

fn localePattern(loc: *const Locale, cat: Category, style: []const u8) ?[]const u8 {
    const styles = [_][]const u8{ "short", "medium", "long", "full" };
    switch (cat) {
        .date, .time => {
            const list = if (cat == .date) loc.date_formats else loc.time_formats;
            if (std.mem.eql(u8, style, "default")) return list[1];
            for (styles, 0..) |s, i| if (std.mem.eql(u8, style, s)) return list[i];
            return null;
        },
        .num => {
            if (std.mem.eql(u8, style, "integer")) return loc.num_integer;
            if (std.mem.eql(u8, style, "decimal")) return loc.num_decimal;
            if (std.mem.eql(u8, style, "currency")) return loc.num_currency;
            if (std.mem.eql(u8, style, "percent")) return loc.num_percent;
            return null;
        },
        else => return null,
    }
}

/// The category of a pattern without one: a date if it has date
/// symbols, a number if it has only numeric symbols (digits in one run),
/// a time if it has time symbols, a date if it has months, else text.
pub fn inferCategory(body: []const u8) Category {
    var date = false;
    var time = false;
    var month = false;
    var num = true;
    var digits = false;
    // Digit symbols must form one run (with grouping and the radix).
    var runs: usize = 0;
    var in_run = false;
    var quoted = false;
    for (body) |c| {
        if (c == '\'') {
            quoted = !quoted;
            in_run = false;
            continue;
        }
        if (quoted) continue;
        switch (c) {
            'Y', 'D', 'J', 'G', 'e', 'w', 'W' => date = true,
            'E' => if (!digits) {
                date = true;
            },
            'H', 'h', 'K', 'k', 'S', 'F' => time = true,
            'M' => month = true,
            else => {},
        }
        const is_digit = c == '9' or c == 'Z' or c == 'z' or c == '8';
        if (is_digit) digits = true;
        if (is_digit or (in_run and (c == ',' or c == '.' or c == 'V' or c == 'v'))) {
            if (!in_run) runs += 1;
            in_run = true;
        } else in_run = c == '.' or c == 'V' or c == 'v';
        if (std.mem.indexOfScalar(u8, "9Zz8,.Vv$Ss+-%()CRcrDBdbE ", c) == null) num = false;
    }
    if (num and digits and runs == 1) return .num;
    if (date) return .date;
    if (time) return .time;
    if (month) return .date;
    return .text;
}

/// A token of a date, time or text pattern: a run of one symbol letter,
/// or literal text.
const Token = struct {
    literal: bool,
    text: []const u8,
};

fn tokenize(a: Allocator, body: []const u8, symbols: []const u8) ![]Token {
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (c == '\'') {
            // 'literal', with '' for a quote.
            var lit: std.ArrayList(u8) = .empty;
            var j = i + 1;
            if (j < body.len and body[j] == '\'') {
                try out.append(a, .{ .literal = true, .text = "'" });
                i = j + 1;
                continue;
            }
            while (j < body.len) : (j += 1) {
                if (body[j] == '\'') {
                    if (j + 1 < body.len and body[j + 1] == '\'') {
                        try lit.append(a, '\'');
                        j += 1;
                        continue;
                    }
                    break;
                }
                try lit.append(a, body[j]);
            }
            try out.append(a, .{ .literal = true, .text = lit.items });
            i = @min(j + 1, body.len);
        } else if (std.mem.indexOfScalar(u8, symbols, c) != null) {
            var j = i;
            while (j < body.len and body[j] == c) j += 1;
            try out.append(a, .{ .literal = false, .text = body[i..j] });
            i = j;
        } else {
            try out.append(a, .{ .literal = true, .text = body[i .. i + 1] });
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

const date_symbols = "DJMEeGYwW";
const time_symbols = "hkHKMSFAZz";
const text_symbols = "AXO09t";

/// What a value is formatted from.
pub const Value = union(enum) {
    /// Canonical text: a date (YYYY-MM-DD), time, number or text.
    text: []const u8,
    number: f64,
};

/// Format `value` with a picture clause; null when it does not fit any
/// alternative (wrong kind of value, too many digits, ...).
pub fn format(a: Allocator, picture: []const u8, value: Value, loc: *const Locale) Allocator.Error!?[]const u8 {
    return formatW(a, picture, value, loc) catch return error.OutOfMemory;
}

fn formatW(a: Allocator, picture: []const u8, value: Value, loc: *const Locale) !?[]const u8 {
    if (picture.len > max_len) return null;
    const alts = alternatives(a, picture, null, loc) catch |err| switch (err) {
        error.BadPicture => return null,
        else => |e| return e,
    };
    const is_null = switch (value) {
        .text => |t| t.len == 0,
        .number => false,
    };
    // null{} and zero{} first, then the others in order.
    for (alts) |alt| {
        if (alt.category == .null_ and is_null) return try literalText(a, alt.body);
        if (alt.category == .zero) {
            const n = numberOf(value) orelse continue;
            if (n == 0) return try literalText(a, alt.body);
        }
    }
    if (is_null) return null;
    for (alts) |alt| {
        const r = switch (alt.category) {
            .date => blk: {
                const d = dateOf(value) orelse break :blk null;
                break :blk try formatDate(a, alt.body, d, loc);
            },
            .time => blk: {
                const t = timeOf(value) orelse break :blk null;
                break :blk try formatTime(a, alt.body, t, loc);
            },
            .datetime => try formatDateTime(a, alt.body, value, loc),
            .num => blk: {
                const n = numberOf(value) orelse break :blk null;
                // A negative number takes the first alternative with a
                // sign symbol, when the picture has one.
                break :blk try formatNum(a, alt.body, n, loc);
            },
            .text => switch (value) {
                .text => |t| try formatText(a, alt.body, t),
                .number => |n| try formatText(a, alt.body, try numberText(a, n)),
            },
            .zero, .null_ => null,
        };
        if (r) |s| {
            if (alt.category == .num and alts.len > 1 and (numberOf(value) orelse 0) < 0 and !hasSign(alt.body) and anySign(alts)) continue;
            return s;
        }
    }
    return null;
}

fn hasSign(body: []const u8) bool {
    return std.mem.indexOfAny(u8, body, "Ss()-") != null or std.mem.indexOf(u8, body, "CR") != null or
        std.mem.indexOf(u8, body, "cr") != null or std.mem.indexOf(u8, body, "DB") != null or std.mem.indexOf(u8, body, "db") != null;
}

fn anySign(alts: []const Pattern) bool {
    for (alts) |alt| if (alt.category == .num and hasSign(alt.body)) return true;
    return false;
}

/// Parse text with a picture clause into its canonical value (a date as
/// YYYY-MM-DD, a time as HH:MM:SS, a number, text); null when it does not
/// match any alternative.
pub fn parse(a: Allocator, picture: []const u8, text: []const u8, loc: *const Locale) Allocator.Error!?[]const u8 {
    return parseW(a, picture, text, loc) catch return error.OutOfMemory;
}

fn parseW(a: Allocator, picture: []const u8, text: []const u8, loc: *const Locale) !?[]const u8 {
    if (picture.len > max_len or text.len > max_len) return null;
    const alts = alternatives(a, picture, null, loc) catch |err| switch (err) {
        error.BadPicture => return null,
        else => |e| return e,
    };
    for (alts) |alt| {
        switch (alt.category) {
            .date => if (try parseDate(a, alt.body, text, loc)) |d| {
                return try std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(d.year)), d.month, d.day });
            },
            .time => if (try parseTime(a, alt.body, text, loc)) |t| return try timeText(a, t),
            .datetime => {},
            .num => if (try parseNum(a, alt.body, text, loc)) |n| return try numberText(a, n),
            .text => if (try parseText(a, alt.body, text)) |s| return s,
            .null_ => if (std.mem.eql(u8, text, try literalText(a, alt.body))) return "",
            .zero => if (std.mem.eql(u8, text, try literalText(a, alt.body))) return "0",
        }
    }
    return null;
}

/// HH:MM:SS (and .FFF when there are milliseconds).
pub fn timeText(a: Allocator, t: Time) Allocator.Error![]u8 {
    const ms: u64 = @intCast(@mod(t.ms, ms_per_day));
    const h = ms / 3_600_000;
    const m = ms / 60_000 % 60;
    const s = ms / 1000 % 60;
    const f = ms % 1000;
    if (f != 0) return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}", .{ h, m, s, f });
    return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}", .{ h, m, s });
}

fn literalText(a: Allocator, body: []const u8) ![]const u8 {
    const toks = try tokenize(a, body, "");
    var out: std.ArrayList(u8) = .empty;
    for (toks) |t| try out.appendSlice(a, t.text);
    return out.items;
}

fn numberOf(v: Value) ?f64 {
    return switch (v) {
        .number => |n| if (std.math.isFinite(n)) n else null,
        .text => |t| parseNumber(t),
    };
}

fn dateOf(v: Value) ?Date {
    return switch (v) {
        .number => |n| if (n >= 1 and n <= max_day) fromDayNumber(@intFromFloat(n)) else null,
        .text => |t| parseIsoDate(t),
    };
}

fn timeOf(v: Value) ?Time {
    return switch (v) {
        .number => |n| if (n >= 1 and std.math.isFinite(n) and n < 1e15) .{ .ms = @mod(@as(i64, @intFromFloat(n)) - 1, ms_per_day) } else null,
        .text => |t| parseIsoTime(t),
    };
}

// Dates

pub fn formatDate(a: Allocator, body: []const u8, d: Date, loc: *const Locale) !?[]const u8 {
    if (!validDate(d)) return null;
    const toks = try tokenize(a, body, date_symbols);
    var out: std.ArrayList(u8) = .empty;
    for (toks) |t| {
        if (t.literal) {
            try out.appendSlice(a, t.text);
            continue;
        }
        const n = t.text.len;
        switch (t.text[0]) {
            'D' => try pad(a, &out, d.day, if (n >= 2) 2 else 1),
            'J' => try pad(a, &out, dayOfYear(d), if (n >= 3) 3 else 1),
            'M' => switch (n) {
                1, 2 => try pad(a, &out, d.month, n),
                3 => try out.appendSlice(a, loc.short_months[d.month - 1]),
                else => try out.appendSlice(a, loc.months[d.month - 1]),
            },
            'E' => switch (n) {
                1, 2 => try pad(a, &out, weekday(d), 1),
                3 => try out.appendSlice(a, loc.short_days[weekday(d) - 1]),
                else => try out.appendSlice(a, loc.days[weekday(d) - 1]),
            },
            'e' => try pad(a, &out, @mod(@as(u32, weekday(d)) + 5, 7) + 1, 1),
            'G' => try out.appendSlice(a, if (d.year > 0) "AD" else "BC"),
            'Y' => if (n <= 2)
                try pad(a, &out, @intCast(@mod(d.year, 100)), 2)
            else
                try pad(a, &out, @intCast(d.year), 4),
            'w' => try pad(a, &out, (d.day + 6 - @as(u32, weekday(d)) + 7) / 7, 1),
            'W' => try pad(a, &out, (dayOfYear(d) + 6) / 7, 2),
            else => try out.appendSlice(a, t.text),
        }
    }
    return out.items;
}

fn pad(a: Allocator, out: *std.ArrayList(u8), v: u32, width: usize) !void {
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
    var i = s.len;
    while (i < width) : (i += 1) try out.append(a, '0');
    try out.appendSlice(a, s);
}

/// Read up to `max` digits (at least `min`) at `s[i.*]`.
fn readNum(s: []const u8, i: *usize, min: usize, max: usize) ?u32 {
    var n: usize = 0;
    var v: u32 = 0;
    while (n < max and i.* + n < s.len and std.ascii.isDigit(s[i.* + n])) : (n += 1) v = v * 10 + (s[i.* + n] - '0');
    if (n < min) return null;
    i.* += n;
    return v;
}

/// Match one of `names` (ignoring case) at `s[i.*]`; its index.
fn readName(s: []const u8, i: *usize, names: []const []const u8) ?usize {
    var best: ?usize = null;
    var best_len: usize = 0;
    for (names, 0..) |name, k| {
        if (name.len > best_len and i.* + name.len <= s.len and std.ascii.eqlIgnoreCase(s[i.* .. i.* + name.len], name)) {
            best = k;
            best_len = name.len;
        }
    }
    if (best != null) i.* += best_len;
    return best;
}

/// Two-digit years: 00-29 are 2000-2029, 30-99 are 1930-1999.
fn century(y: u32) i32 {
    return @intCast(if (y < 30) 2000 + y else 1900 + y);
}

pub fn parseDate(a: Allocator, body: []const u8, s: []const u8, loc: *const Locale) !?Date {
    const toks = try tokenize(a, body, date_symbols);
    var i: usize = 0;
    var y: ?i32 = null;
    var m: ?u32 = null;
    var d: ?u32 = null;
    var doy: ?u32 = null;
    for (toks) |t| {
        if (t.literal) {
            if (!std.mem.startsWith(u8, s[i..], t.text)) return null;
            i += t.text.len;
            continue;
        }
        const n = t.text.len;
        switch (t.text[0]) {
            'D' => d = readNum(s, &i, if (n >= 2) 2 else 1, 2) orelse return null,
            'J' => doy = readNum(s, &i, if (n >= 3) 3 else 1, 3) orelse return null,
            'M' => switch (n) {
                1, 2 => m = readNum(s, &i, n, 2) orelse return null,
                3 => m = @intCast((readName(s, &i, &loc.short_months) orelse return null) + 1),
                else => m = @intCast((readName(s, &i, &loc.months) orelse return null) + 1),
            },
            'E', 'e' => switch (n) {
                1, 2 => _ = readNum(s, &i, 1, 1) orelse return null,
                3 => _ = readName(s, &i, &loc.short_days) orelse return null,
                else => _ = readName(s, &i, &loc.days) orelse return null,
            },
            'G' => _ = readName(s, &i, &.{ "AD", "BC" }) orelse return null,
            'Y' => if (n <= 2) {
                y = century(readNum(s, &i, 2, 2) orelse return null);
            } else {
                y = @intCast(readNum(s, &i, 4, 4) orelse return null);
            },
            'w' => _ = readNum(s, &i, 1, 1) orelse return null,
            'W' => _ = readNum(s, &i, 2, 2) orelse return null,
            else => return null,
        }
    }
    if (i != s.len) return null;
    const year = y orelse return null;
    if (doy) |j| {
        if (j < 1 or j > 366) return null;
        const date = civilFromDays(civilDays(year, 1, 1) + j - 1);
        return if (date.year == year) date else null;
    }
    const date: Date = .{ .year = year, .month = @intCast(@min(m orelse 1, 99)), .day = @intCast(@min(d orelse 1, 99)) };
    return if (validDate(date)) date else null;
}

// Times

pub fn formatTime(a: Allocator, body: []const u8, t: Time, loc: *const Locale) !?[]const u8 {
    const toks = try tokenize(a, body, time_symbols);
    var out: std.ArrayList(u8) = .empty;
    const ms: u32 = @intCast(@mod(t.ms, ms_per_day));
    const h: u32 = ms / 3_600_000;
    const mi: u32 = ms / 60_000 % 60;
    const sec: u32 = ms / 1000 % 60;
    for (toks) |tk| {
        if (tk.literal) {
            try out.appendSlice(a, tk.text);
            continue;
        }
        const n = tk.text.len;
        const w: usize = if (n >= 2) 2 else 1;
        switch (tk.text[0]) {
            'h' => try pad(a, &out, if (h % 12 == 0) 12 else h % 12, w),
            'k' => try pad(a, &out, h % 12, w),
            'H' => try pad(a, &out, h, w),
            'K' => try pad(a, &out, if (h == 0) 24 else h, w),
            'M' => try pad(a, &out, mi, w),
            'S' => try pad(a, &out, sec, w),
            'F' => try pad(a, &out, ms % 1000, 3),
            'A' => try out.appendSlice(a, if (h < 12) loc.am else loc.pm),
            'Z' => {
                const z = t.zone orelse 0;
                if (z == 0) try out.appendSlice(a, "GMT") else try out.print(a, "GMT{c}{d:0>2}:{d:0>2}", .{ @as(u8, if (z < 0) '-' else '+'), @abs(z) / 60, @abs(z) % 60 });
            },
            'z' => {
                const z = t.zone orelse 0;
                if (z == 0) try out.append(a, 'Z') else if (n >= 2)
                    try out.print(a, "{c}{d:0>2}{d:0>2}", .{ @as(u8, if (z < 0) '-' else '+'), @abs(z) / 60, @abs(z) % 60 })
                else
                    try out.print(a, "{c}{d:0>2}:{d:0>2}", .{ @as(u8, if (z < 0) '-' else '+'), @abs(z) / 60, @abs(z) % 60 });
            },
            else => try out.appendSlice(a, tk.text),
        }
    }
    return out.items;
}

pub fn parseTime(a: Allocator, body: []const u8, s: []const u8, loc: *const Locale) Allocator.Error!?Time {
    const toks = try tokenize(a, body, time_symbols);
    var i: usize = 0;
    var h: ?u32 = null;
    var h12 = false;
    var pm: ?bool = null;
    var mi: u32 = 0;
    var sec: u32 = 0;
    var ms: u32 = 0;
    var zone: ?i32 = null;
    for (toks) |tk| {
        if (tk.literal) {
            if (!std.mem.startsWith(u8, s[i..], tk.text)) return null;
            i += tk.text.len;
            continue;
        }
        const n = tk.text.len;
        const min: usize = if (n >= 2) 2 else 1;
        switch (tk.text[0]) {
            'h', 'k' => {
                h = readNum(s, &i, min, 2) orelse return null;
                h12 = true;
                if (tk.text[0] == 'h' and (h.? < 1 or h.? > 12)) return null;
                if (tk.text[0] == 'k' and h.? > 11) return null;
                if (h.? == 12) h = 0;
            },
            'H' => h = readNum(s, &i, min, 2) orelse return null,
            'K' => {
                h = readNum(s, &i, min, 2) orelse return null;
                if (h.? == 24) h = 0;
            },
            'M' => mi = readNum(s, &i, min, 2) orelse return null,
            'S' => sec = readNum(s, &i, min, 2) orelse return null,
            'F' => ms = readNum(s, &i, 3, 3) orelse return null,
            'A' => pm = (readName(s, &i, &.{ loc.am, loc.pm }) orelse return null) == 1,
            'Z', 'z' => {
                if (std.mem.startsWith(u8, s[i..], "GMT")) i += 3;
                if (i < s.len and s[i] == 'Z') {
                    i += 1;
                    zone = 0;
                } else if (i < s.len and (s[i] == '+' or s[i] == '-')) {
                    const neg = s[i] == '-';
                    i += 1;
                    const zh = readNum(s, &i, 2, 2) orelse return null;
                    if (i < s.len and s[i] == ':') i += 1;
                    const zm = readNum(s, &i, 0, 2) orelse 0;
                    const z: i32 = @intCast(zh * 60 + zm);
                    zone = if (neg) -z else z;
                } else zone = 0;
            },
            else => return null,
        }
    }
    if (i != s.len) return null;
    var hour = h orelse 0;
    if (h12) {
        if (pm orelse false) hour += 12;
    } else if (pm) |p| {
        if (p and hour < 12) hour += 12;
    }
    if (hour > 23 or mi > 59 or sec > 59) return null;
    return .{ .ms = (@as(i64, hour) * 3600 + mi * 60 + sec) * 1000 + ms, .zone = zone };
}

/// datetime{date-pattern'T'time-pattern}: the date part before the
/// first `T` literal and the time part after it.
fn formatDateTime(a: Allocator, body: []const u8, value: Value, loc: *const Locale) !?[]const u8 {
    const text = switch (value) {
        .text => |t| t,
        .number => return null,
    };
    const tpos = std.mem.indexOf(u8, body, "T") orelse return null;
    const d = parseIsoDate(text) orelse return null;
    const t = if (std.mem.indexOfScalar(u8, text, 'T') != null) parseIsoTime(text) orelse return null else Time{ .ms = 0 };
    const ds = (try formatDate(a, body[0..tpos], d, loc)) orelse return null;
    const ts = (try formatTime(a, body[tpos + 1 ..], t, loc)) orelse return null;
    return try std.mem.concat(a, u8, &.{ ds, "T", ts });
}

// Numbers

const NumPicture = struct {
    prefix: []const u8 = "",
    /// Integer digit symbols, with ',' for grouping.
    int: []const u8 = "",
    radix: ?u8 = null,
    frac: []const u8 = "",
    suffix: []const u8 = "",
    exponent: bool = false,
};

/// Split a numeric pattern: literals and symbols before the first digit
/// symbol, the digits (with grouping and the radix), what follows.
fn splitNum(a: Allocator, body: []const u8) !?NumPicture {
    var p: NumPicture = .{};
    var prefix: std.ArrayList(u8) = .empty;
    var int: std.ArrayList(u8) = .empty;
    var frac: std.ArrayList(u8) = .empty;
    var suffix: std.ArrayList(u8) = .empty;
    var state: enum { prefix, int, frac, suffix } = .prefix;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        if (c == '\'') {
            // Quoted literal.
            const end = std.mem.indexOfScalarPos(u8, body, i + 1, '\'') orelse body.len;
            const lit = body[i + 1 .. end];
            const dst = if (state == .prefix) &prefix else &suffix;
            if (state == .int or state == .frac) state = .suffix;
            try dst.appendSlice(a, if (lit.len == 0) "'" else lit);
            i = end;
            continue;
        }
        const digit = c == '9' or c == 'Z' or c == 'z' or c == '8';
        switch (state) {
            .prefix => if (digit) {
                state = .int;
                try int.append(a, c);
            } else if (c == '.' or c == 'V' or c == 'v') {
                state = .frac;
                p.radix = c;
            } else try prefix.append(a, c),
            .int => if (digit or c == ',') {
                try int.append(a, c);
            } else if (c == '.' or c == 'V' or c == 'v') {
                state = .frac;
                p.radix = c;
            } else {
                state = .suffix;
                if (c == 'E') p.exponent = true else try suffix.append(a, c);
            },
            .frac => if (digit) {
                try frac.append(a, c);
            } else {
                state = .suffix;
                if (c == 'E') p.exponent = true else try suffix.append(a, c);
            },
            .suffix => if (digit) return null else try suffix.append(a, c),
        }
    }
    p.prefix = prefix.items;
    p.int = int.items;
    p.frac = frac.items;
    p.suffix = suffix.items;
    return p;
}

pub fn formatNum(a: Allocator, body: []const u8, x: f64, loc: *const Locale) !?[]const u8 {
    if (!std.math.isFinite(x)) return null;
    const p = (try splitNum(a, body)) orelse return null;
    var value = x;
    var exp10: i32 = 0;
    if (p.exponent and value != 0) {
        // One significant integer digit per integer slot.
        var slots: i32 = 0;
        for (p.int) |c| if (c != ',') {
            slots += 1;
        };
        exp10 = @as(i32, @intFromFloat(@floor(std.math.log10(@abs(value))))) - @max(slots, 1) + 1;
        value /= std.math.pow(f64, 10, @floatFromInt(exp10));
    }
    var d = Dec.fromFloat(value, 15);
    d.roundFrac(@intCast(p.frac.len));
    const neg = d.neg and !d.isZero();
    var ib: [400]u8 = undefined;
    const idigits = blk: {
        const s = d.intDigits(&ib);
        break :blk if (std.mem.eql(u8, s, "0")) "" else s;
    };
    var slots: usize = 0;
    for (p.int) |c| if (c != ',') {
        slots += 1;
    };
    if (idigits.len > slots) return null;

    var out: std.ArrayList(u8) = .empty;
    const sign_in_prefix = std.mem.indexOfAny(u8, p.prefix, "Ss-(") != null;
    const sign_anywhere = sign_in_prefix or hasSign(p.suffix);
    if (neg and !sign_anywhere) try out.append(a, '-');
    try writeAffix(a, &out, p.prefix, neg, loc);

    // Integer part, right to left.
    var rev: std.ArrayList(u8) = .empty;
    var di: usize = idigits.len;
    var k: usize = p.int.len;
    while (k > 0) {
        k -= 1;
        const c = p.int[k];
        if (c == ',') {
            // A separator only between digits that are shown.
            var more = di > 0;
            if (!more) for (p.int[0..k]) |l| if (l == '9') {
                more = true;
            };
            if (more) try rev.append(a, loc.grouping);
            continue;
        }
        if (di > 0) {
            di -= 1;
            try rev.append(a, idigits[di]);
        } else switch (c) {
            '9' => try rev.append(a, '0'),
            'Z' => try rev.append(a, ' '),
            else => {},
        }
    }
    std.mem.reverse(u8, rev.items);
    try out.appendSlice(a, rev.items);

    if (p.radix) |r| {
        // Trailing zeros of z and 8 slots are dropped, of Z slots blanked;
        // the radix shows when something follows it.
        var shown: usize = 0;
        for (p.frac, 0..) |c, i| if (c == '9' or d.fracDigit(i) != '0') {
            shown = i + 1;
        };
        var any = shown > 0;
        for (p.frac[shown..]) |c| if (c == 'Z') {
            any = true;
        };
        if (any and r != 'v') try out.append(a, loc.radix);
        for (p.frac, 0..) |c, i| {
            if (i < shown) {
                try out.append(a, d.fracDigit(i));
            } else if (c == 'Z') try out.append(a, ' ');
        }
    }
    if (p.exponent) try out.print(a, "E{s}{d}", .{ if (exp10 < 0) "-" else "+", @abs(exp10) });
    try writeAffix(a, &out, p.suffix, neg, loc);
    return out.items;
}

fn writeAffix(a: Allocator, out: *std.ArrayList(u8), s: []const u8, neg: bool, loc: *const Locale) !void {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        const two = if (i + 1 < s.len) s[i .. i + 2] else "";
        if (std.mem.eql(u8, two, "CR") or std.mem.eql(u8, two, "cr") or std.mem.eql(u8, two, "DB") or std.mem.eql(u8, two, "db")) {
            try out.appendSlice(a, if (neg) two else "  ");
            i += 1;
            continue;
        }
        switch (c) {
            '$' => try out.appendSlice(a, loc.currency),
            'S' => try out.append(a, if (neg) '-' else ' '),
            's' => if (neg) try out.append(a, '-'),
            '-' => if (neg) try out.append(a, '-'),
            '+' => try out.append(a, if (neg) '-' else '+'),
            '(' => try out.append(a, if (neg) '(' else ' '),
            ')' => try out.append(a, if (neg) ')' else ' '),
            else => try out.append(a, c),
        }
    }
}

pub fn parseNum(a: Allocator, body: []const u8, s0: []const u8, loc: *const Locale) !?f64 {
    const p = (try splitNum(a, body)) orelse return null;
    var neg = false;
    var s = (try matchAffix(a, s0, p.prefix, true, &neg, loc)) orelse return null;
    s = (try matchAffix(a, s, p.suffix, false, &neg, loc)) orelse return null;
    if (p.exponent) return null;
    s = std.mem.trim(u8, s, " ");
    // Without sign symbols, a leading minus.
    if (!hasSign(p.prefix) and !hasSign(p.suffix) and s.len > 0 and s[0] == '-') {
        neg = true;
        s = s[1..];
    }
    var int_n: usize = 0;
    var frac_n: usize = 0;
    var buf: std.ArrayList(u8) = .empty;
    if (neg) try buf.append(a, '-');
    var i: usize = 0;
    const grouped = std.mem.indexOfScalar(u8, p.int, ',') != null;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (std.ascii.isDigit(c)) {
            try buf.append(a, c);
            int_n += 1;
        } else if (!(grouped and c == loc.grouping and int_n > 0)) break;
    }
    if (i < s.len and s[i] == loc.radix and p.radix != null and p.radix != 'v') {
        i += 1;
        try buf.append(a, '.');
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
            try buf.append(a, s[i]);
            frac_n += 1;
        }
    }
    if (i != s.len or int_n + frac_n == 0) return null;
    var int_slots: usize = 0;
    for (p.int) |c| if (c != ',') {
        int_slots += 1;
    };
    if (p.radix == 'v') {
        // Implied radix: the last frac.len digits are the fraction.
        if (int_n > int_slots + p.frac.len or int_n < p.frac.len) return null;
        try buf.insert(a, buf.items.len - p.frac.len, '.');
    } else if (int_n > int_slots or frac_n > p.frac.len) return null;
    return std.fmt.parseFloat(f64, buf.items) catch null;
}

fn isCrDb(t: []const u8) bool {
    for ([_][]const u8{ "CR", "cr", "DB", "db" }) |x| if (std.mem.eql(u8, t, x)) return true;
    return false;
}

/// The symbols of a numeric prefix or suffix: CR and DB pairs, single
/// characters.
fn affixTokens(a: Allocator, affix: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < affix.len) {
        if (i + 1 < affix.len and isCrDb(affix[i .. i + 2])) {
            try out.append(a, affix[i .. i + 2]);
            i += 2;
            continue;
        }
        const n = @min(affix.len - i, std.unicode.utf8ByteSequenceLength(affix[i]) catch 1);
        try out.append(a, affix[i .. i + n]);
        i += n;
    }
    return out.toOwnedSlice(a);
}

/// Match the symbols of a prefix (at the start of `s`) or suffix (at its
/// end); the rest of `s`, or null. Sign symbols are optional.
fn matchAffix(a: Allocator, s: []const u8, affix: []const u8, front: bool, neg: *bool, loc: *const Locale) !?[]const u8 {
    const toks = try affixTokens(a, affix);
    var rest = s;
    for (0..toks.len) |k| {
        const t = if (front) toks[k] else toks[toks.len - 1 - k];
        var neg_form: ?[]const u8 = null;
        var forms: []const []const u8 = &.{t};
        if (isCrDb(t)) {
            neg_form = t;
            forms = &.{ "  ", "" };
        } else if (t.len == 1) switch (t[0]) {
            '$' => forms = &.{loc.currency},
            'S' => {
                neg_form = "-";
                forms = &.{ " ", "+", "" };
            },
            's', '-' => {
                neg_form = "-";
                forms = &.{""};
            },
            '+' => {
                neg_form = "-";
                forms = &.{ "+", "" };
            },
            '(' => {
                neg_form = "(";
                forms = &.{ " ", "" };
            },
            ')' => {
                neg_form = ")";
                forms = &.{ " ", "" };
            },
            ' ' => forms = &.{ " ", "" },
            else => {},
        };
        if (neg_form) |nf| if (affixAt(rest, nf, front)) {
            rest = cutAffix(rest, nf.len, front);
            neg.* = true;
            continue;
        };
        var ok = false;
        for (forms) |f| if (affixAt(rest, f, front)) {
            rest = cutAffix(rest, f.len, front);
            ok = true;
            break;
        };
        if (!ok) return null;
    }
    return rest;
}

fn affixAt(s: []const u8, x: []const u8, front: bool) bool {
    return if (front) std.mem.startsWith(u8, s, x) else std.mem.endsWith(u8, s, x);
}

fn cutAffix(s: []const u8, n: usize, front: bool) []const u8 {
    return if (front) s[n..] else s[0 .. s.len - n];
}

// Text

pub fn formatText(a: Allocator, body: []const u8, s: []const u8) !?[]const u8 {
    const toks = try tokenize(a, body, "");
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var quoted_seen = false;
    for (toks) |t| {
        if (t.text.len != 1 or t.literal and isQuotedLiteral(body, t)) {
            try out.appendSlice(a, t.text);
            quoted_seen = true;
            continue;
        }
        const c = t.text[0];
        switch (c) {
            'A', 'X', 'O', '0', '9' => {
                if (i >= s.len) return null;
                const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
                const ch = s[i..@min(s.len, i + n)];
                const ok = switch (c) {
                    'A' => n > 1 or std.ascii.isAlphabetic(ch[0]),
                    '9' => std.ascii.isDigit(ch[0]),
                    'O', '0' => n > 1 or std.ascii.isAlphanumeric(ch[0]),
                    else => true,
                };
                if (!ok) return null;
                try out.appendSlice(a, ch);
                i += ch.len;
            },
            't' => try out.append(a, '\t'),
            else => try out.append(a, c),
        }
    }
    if (i != s.len) return null;
    return out.items;
}

fn isQuotedLiteral(body: []const u8, t: Token) bool {
    // Tokens from a quoted literal are slices of a fresh buffer, never of
    // the body itself.
    const b = @intFromPtr(body.ptr);
    const p = @intFromPtr(t.text.ptr);
    return p < b or p >= b + body.len;
}

pub fn parseText(a: Allocator, body: []const u8, s: []const u8) !?[]const u8 {
    const toks = try tokenize(a, body, "");
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    for (toks) |t| {
        if (t.text.len != 1 or isQuotedLiteral(body, t)) {
            if (!std.mem.startsWith(u8, s[i..], t.text)) return null;
            i += t.text.len;
            continue;
        }
        const c = t.text[0];
        switch (c) {
            'A', 'X', 'O', '0', '9' => {
                if (i >= s.len) return null;
                const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
                const ch = s[i..@min(s.len, i + n)];
                const ok = switch (c) {
                    'A' => n > 1 or std.ascii.isAlphabetic(ch[0]),
                    '9' => std.ascii.isDigit(ch[0]),
                    'O', '0' => n > 1 or std.ascii.isAlphanumeric(ch[0]),
                    else => true,
                };
                if (!ok) return null;
                try out.appendSlice(a, ch);
                i += ch.len;
            },
            't' => {
                if (i >= s.len or s[i] != '\t') return null;
                i += 1;
            },
            else => {
                if (i >= s.len or s[i] != c) return null;
                i += 1;
            },
        }
    }
    if (i != s.len) return null;
    return out.items;
}

// Tests

const testing = std.testing;

test "day numbers" {
    try testing.expectEqual(@as(i64, 1), dayNumber(.{ .year = 1900, .month = 1, .day = 1 }));
    try testing.expectEqual(@as(i64, 35138), dayNumber(.{ .year = 1996, .month = 3, .day = 15 }));
    try testing.expectEqual(@as(i64, 731), dayNumber(.{ .year = 1902, .month = 1, .day = 1 }));
    const d = fromDayNumber(35139);
    try testing.expectEqual(Date{ .year = 1996, .month = 3, .day = 16 }, d);
    try testing.expectEqual(@as(u8, 2), weekday(.{ .year = 1900, .month = 1, .day = 1 }));
    try testing.expectEqual(@as(u8, 1), weekday(.{ .year = 2024, .month = 9, .day = 1 }));
}

test "date pictures" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("Sep 1, 2002", (try format(a, "MMM D, YYYY", .{ .text = "20020901" }, &en_us)).?);
    try testing.expectEqualStrings("Sunday, September 01, 2002", (try format(a, "date{EEEE, MMMM DD, YYYY}", .{ .text = "2002-09-01" }, &en_us)).?);
    try testing.expectEqualStrings("01/01/1900", (try format(a, "DD/MM/YYYY", .{ .number = 1 }, &en_us)).?);
    try testing.expectEqualStrings("3/15/96", (try format(a, "date.short{}", .{ .text = "1996-03-15" }, &en_us)).?);
    try testing.expectEqualStrings("on 15 Mar 1996", (try format(a, "'on' D MMM YYYY", .{ .text = "1996-03-15" }, &en_us)).?);
    try testing.expectEqualStrings("2002-09-01", (try parse(a, "MMM D, YYYY", "Sep 1, 2002", &en_us)).?);
    try testing.expectEqualStrings("1996-03-15", (try parse(a, "MM/DD/YY", "03/15/96", &en_us)).?);
    try testing.expectEqual(@as(?[]const u8, null), try parse(a, "MM/DD/YY", "13/15/96", &en_us));
    try testing.expectEqual(@as(?[]const u8, null), try parse(a, "YYYY-MM-DD", "2023-02-29", &en_us));
    try testing.expectEqualStrings("2000-02-29", (try parse(a, "date{YYYY-MM-DD}|date{MM/DD/YYYY}", "02/29/2000", &en_us)).?);
    try testing.expectEqual(@as(?[]const u8, null), try format(a, "MMM D, YYYY", .{ .text = "not a date" }, &en_us));
}

test "time pictures" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("1:13:13 PM", (try format(a, "time{h:MM:SS A}", .{ .text = "13:13:13" }, &en_us)).?);
    try testing.expectEqualStrings("18:13:13 GMT", (try format(a, "time{HH:MM:SS Z}", .{ .number = 65593001 }, &en_us)).?);
    try testing.expectEqualStrings("13:13:13", (try parse(a, "time{h:MM:SS A}", "1:13:13 PM", &en_us)).?);
    try testing.expectEqualStrings("00:00:00", (try parse(a, "time{HH:MM:SS}", "00:00:00", &en_us)).?);
}

test "numeric pictures" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, f64, ?[]const u8 }{
        .{ "$9,999,999.99", 1234567.89, "$1,234,567.89" },
        .{ "$z,zzz,zz9.99", 5, "$5.00" },
        .{ "zzz9.99", 12.345, "12.35" },
        .{ "999", 5, "005" },
        .{ "ZZ9", 5, "  5" },
        .{ "999", 1234, null },
        .{ "z,zz9.99", -1234.5, "-1,234.50" },
        .{ "s9.99", -1.5, "-1.50" },
        .{ "(z9.99)", -1.5, "(1.50)" },
        .{ "z9.99CR", -1.5, "1.50CR" },
        .{ "z9.99CR", 1.5, "1.50  " },
        .{ "num{z,zz9.zz}", 1234.5, "1,234.5" },
        .{ "num{z,zz9.zz}", 1234, "1,234" },
        .{ "99V99", 12.34, "12.34" },
        .{ "99v99", 12.34, "1234" },
        .{ "num.integer{}", 1234567, "1,234,567" },
        .{ "num.currency{}", -12, "($12.00)" },
        .{ "num.percent{}", 45, "45%" },
        .{ "9.99E", 12345, "1.23E+4" },
        .{ "zero{'none'}|num{9.99}", 0, "none" },
    };
    for (cases) |c| {
        const got = try format(a, c[0], .{ .number = c[1] }, &en_us);
        if (c[2]) |want| {
            testing.expectEqualStrings(want, got orelse "<null>") catch |err| {
                std.debug.print("picture {s} value {d}\n", .{ c[0], c[1] });
                return err;
            };
        } else try testing.expectEqual(@as(?[]const u8, null), got);
    }
    try testing.expectEqualStrings("1234567.89", (try parse(a, "$9,999,999.99", "$1,234,567.89", &en_us)).?);
    try testing.expectEqualStrings("-1234.5", (try parse(a, "z,zz9.99", "-1,234.50", &en_us)).?);
    try testing.expectEqualStrings("-1.5", (try parse(a, "(z9.99)", "(1.50)", &en_us)).?);
    try testing.expectEqualStrings("12.34", (try parse(a, "99v99", "1234", &en_us)).?);
    try testing.expectEqual(@as(?[]const u8, null), try parse(a, "999", "12a", &en_us));
    try testing.expectEqual(@as(?[]const u8, null), try parse(a, "99", "123", &en_us));
}

test "text pictures" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("123-45-6789", (try format(a, "text{999-99-9999}", .{ .text = "123456789" }, &en_us)).?);
    try testing.expectEqual(@as(?[]const u8, null), try format(a, "text{999-99-9999}", .{ .text = "12345" }, &en_us));
    try testing.expectEqual(@as(?[]const u8, null), try format(a, "text{999}", .{ .text = "12a" }, &en_us));
    try testing.expectEqualStrings("A1B 2C3", (try format(a, "text{A9A 9A9}", .{ .text = "A1B2C3" }, &en_us)).?);
    try testing.expectEqualStrings("123456789", (try parse(a, "text{999-99-9999}", "123-45-6789", &en_us)).?);
    try testing.expectEqualStrings("N/A", (try format(a, "null{'N/A'}|text{X}", .{ .text = "" }, &en_us)).?);
}

test "numbers as text and rounding" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("0.3", try numberText(a, 0.1 + 0.2));
    try testing.expectEqualStrings("59.97", try numberText(a, 3 * 19.99));
    try testing.expectEqualStrings("-2", try numberText(a, -2));
    try testing.expectEqualStrings("1234567.89", try numberText(a, 1234567.89));
    try testing.expectEqualStrings("0.0001", try numberText(a, 0.0001));
    try testing.expectEqualStrings("1e+25", try numberText(a, 1e25));
    try testing.expectEqualStrings("0", try numberText(a, 0));
    try testing.expectEqual(@as(f64, 1.01), roundTo(1.005, 2));
    try testing.expectEqual(@as(f64, 12.3898), roundTo(12.389764537, 4));
    try testing.expectEqual(@as(f64, 6.67), roundTo(20.0 / 3.0, 2));
    try testing.expectEqual(@as(f64, -3), roundTo(-2.5, 0));
    try testing.expectEqual(@as(f64, 1000), roundTo(999.96, 1));
    try testing.expectEqual(@as(f64, 0), roundTo(0.004, 2));
    try testing.expectEqual(@as(f64, 0.01), roundTo(0.005, 2));
    try testing.expectEqual(@as(?f64, 12.5), parseNumber(" 12.5 "));
    try testing.expectEqual(@as(?f64, null), parseNumber("12a"));
}

test "iso dates and times" {
    try testing.expectEqual(Date{ .year = 1996, .month = 3, .day = 15 }, parseIsoDate("19960315T20:20:20").?);
    try testing.expectEqual(Date{ .year = 1900, .month = 1, .day = 1 }, parseIsoDate("1900").?);
    try testing.expectEqual(Date{ .year = 2000, .month = 2, .day = 1 }, parseIsoDate("20000201").?);
    try testing.expectEqual(@as(?Date, null), parseIsoDate("2000-13-01"));
    try testing.expectEqual(@as(i64, 47593000), parseIsoTime("13:13:13").?.ms);
    try testing.expectEqual(@as(i64, 0), parseIsoTime("00:00:00Z").?.ms);
    try testing.expectEqual(@as(?i32, 60), parseIsoTime("19111111T131313+01").?.zone);
    try testing.expectEqual(@as(i64, 46800000), parseIsoTime("13").?.ms);
}
