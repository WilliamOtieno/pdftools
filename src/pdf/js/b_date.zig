//! Date and Date.prototype. Local time is UTC: scripts see no time
//! zone (a sandboxed run must not depend on where it runs).

const std = @import("std");
const Allocator = std.mem.Allocator;
const picture = @import("../picture.zig");
const num = @import("num.zig");
const I = @import("interp.zig");
const B = @import("builtins.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Err = I.Err;
const method = B.method;

pub const ms_per_day: f64 = 86_400_000;

pub const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
pub const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

pub const Fields = struct {
    year: i32,
    /// 0 to 11.
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    ms: u16,
    /// 0 (Sunday) to 6.
    weekday: u8,
};

pub fn fields(t: f64) Fields {
    const days = @floor(t / ms_per_day);
    const tod: i64 = @intFromFloat(t - days * ms_per_day);
    const di: i64 = @intFromFloat(days);
    const d = picture.civilFromDays(di);
    return .{
        .year = d.year,
        .month = d.month - 1,
        .day = d.day,
        .hour = @intCast(@divFloor(tod, 3_600_000)),
        .minute = @intCast(@mod(@divFloor(tod, 60_000), 60)),
        .second = @intCast(@mod(@divFloor(tod, 1000), 60)),
        .ms = @intCast(@mod(tod, 1000)),
        .weekday = @intCast(@mod(di + 4, 7)),
    };
}

pub fn makeTime(h: f64, m: f64, s: f64, ms: f64) f64 {
    for ([_]f64{ h, m, s, ms }) |x| if (!std.math.isFinite(x)) return std.math.nan(f64);
    return @trunc(h) * 3_600_000 + @trunc(m) * 60_000 + @trunc(s) * 1000 + @trunc(ms);
}

pub fn makeDay(y: f64, m: f64, d: f64) f64 {
    for ([_]f64{ y, m, d }) |x| if (!std.math.isFinite(x)) return std.math.nan(f64);
    const ym = @trunc(y) + @floor(@trunc(m) / 12);
    if (@abs(ym) > 400_000) return std.math.nan(f64);
    const mn: u8 = @intFromFloat(@mod(@trunc(m), 12));
    const days = picture.civilDays(@intFromFloat(ym), mn + 1, 1);
    return @as(f64, @floatFromInt(days)) + @trunc(d) - 1;
}

pub fn makeDate(day: f64, time: f64) f64 {
    if (!std.math.isFinite(day) or !std.math.isFinite(time)) return std.math.nan(f64);
    return day * ms_per_day + time;
}

pub fn timeClip(t: f64) f64 {
    if (!std.math.isFinite(t) or @abs(t) > 8.64e15) return std.math.nan(f64);
    return @trunc(t) + 0;
}

pub fn newDate(it: *Interp, t: f64) Err!*Object {
    const o = try it.newObject(try it.intrinsic(.date_proto));
    o.class = .date;
    o.data = .{ .date = t };
    return o;
}

pub const statics = [_]Native{
    B.protoRef(.date_proto),
    method("now", now, 0),
    method("parse", parse, 1),
    method("UTC", utc, 7),
};

fn now(it: *Interp, _: *const Call) Err!Value {
    return Value.num(@floatFromInt(it.host.now()));
}

fn parse(it: *Interp, c: *const Call) Err!Value {
    const s = try it.toString(c.arg(0));
    try it.chargeBytes(s.len);
    return Value.num(parseDate(s));
}

fn fromParts(it: *Interp, args: []const Value) Err!f64 {
    var v = [_]f64{ std.math.nan(f64), 0, 1, 0, 0, 0, 0 };
    for (args[0..@min(args.len, 7)], 0..) |x, i| v[i] = try it.toNumber(x);
    if (std.math.isFinite(v[0])) {
        const y = @trunc(v[0]);
        if (y >= 0 and y <= 99) v[0] = 1900 + y;
    }
    return timeClip(makeDate(makeDay(v[0], v[1], v[2]), makeTime(v[3], v[4], v[5], v[6])));
}

fn utc(it: *Interp, c: *const Call) Err!Value {
    return Value.num(try fromParts(it, c.args));
}

pub fn construct(it: *Interp, c: *const Call) Err!Value {
    if (c.new_target == null) return Value.str(try dateString(it.a, @floatFromInt(it.host.now()), .full));
    var t: f64 = undefined;
    if (c.args.len == 0) {
        t = @floatFromInt(it.host.now());
    } else if (c.args.len == 1) {
        const x = c.args[0];
        if (x == .object and x.object.class == .date) {
            t = x.object.data.date;
        } else {
            const p = try it.toPrimitive(x, .default);
            t = if (p == .string) blk: {
                try it.chargeBytes(p.string.len);
                break :blk parseDate(p.string);
            } else timeClip(try it.toNumber(p));
        }
    } else t = try fromParts(it, c.args);
    const o = try newDate(it, t);
    o.proto = try it.protoFromCtor(c.new_target.?, .date_proto);
    return .{ .object = o };
}

/// Date.parse: ISO 8601 (as toISOString writes) and the common US forms
/// ("3/5/2024", "March 5, 2024 13:04", "Tue Mar 05 2024 13:04:05 GMT+0000").
pub fn parseDate(s0: []const u8) f64 {
    const s = std.mem.trim(u8, s0, " \t\r\n");
    if (parseIsoDate(s)) |t| return t;
    if (s.len > 0 and (std.ascii.isDigit(s[0]) or s[0] == '+' or s[0] == '-') and std.mem.indexOfScalar(u8, s, '/') == null and looksIso(s)) return std.math.nan(f64);
    return parseLooseDate(s);
}

/// Text that starts like ISO 8601 (`2024-`, `+002024-`): when it is not
/// valid ISO it is not a date.
fn looksIso(s: []const u8) bool {
    var i: usize = 0;
    if (s[0] == '+' or s[0] == '-') i = 1;
    var n: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) n += 1;
    return n >= 4 and (i == s.len or s[i] == '-' or s[i] == 'T');
}

fn digitsAt(s: []const u8, i: usize, n: usize) ?u32 {
    if (i + n > s.len) return null;
    var v: u32 = 0;
    for (s[i .. i + n]) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
        v = v * 10 + (ch - '0');
    }
    return v;
}

fn daysInMonth(y: f64, m: u32) u32 {
    return switch (m) {
        2 => blk: {
            const yi: i64 = @intFromFloat(y);
            const leap = @mod(yi, 4) == 0 and (@mod(yi, 100) != 0 or @mod(yi, 400) == 0);
            break :blk if (leap) 29 else 28;
        },
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

fn parseIsoDate(s: []const u8) ?f64 {
    var i: usize = 0;
    var year: f64 = 0;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        const v = digitsAt(s, 1, 6) orelse return null;
        if (s[0] == '-' and v == 0) return null;
        year = @floatFromInt(v);
        if (s[0] == '-') year = -year;
        i = 7;
    } else {
        year = @floatFromInt(digitsAt(s, 0, 4) orelse return null);
        i = 4;
    }
    var month: u32 = 1;
    var day: u32 = 1;
    if (i < s.len and s[i] == '-') {
        month = digitsAt(s, i + 1, 2) orelse return null;
        i += 3;
        if (i < s.len and s[i] == '-') {
            day = digitsAt(s, i + 1, 2) orelse return null;
            i += 3;
        }
    }
    if (month < 1 or month > 12 or day < 1 or day > daysInMonth(year, month)) return null;
    var h: u32 = 0;
    var m: u32 = 0;
    var sec: u32 = 0;
    var ms: f64 = 0;
    var offset: f64 = 0;
    if (i < s.len and s[i] == 'T') {
        h = digitsAt(s, i + 1, 2) orelse return null;
        if (i + 3 >= s.len or s[i + 3] != ':') return null;
        m = digitsAt(s, i + 4, 2) orelse return null;
        i += 6;
        if (i < s.len and s[i] == ':') {
            sec = digitsAt(s, i + 1, 2) orelse return null;
            i += 3;
            if (i < s.len and s[i] == '.') {
                i += 1;
                var scale: f64 = 100;
                const start = i;
                while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
                    ms += @as(f64, @floatFromInt(s[i] - '0')) * scale;
                    scale /= 10;
                }
                if (i == start) return null;
                ms = @trunc(ms);
            }
        }
        if (h > 24 or m > 59 or sec > 59) return null;
        if (h == 24 and (m != 0 or sec != 0 or ms != 0)) return null;
        if (i < s.len and s[i] == 'Z') {
            i += 1;
        } else if (i < s.len and (s[i] == '+' or s[i] == '-')) {
            const sign: f64 = if (s[i] == '-') -1 else 1;
            const oh = digitsAt(s, i + 1, 2) orelse return null;
            if (i + 3 >= s.len or s[i + 3] != ':') return null;
            const om = digitsAt(s, i + 4, 2) orelse return null;
            if (oh > 23 or om > 59) return null;
            offset = sign * @as(f64, @floatFromInt(oh * 60 + om)) * 60_000;
            i += 6;
        }
    }
    if (i != s.len) return null;
    return timeClip(makeDate(makeDay(year, @floatFromInt(month - 1), @floatFromInt(day)), makeTime(@floatFromInt(h), @floatFromInt(m), @floatFromInt(sec), ms)) - offset);
}

pub fn monthName(s: []const u8) ?struct { usize, usize } {
    for (month_names, 0..) |m, i| {
        if (s.len >= m.len and std.ascii.eqlIgnoreCase(s[0..m.len], m)) return .{ i, m.len };
    }
    for (month_names, 0..) |m, i| {
        if (s.len >= 3 and std.ascii.eqlIgnoreCase(s[0..3], m[0..3])) return .{ i, 3 };
    }
    return null;
}

fn parseLooseDate(s: []const u8) f64 {
    const nan = std.math.nan(f64);
    var month: ?f64 = null;
    var day: ?f64 = null;
    var year: ?f64 = null;
    var h: f64 = 0;
    var m: f64 = 0;
    var sec: f64 = 0;
    var pm: ?bool = null;
    var offset: f64 = 0;
    var nums: [3]f64 = undefined;
    var nnums: usize = 0;
    var plain: [2]f64 = undefined;
    var nplain: usize = 0;
    var neg_year = false;
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (std.ascii.isAlphabetic(ch)) {
            const start = i;
            while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
            const w = s[start..i];
            if (std.ascii.eqlIgnoreCase(w, "am") or std.ascii.eqlIgnoreCase(w, "pm")) {
                pm = (w[0] | 0x20) == 'p';
            } else if (std.ascii.eqlIgnoreCase(w, "gmt") or std.ascii.eqlIgnoreCase(w, "utc") or std.ascii.eqlIgnoreCase(w, "z")) {
                if (i < s.len and (s[i] == '+' or s[i] == '-')) {
                    const sign: f64 = if (s[i] == '-') -1 else 1;
                    const v = digitsAt(s, i + 1, 4) orelse return nan;
                    offset = sign * @as(f64, @floatFromInt((v / 100) * 60 + v % 100)) * 60_000;
                    i += 5;
                }
            } else if (w.len >= 3) {
                if (monthName(w)) |mn| {
                    if (mn[1] == w.len or w.len == 3 or std.ascii.eqlIgnoreCase(w, month_names[mn[0]])) month = @floatFromInt(mn[0]);
                } else {
                    var weekday = false;
                    for (day_names) |dn| if (std.ascii.eqlIgnoreCase(w, dn) or std.ascii.eqlIgnoreCase(w, dn[0..3])) {
                        weekday = true;
                    };
                    if (!weekday) return nan;
                }
            } else return nan;
        } else if (std.ascii.isDigit(ch)) {
            const start = i;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            if (i - start > 6) return nan;
            const v: f64 = @floatFromInt(std.fmt.parseInt(u32, s[start..i], 10) catch return nan);
            if (i < s.len and s[i] == ':') {
                h = v;
                const mm = digitsAt(s, i + 1, 2) orelse return nan;
                m = @floatFromInt(mm);
                i += 3;
                if (i < s.len and s[i] == ':') {
                    sec = @floatFromInt(digitsAt(s, i + 1, 2) orelse return nan);
                    i += 3;
                }
            } else if (i < s.len and s[i] == '/') {
                if (nnums != 0) return nan;
                nums[0] = v;
                nnums = 1;
                i += 1;
                while (nnums < 3) {
                    const st = i;
                    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
                    if (i == st or i - st > 6) return nan;
                    nums[nnums] = @floatFromInt(std.fmt.parseInt(u32, s[st..i], 10) catch return nan);
                    nnums += 1;
                    if (i < s.len and s[i] == '/') {
                        i += 1;
                    } else break;
                }
                if (nnums != 3) return nan;
                month = nums[0] - 1;
                day = nums[1];
                year = nums[2];
            } else {
                // Day and year next to a month name, in either order.
                if (nplain == plain.len or nnums != 0) return nan;
                plain[nplain] = if (neg_year) -v else v;
                nplain += 1;
                neg_year = false;
            }
        } else if (ch == '-' and i + 1 < s.len and std.ascii.isDigit(s[i + 1]) and month != null and nplain == 1) {
            neg_year = true;
            i += 1;
        } else if (ch == ' ' or ch == ',' or ch == '-' or ch == '.' or ch == '(' or ch == ')') {
            i += 1;
        } else if (ch == '+') {
            const v = digitsAt(s, i + 1, 4) orelse return nan;
            offset = @as(f64, @floatFromInt((v / 100) * 60 + v % 100)) * 60_000;
            i += 5;
        } else return nan;
    }
    if (nplain > 0) {
        if (nnums != 0 or nplain != 2) return nan;
        if (plain[0] > 31 or plain[0] < 0) {
            year = plain[0];
            day = plain[1];
        } else {
            day = plain[0];
            year = plain[1];
        }
    }
    const y = year orelse return nan;
    const mo = month orelse return nan;
    const d = day orelse return nan;
    if (pm) |p| {
        if (p and h < 12) h += 12;
        if (!p and h == 12) h = 0;
    }
    const yy = if (y >= 0 and y < 50) 2000 + y else if (y >= 0 and y < 100) 1900 + y else y;
    return timeClip(makeDate(makeDay(yy, mo, d), makeTime(h, m, sec, 0)) - offset);
}

pub const Style = enum { full, date, time, iso, utc, locale_date, locale_time, locale };

fn yearText(a: Allocator, y: i64) ![]const u8 {
    if (y < 0) return std.fmt.allocPrint(a, "-{d:0>4}", .{@as(u64, @intCast(-y))});
    return std.fmt.allocPrint(a, "{d:0>4}", .{@as(u64, @intCast(y))});
}

pub fn dateString(a: Allocator, t: f64, style: Style) ![]const u8 {
    if (std.math.isNan(t)) return "Invalid Date";
    const f = fields(t);
    const mon = month_names[f.month][0..3];
    const wd = day_names[f.weekday][0..3];
    const y: i64 = f.year;
    const h12 = if (f.hour % 12 == 0) 12 else f.hour % 12;
    const ampm = if (f.hour < 12) "AM" else "PM";
    const yt = try yearText(a, y);
    return switch (style) {
        .full => std.fmt.allocPrint(a, "{s} {s} {d:0>2} {s} {d:0>2}:{d:0>2}:{d:0>2} GMT+0000", .{ wd, mon, f.day, yt, f.hour, f.minute, f.second }),
        .date => std.fmt.allocPrint(a, "{s} {s} {d:0>2} {s}", .{ wd, mon, f.day, yt }),
        .time => std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2} GMT+0000", .{ f.hour, f.minute, f.second }),
        .iso => if (y >= 0 and y <= 9999)
            std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{ @as(u64, @intCast(y)), f.month + 1, f.day, f.hour, f.minute, f.second, f.ms })
        else
            std.fmt.allocPrint(a, "{s}{d:0>6}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{ if (y < 0) "-" else "+", @abs(y), f.month + 1, f.day, f.hour, f.minute, f.second, f.ms }),
        .utc => std.fmt.allocPrint(a, "{s}, {d:0>2} {s} {s} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{ wd, f.day, mon, yt, f.hour, f.minute, f.second }),
        .locale_date => std.fmt.allocPrint(a, "{d}/{d}/{d}", .{ f.month + 1, f.day, y }),
        .locale_time => std.fmt.allocPrint(a, "{d}:{d:0>2}:{d:0>2} {s}", .{ h12, f.minute, f.second, ampm }),
        .locale => std.fmt.allocPrint(a, "{d}/{d}/{d}, {d}:{d:0>2}:{d:0>2} {s}", .{ f.month + 1, f.day, y, h12, f.minute, f.second, ampm }),
    };
}

pub fn thisDate(it: *Interp, c: *const Call) Err!*Object {
    if (c.this == .object and c.this.object.class == .date) return c.this.object;
    return it.throwError(.type_error, "this is not a Date object", .{});
}

const Field = enum { year, month, day, hour, minute, second, ms, weekday, time, tz, year1900 };

fn getter(comptime field: Field) I.NativeFn {
    return struct {
        fn f(it: *Interp, c: *const Call) Err!Value {
            const t = (try thisDate(it, c)).data.date;
            if (std.math.isNan(t)) return Value.num(t);
            if (field == .time) return Value.num(t);
            if (field == .tz) return Value.num(0);
            const x = fields(t);
            return Value.num(switch (field) {
                .year => @floatFromInt(x.year),
                .year1900 => @as(f64, @floatFromInt(x.year)) - 1900,
                .month => @floatFromInt(x.month),
                .day => @floatFromInt(x.day),
                .hour => @floatFromInt(x.hour),
                .minute => @floatFromInt(x.minute),
                .second => @floatFromInt(x.second),
                .ms => @floatFromInt(x.ms),
                .weekday => @floatFromInt(x.weekday),
                else => unreachable,
            });
        }
    }.f;
}

/// setFullYear, setMonth ...: the arguments replace fields from `first`
/// on (at most `max` of them).
fn setter(comptime first: usize, comptime max: usize) I.NativeFn {
    return struct {
        fn f(it: *Interp, c: *const Call) Err!Value {
            const o = try thisDate(it, c);
            var t = o.data.date;
            const n = @max(1, @min(c.args.len, max));
            var args: [4]f64 = undefined;
            for (0..n) |i| args[i] = try it.toNumber(c.arg(i));
            if (std.math.isNan(t)) {
                if (first != 0) return Value.num(t);
                t = 0;
            }
            const x = fields(t);
            var v = [_]f64{
                @floatFromInt(x.year),   @floatFromInt(x.month),  @floatFromInt(x.day), @floatFromInt(x.hour),
                @floatFromInt(x.minute), @floatFromInt(x.second), @floatFromInt(x.ms),
            };
            for (0..n) |i| v[first + i] = args[i];
            const r = timeClip(makeDate(makeDay(v[0], v[1], v[2]), makeTime(v[3], v[4], v[5], v[6])));
            o.data = .{ .date = r };
            return Value.num(r);
        }
    }.f;
}

fn setTime(it: *Interp, c: *const Call) Err!Value {
    const o = try thisDate(it, c);
    const t = timeClip(try it.toNumber(c.arg(0)));
    o.data = .{ .date = t };
    return Value.num(t);
}

fn setYear(it: *Interp, c: *const Call) Err!Value {
    const o = try thisDate(it, c);
    var t = o.data.date;
    if (std.math.isNan(t)) t = 0;
    const y = try it.toNumber(c.arg(0));
    if (std.math.isNan(y)) {
        o.data = .{ .date = std.math.nan(f64) };
        return Value.num(std.math.nan(f64));
    }
    var yi = num.toInteger(y);
    if (yi >= 0 and yi <= 99) yi += 1900;
    const x = fields(t);
    const r = timeClip(makeDate(makeDay(yi, @floatFromInt(x.month), @floatFromInt(x.day)), makeTime(@floatFromInt(x.hour), @floatFromInt(x.minute), @floatFromInt(x.second), @floatFromInt(x.ms))));
    o.data = .{ .date = r };
    return Value.num(r);
}

fn formatter(comptime style: Style) I.NativeFn {
    return struct {
        fn f(it: *Interp, c: *const Call) Err!Value {
            const t = (try thisDate(it, c)).data.date;
            if (style == .iso and std.math.isNan(t)) return it.throwError(.range_error, "invalid time value", .{});
            return Value.str(try dateString(it.a, t, style));
        }
    }.f;
}

fn toJSON(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const tv = try it.toPrimitive(.{ .object = o }, .number);
    if (tv == .number and !std.math.isFinite(tv.number)) return .null;
    const f = try it.get(o, .{ .str = "toISOString" });
    if (!f.isCallable()) return it.throwError(.type_error, "toISOString is not a function", .{});
    return it.call(f, .{ .object = o }, &.{});
}

pub const proto = [_]Native{
    .{ .name = I.WellKnown.toPrimitive.key(), .fname = I.WellKnown.toPrimitive.fname(), .f = toPrimitive, .len = 1, .attrs = .{ .configurable = true } },
    B.ctorRef(.Date),
    method("toString", formatter(.full), 0),
    method("toDateString", formatter(.date), 0),
    method("toTimeString", formatter(.time), 0),
    method("toLocaleString", formatter(.locale), 0),
    method("toLocaleDateString", formatter(.locale_date), 0),
    method("toLocaleTimeString", formatter(.locale_time), 0),
    method("valueOf", getter(.time), 0),
    method("getTime", getter(.time), 0),
    method("getFullYear", getter(.year), 0),
    method("getUTCFullYear", getter(.year), 0),
    method("getMonth", getter(.month), 0),
    method("getUTCMonth", getter(.month), 0),
    method("getDate", getter(.day), 0),
    method("getUTCDate", getter(.day), 0),
    method("getDay", getter(.weekday), 0),
    method("getUTCDay", getter(.weekday), 0),
    method("getHours", getter(.hour), 0),
    method("getUTCHours", getter(.hour), 0),
    method("getMinutes", getter(.minute), 0),
    method("getUTCMinutes", getter(.minute), 0),
    method("getSeconds", getter(.second), 0),
    method("getUTCSeconds", getter(.second), 0),
    method("getMilliseconds", getter(.ms), 0),
    method("getUTCMilliseconds", getter(.ms), 0),
    method("getTimezoneOffset", getter(.tz), 0),
    method("setTime", setTime, 1),
    method("setMilliseconds", setter(6, 1), 1),
    method("setUTCMilliseconds", setter(6, 1), 1),
    method("setSeconds", setter(5, 2), 2),
    method("setUTCSeconds", setter(5, 2), 2),
    method("setMinutes", setter(4, 3), 3),
    method("setUTCMinutes", setter(4, 3), 3),
    method("setHours", setter(3, 4), 4),
    method("setUTCHours", setter(3, 4), 4),
    method("setDate", setter(2, 1), 1),
    method("setUTCDate", setter(2, 1), 1),
    method("setMonth", setter(1, 2), 2),
    method("setUTCMonth", setter(1, 2), 2),
    method("setFullYear", setter(0, 3), 3),
    method("setUTCFullYear", setter(0, 3), 3),
    method("toUTCString", formatter(.utc), 0),
    method("toISOString", formatter(.iso), 0),
    method("toJSON", toJSON, 1),
    method("getYear", getter(.year1900), 0),
    method("setYear", setYear, 1),
    .{ .name = "toGMTString", .value = struct {
        fn f(it: *Interp) Err!Value {
            const p = try it.intrinsic(.date_proto);
            const q = p.props.find("toUTCString") orelse return .undefined;
            return q.value;
        }
    }.f },
};

/// Date.prototype[@@toPrimitive](hint): strings first but for "number".
fn toPrimitive(it: *Interp, c: *const Call) Err!Value {
    if (c.this != .object) return it.throwError(.type_error, "Date.prototype[Symbol.toPrimitive] called on a non-object", .{});
    const h = c.arg(0);
    if (h == .string) {
        if (std.mem.eql(u8, h.string, "string") or std.mem.eql(u8, h.string, "default")) return it.ordinaryToPrimitive(c.this.object, .string);
        if (std.mem.eql(u8, h.string, "number")) return it.ordinaryToPrimitive(c.this.object, .number);
    }
    return it.throwError(.type_error, "invalid hint", .{});
}
