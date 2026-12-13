//! The Acrobat objects form scripts use: util (printd, printx, printf,
//! scand), console and app, and the item() of host lists.

const std = @import("std");
const Allocator = std.mem.Allocator;
const picture = @import("../picture.zig");
const num = @import("num.zig");
const ustr = @import("str.zig");
const I = @import("interp.zig");
const B = @import("builtins.zig");
const D = @import("b_date.zig");

const Interp = I.Interp;
const Value = I.Value;
const Native = I.Native;
const Call = I.Call;
const Err = I.Err;
const method = B.method;

fn nop(_: *Interp, _: *const Call) Err!Value {
    return .undefined;
}

pub const console = [_]Native{
    method("println", consolePrintln, 1),
    method("log", consolePrintln, 1),
    method("show", nop, 0),
    method("hide", nop, 0),
    method("clear", nop, 0),
};

fn consolePrintln(it: *Interp, c: *const Call) Err!Value {
    var out: std.ArrayList(u8) = .empty;
    for (c.args, 0..) |x, i| {
        if (i > 0) try out.append(it.a, ' ');
        try out.appendSlice(it.a, try it.toString(x));
    }
    it.host.note(try ustr.toUtf8(it.a, out.items));
    return .undefined;
}

pub const app = [_]Native{
    method("alert", appAlert, 1),
    method("beep", nop, 0),
    .{ .name = "viewerType", .attrs = I.Attrs.all, .value = struct {
        fn f(_: *Interp) Err!Value {
            return Value.str("Exchange-Pro");
        }
    }.f },
    .{ .name = "viewerVersion", .attrs = I.Attrs.all, .value = struct {
        fn f(_: *Interp) Err!Value {
            return Value.num(11);
        }
    }.f },
};

/// app.alert(cMsg) or app.alert({cMsg: ...}): a note; returns 1 (OK).
fn appAlert(it: *Interp, c: *const Call) Err!Value {
    var v = c.arg(0);
    if (v == .object and v.object.class == .object) v = try it.get(v.object, .{ .str = "cMsg" });
    it.host.note(try ustr.toUtf8(it.a, if (v == .undefined) "" else try it.toString(v)));
    return Value.num(1);
}

pub const list = [_]Native{
    method("item", listItem, 1),
    // As an array's.
    .{ .name = I.WellKnown.iterator.key(), .value = struct {
        fn f(it: *Interp) Err!Value {
            return it.get(try it.intrinsic(.array_proto), I.Key.of("values"));
        }
    }.f },
};

fn listItem(it: *Interp, c: *const Call) Err!Value {
    if (c.this != .object or c.this.object.class != .list) return it.throwError(.type_error, "item called on a non-list", .{});
    const refs = c.this.object.data.list;
    const x = try it.toInteger(c.arg(0));
    if (!(x >= 0) or x >= @as(f64, @floatFromInt(refs.len))) return .null;
    return .{ .object = try it.wrap(refs[@intFromFloat(x)]) };
}

pub const util = [_]Native{
    method("printd", utilPrintd, 2),
    method("printx", utilPrintx, 2),
    method("printf", utilPrintf, 1),
    method("scand", utilScand, 2),
};

/// util.printd: format a date with an Acrobat date format (or an XFA
/// picture clause when the third argument is true).
fn utilPrintd(it: *Interp, c: *const Call) Err!Value {
    const dv = c.arg(1);
    if (dv != .object or dv.object.class != .date) return it.throwError(.type_error, "util.printd needs a Date", .{});
    const t = dv.object.data.date;
    if (std.math.isNan(t)) return Value.str("Invalid Date");
    const f = D.fields(t);
    if (c.arg(0) == .number) {
        const fmt: []const u8 = switch (@as(i64, @intFromFloat(std.math.clamp(@trunc(c.arg(0).number), 0, 3)))) {
            0 => "D:yyyymmddHHMMss",
            1 => "yyyy.mm.dd HH:MM:ss",
            else => "yyyy/mm/dd HH:MM:ss",
        };
        return Value.str(try printDate(it.a, fmt, f));
    }
    const fmt = try it.toString(c.arg(0));
    if (Interp.toBoolean(c.arg(2))) {
        const iso = try std.fmt.allocPrint(it.a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{ @as(u32, @intCast(std.math.clamp(f.year, 0, 9999))), f.month + 1, f.day, f.hour, f.minute, f.second });
        const r = try picture.format(it.a, try ustr.toUtf8(it.a, fmt), .{ .text = iso }, picture.locale(null));
        return Value.str(try ustr.fromUtf8(it.a, r orelse ""));
    }
    return Value.str(try printDate(it.a, fmt, f));
}

const date_tokens = [_][]const u8{ "mmmm", "mmm", "mm", "m", "dddd", "ddd", "dd", "d", "yyyy", "yy", "HH", "H", "hh", "h", "MM", "M", "ss", "s", "tt", "t" };

fn printDate(a: Allocator, fmt: []const u8, f: D.Fields) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < fmt.len) {
        if (fmt[i] == '\\' and i + 1 < fmt.len) {
            try out.append(a, fmt[i + 1]);
            i += 2;
            continue;
        }
        for (date_tokens) |tok| if (std.mem.startsWith(u8, fmt[i..], tok)) {
            const h12 = if (f.hour % 12 == 0) 12 else f.hour % 12;
            const year: i64 = f.year;
            if (std.mem.eql(u8, tok, "mmmm")) {
                try out.appendSlice(a, D.month_names[f.month]);
            } else if (std.mem.eql(u8, tok, "mmm")) {
                try out.appendSlice(a, D.month_names[f.month][0..3]);
            } else if (std.mem.eql(u8, tok, "mm")) {
                try out.print(a, "{d:0>2}", .{f.month + 1});
            } else if (std.mem.eql(u8, tok, "m")) {
                try out.print(a, "{d}", .{f.month + 1});
            } else if (std.mem.eql(u8, tok, "dddd")) {
                try out.appendSlice(a, D.day_names[f.weekday]);
            } else if (std.mem.eql(u8, tok, "ddd")) {
                try out.appendSlice(a, D.day_names[f.weekday][0..3]);
            } else if (std.mem.eql(u8, tok, "dd")) {
                try out.print(a, "{d:0>2}", .{f.day});
            } else if (std.mem.eql(u8, tok, "d")) {
                try out.print(a, "{d}", .{f.day});
            } else if (std.mem.eql(u8, tok, "yyyy")) {
                try out.print(a, "{d:0>4}", .{@as(u64, @intCast(@max(year, 0)))});
            } else if (std.mem.eql(u8, tok, "yy")) {
                try out.print(a, "{d:0>2}", .{@as(u64, @intCast(@mod(year, 100)))});
            } else if (std.mem.eql(u8, tok, "HH")) {
                try out.print(a, "{d:0>2}", .{f.hour});
            } else if (std.mem.eql(u8, tok, "H")) {
                try out.print(a, "{d}", .{f.hour});
            } else if (std.mem.eql(u8, tok, "hh")) {
                try out.print(a, "{d:0>2}", .{h12});
            } else if (std.mem.eql(u8, tok, "h")) {
                try out.print(a, "{d}", .{h12});
            } else if (std.mem.eql(u8, tok, "MM")) {
                try out.print(a, "{d:0>2}", .{f.minute});
            } else if (std.mem.eql(u8, tok, "M")) {
                try out.print(a, "{d}", .{f.minute});
            } else if (std.mem.eql(u8, tok, "ss")) {
                try out.print(a, "{d:0>2}", .{f.second});
            } else if (std.mem.eql(u8, tok, "s")) {
                try out.print(a, "{d}", .{f.second});
            } else if (std.mem.eql(u8, tok, "tt")) {
                try out.appendSlice(a, if (f.hour < 12) "am" else "pm");
            } else if (std.mem.eql(u8, tok, "t")) {
                try out.appendSlice(a, if (f.hour < 12) "a" else "p");
            }
            i += tok.len;
            continue :outer;
        };
        try out.append(a, fmt[i]);
        i += 1;
    }
    return out.items;
}

/// util.scand: read a date written in an Acrobat date format; null when
/// it does not fit.
fn utilScand(it: *Interp, c: *const Call) Err!Value {
    const fmt = try it.toString(c.arg(0));
    const s = try it.toString(c.arg(1));
    const now = D.fields(@floatFromInt(it.host.now()));
    var year: i64 = now.year;
    var month: i64 = now.month;
    var day: i64 = now.day;
    var hour: i64 = 0;
    var minute: i64 = 0;
    var second: i64 = 0;
    var pm: ?bool = null;
    var i: usize = 0;
    var j: usize = 0;
    outer: while (i < fmt.len) {
        if (fmt[i] == '\\' and i + 1 < fmt.len) {
            if (j >= s.len or s[j] != fmt[i + 1]) return .null;
            i += 2;
            j += 1;
            continue;
        }
        for (date_tokens) |tok| if (std.mem.startsWith(u8, fmt[i..], tok)) {
            i += tok.len;
            if (std.mem.eql(u8, tok, "mmmm") or std.mem.eql(u8, tok, "mmm")) {
                const m = D.monthName(s[j..]) orelse return .null;
                month = @intCast(m[0]);
                j += m[1];
            } else if (std.mem.eql(u8, tok, "dddd") or std.mem.eql(u8, tok, "ddd")) {
                while (j < s.len and std.ascii.isAlphabetic(s[j])) j += 1;
            } else if (std.mem.eql(u8, tok, "tt") or std.mem.eql(u8, tok, "t")) {
                if (j >= s.len) return .null;
                pm = (s[j] | 0x20) == 'p';
                j += 1;
                if (j < s.len and (s[j] | 0x20) == 'm') j += 1;
            } else {
                const max: usize = if (std.mem.eql(u8, tok, "yyyy")) 4 else 2;
                const start = j;
                while (j < s.len and j - start < max and std.ascii.isDigit(s[j])) j += 1;
                if (j == start) return .null;
                const v = std.fmt.parseInt(i64, s[start..j], 10) catch return .null;
                switch (tok[0]) {
                    'm' => month = v - 1,
                    'd' => day = v,
                    'y' => year = if (tok.len == 2) (if (v < 50) 2000 + v else 1900 + v) else v,
                    'H', 'h' => hour = v,
                    'M' => minute = v,
                    's' => second = v,
                    else => {},
                }
            }
            continue :outer;
        };
        if (j >= s.len or s[j] != fmt[i]) return .null;
        i += 1;
        j += 1;
    }
    if (pm) |p| {
        if (p and hour < 12) hour += 12;
        if (!p and hour == 12) hour = 0;
    }
    if (month < 0 or month > 11 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59) return .null;
    const t = D.makeDate(D.makeDay(@floatFromInt(year), @floatFromInt(month), @floatFromInt(day)), D.makeTime(@floatFromInt(hour), @floatFromInt(minute), @floatFromInt(second), 0));
    return .{ .object = try D.newDate(it, D.timeClip(t)) };
}

/// util.printx: format text with a mask (`9` digit, `A` letter, `X`
/// letter or digit, `?` any character, `*` the rest, `<`/`>`/`=` case).
fn utilPrintx(it: *Interp, c: *const Call) Err!Value {
    const fmt = try it.toString(c.arg(0));
    const src = try it.toString(c.arg(1));
    var out: std.ArrayList(u8) = .empty;
    var j: usize = 0;
    var case: enum { keep, lower, upper } = .keep;
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        const ch = fmt[i];
        switch (ch) {
            '\\' => {
                i += 1;
                if (i < fmt.len) try out.append(it.a, fmt[i]);
            },
            '<' => case = .lower,
            '>' => case = .upper,
            '=' => case = .keep,
            '?', 'X', 'A', '9' => {
                while (j < src.len) {
                    const s = src[j];
                    const ok = switch (ch) {
                        '?' => true,
                        'X' => std.ascii.isAlphanumeric(s),
                        'A' => std.ascii.isAlphabetic(s),
                        else => std.ascii.isDigit(s),
                    };
                    j += 1;
                    if (ok) {
                        try out.append(it.a, switch (case) {
                            .keep => s,
                            .lower => std.ascii.toLower(s),
                            .upper => std.ascii.toUpper(s),
                        });
                        break;
                    }
                }
            },
            '*' => {
                for (src[@min(j, src.len)..]) |s| try out.append(it.a, switch (case) {
                    .keep => s,
                    .lower => std.ascii.toLower(s),
                    .upper => std.ascii.toUpper(s),
                });
                j = src.len;
            },
            else => try out.append(it.a, ch),
        }
    }
    return Value.str(ustr.fit(u8, it.a, &out));
}

/// util.printf: `%[,sep][flags][width][.precision](d|f|s|x)`.
fn utilPrintf(it: *Interp, c: *const Call) Err!Value {
    const fmt = try it.toString(c.arg(0));
    var out: std.ArrayList(u8) = .empty;
    var argi: usize = 1;
    var i: usize = 0;
    while (i < fmt.len) {
        const ch = fmt[i];
        if (ch != '%') {
            try out.append(it.a, ch);
            i += 1;
            continue;
        }
        i += 1;
        if (i < fmt.len and fmt[i] == '%') {
            try out.append(it.a, '%');
            i += 1;
            continue;
        }
        var sep: u8 = 1;
        if (i + 1 < fmt.len and fmt[i] == ',' and fmt[i + 1] >= '0' and fmt[i + 1] <= '4') {
            sep = fmt[i + 1] - '0';
            i += 2;
        }
        var plus = false;
        var space = false;
        var zero = false;
        var left = false;
        var alt = false;
        while (i < fmt.len) : (i += 1) switch (fmt[i]) {
            '+' => plus = true,
            ' ' => space = true,
            '0' => zero = true,
            '-' => left = true,
            '#' => alt = true,
            else => break,
        };
        var width: usize = 0;
        while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) width = @min(width * 10 + (fmt[i] - '0'), 1000);
        var prec: ?usize = null;
        if (i < fmt.len and fmt[i] == '.') {
            i += 1;
            var p: usize = 0;
            while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) p = @min(p * 10 + (fmt[i] - '0'), 20);
            prec = p;
        }
        if (i >= fmt.len) break;
        const conv = fmt[i];
        i += 1;
        const v = if (argi < c.args.len) c.args[argi] else Value.undefined;
        argi += 1;
        var body: []const u8 = "";
        var numeric = true;
        switch (conv) {
            'd', 'f' => {
                var x = try it.toNumber(v);
                if (std.math.isNan(x)) x = 0;
                const digits: u5 = if (conv == 'd') 0 else @intCast(prec orelse 6);
                if (conv == 'd') x = @trunc(x);
                var s = try num.toFixedExact(it.a, @abs(x), digits);
                if (alt and digits == 0 and conv == 'f') s = try std.mem.concat(it.a, u8, &.{ s, "." });
                const seps = [_][2]u8{ .{ ',', '.' }, .{ 0, '.' }, .{ '.', ',' }, .{ 0, ',' }, .{ '\'', '.' } };
                s = try num.groupThousands(it.a, s, seps[sep][0], seps[sep][1]);
                const sign: []const u8 = if (x < 0) "-" else if (plus) "+" else if (space) " " else "";
                body = try std.mem.concat(it.a, u8, &.{ sign, s });
            },
            'x' => {
                const x = try it.toNumber(v);
                body = try std.fmt.allocPrint(it.a, "{x}", .{num.uint32(x)});
            },
            's' => {
                numeric = false;
                body = try it.toString(v);
                if (prec) |p| body = body[0..@min(body.len, p)];
            },
            else => {
                numeric = false;
                body = fmt[i - 1 .. i];
            },
        }
        if (body.len < width) {
            const pad = width - body.len;
            if (left) {
                try out.appendSlice(it.a, body);
                try out.appendNTimes(it.a, ' ', pad);
            } else if (zero and numeric) {
                var b = body;
                if (b.len > 0 and (b[0] == '-' or b[0] == '+' or b[0] == ' ')) {
                    try out.append(it.a, b[0]);
                    b = b[1..];
                }
                try out.appendNTimes(it.a, '0', pad);
                try out.appendSlice(it.a, b);
            } else {
                try out.appendNTimes(it.a, ' ', pad);
                try out.appendSlice(it.a, body);
            }
        } else try out.appendSlice(it.a, body);
        try it.checkString(out.items.len);
    }
    return Value.str(ustr.fit(u8, it.a, &out));
}

// Date (local time is UTC: scripts see no time zone)
