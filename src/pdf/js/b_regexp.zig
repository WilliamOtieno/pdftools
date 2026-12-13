//! RegExp and RegExp.prototype, and the matching String.prototype
//! methods build on (match, replace, search, split).

const std = @import("std");
const ast = @import("ast.zig");
const num = @import("num.zig");
const regex = @import("regex.zig");
const ustr = @import("str.zig");
const I = @import("interp.zig");
const B = @import("builtins.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Key = I.Key;
const Err = I.Err;
const Attrs = I.Attrs;
const method = B.method;

pub const statics = [_]Native{
    B.protoRef(.regexp_proto),
};

pub const proto = [_]Native{
    B.ctorRef(.RegExp),
    method("exec", exec, 1),
    method("test", testFn, 1),
    method("toString", toString, 0),
    .{ .name = "source", .get = getSource, .attrs = .{ .configurable = true } },
    .{ .name = "flags", .get = getFlags, .attrs = .{ .configurable = true } },
    .{ .name = "global", .get = flagGetter('g'), .attrs = .{ .configurable = true } },
    .{ .name = "ignoreCase", .get = flagGetter('i'), .attrs = .{ .configurable = true } },
    .{ .name = "multiline", .get = flagGetter('m'), .attrs = .{ .configurable = true } },
    .{ .name = "dotAll", .get = flagGetter('s'), .attrs = .{ .configurable = true } },
    .{ .name = "sticky", .get = flagGetter('y'), .attrs = .{ .configurable = true } },
    .{ .name = "unicode", .get = flagGetter('u'), .attrs = .{ .configurable = true } },
};

fn newRegExp(it: *Interp, re: *const regex.Regex, source: []const u8, flags: []const u8) Err!*Object {
    const o = try it.newObject(try it.intrinsic(.regexp_proto));
    o.class = .regexp;
    o.data = .{ .regexp = .{ .re = re, .source = source, .flags = flags } };
    _ = try o.props.add(it.a, .{ .key = "lastIndex", .value = Value.num(0), .attrs = .{ .writable = true } });
    return o;
}

pub fn fromLiteral(it: *Interp, lit: *const ast.RegexLit) Err!*Object {
    return newRegExp(it, lit.re, lit.pattern, lit.flags);
}

pub fn create(it: *Interp, pattern: []const u8, flags: []const u8) Err!*Object {
    var msg: []const u8 = "";
    const re = (try regex.compile(it.a, pattern, flags, &msg)) orelse
        return it.throwError(.syntax_error, "invalid regular expression /{s}/{s}: {s}", .{ pattern[0..@min(pattern.len, 60)], flags, msg });
    return newRegExp(it, re, pattern, flags);
}

pub fn construct(it: *Interp, c: *const Call) Err!Value {
    const pattern = c.arg(0);
    const flags = c.arg(1);
    if (pattern == .object and pattern.object.class == .regexp) {
        const r = pattern.object.data.regexp;
        if (c.new_target == null and flags == .undefined) {
            const ctor = try it.get(pattern.object, .{ .str = "constructor" });
            if (ctor == .object and ctor.object == try it.intrinsic(.RegExp)) return pattern;
        }
        const f = if (flags == .undefined) r.flags else try it.toString(flags);
        return .{ .object = try create(it, r.source, f) };
    }
    const p = if (pattern == .undefined) "" else try it.toString(pattern);
    const f = if (flags == .undefined) "" else try it.toString(flags);
    return .{ .object = try create(it, p, f) };
}

fn thisRegExp(it: *Interp, c: *const Call) Err!*Object {
    if (c.this == .object and c.this.object.class == .regexp) return c.this.object;
    return it.throwError(.type_error, "not a RegExp", .{});
}

/// The source as a literal shows it: `/` and line terminators escaped.
fn escapedSource(it: *Interp, s: []const u8) Err![]const u8 {
    if (s.len == 0) return "(?:)";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var in_class = false;
    while (i < s.len) {
        const u, const n = ustr.unitAt(s, i);
        switch (u) {
            '\\' => {
                try out.appendSlice(it.a, s[i .. i + n]);
                i += n;
                if (i < s.len) {
                    const v, const m = ustr.unitAt(s, i);
                    switch (v) {
                        '\n' => try out.appendSlice(it.a, "n"),
                        '\r' => try out.appendSlice(it.a, "r"),
                        0x2028 => try out.appendSlice(it.a, "u2028"),
                        0x2029 => try out.appendSlice(it.a, "u2029"),
                        else => try out.appendSlice(it.a, s[i .. i + m]),
                    }
                    i += m;
                }
                continue;
            },
            '/' => try out.appendSlice(it.a, if (in_class) "/" else "\\/"),
            '[' => {
                in_class = true;
                try out.append(it.a, '[');
            },
            ']' => {
                in_class = false;
                try out.append(it.a, ']');
            },
            '\n' => try out.appendSlice(it.a, "\\n"),
            '\r' => try out.appendSlice(it.a, "\\r"),
            0x2028 => try out.appendSlice(it.a, "\\u2028"),
            0x2029 => try out.appendSlice(it.a, "\\u2029"),
            else => try out.appendSlice(it.a, s[i .. i + n]),
        }
        i += n;
    }
    return out.items;
}

fn getSource(it: *Interp, c: *const Call) Err!Value {
    if (c.this == .object) {
        const o = c.this.object;
        if (o.class == .regexp) return Value.str(try escapedSource(it, o.data.regexp.source));
        if (o == try it.intrinsic(.regexp_proto)) return Value.str("(?:)");
    }
    return it.throwError(.type_error, "RegExp.prototype.source getter called on a non-RegExp", .{});
}

fn canonicalFlags(it: *Interp, flags: []const u8) Err![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ("gimsuy") |f| if (std.mem.indexOfScalar(u8, flags, f) != null) try out.append(it.a, f);
    return out.items;
}

fn getFlags(it: *Interp, c: *const Call) Err!Value {
    if (c.this != .object) return it.throwError(.type_error, "RegExp.prototype.flags getter called on a non-object", .{});
    var out: std.ArrayList(u8) = .empty;
    const names = [_]struct { u8, []const u8 }{ .{ 'g', "global" }, .{ 'i', "ignoreCase" }, .{ 'm', "multiline" }, .{ 's', "dotAll" }, .{ 'u', "unicode" }, .{ 'y', "sticky" } };
    for (names) |n| if (Interp.toBoolean(try it.get(c.this.object, .{ .str = n[1] }))) try out.append(it.a, n[0]);
    return Value.str(ustr.fit(u8, it.a, &out));
}

fn flagGetter(comptime flag: u8) I.NativeFn {
    return struct {
        fn f(it: *Interp, c: *const Call) Err!Value {
            if (c.this == .object) {
                const o = c.this.object;
                if (o.class == .regexp) return Value.bool_(std.mem.indexOfScalar(u8, o.data.regexp.flags, flag) != null);
                if (o == try it.intrinsic(.regexp_proto)) return .undefined;
            }
            return it.throwError(.type_error, "RegExp flag getter called on a non-RegExp", .{});
        }
    }.f;
}

fn toString(it: *Interp, c: *const Call) Err!Value {
    if (c.this != .object) return it.throwError(.type_error, "RegExp.prototype.toString called on a non-object", .{});
    const src = try it.toString(try it.get(c.this.object, .{ .str = "source" }));
    const flags = try it.toString(try it.get(c.this.object, .{ .str = "flags" }));
    return Value.str(try std.mem.concat(it.a, u8, &.{ "/", src, "/", flags }));
}

/// A string being matched: its code units, and where each starts in the
/// CESU-8 text (null when ASCII).
pub const Subject = struct {
    s: []const u8,
    units: []const u16,
    offs: ?[]const u32,

    pub fn init(it: *Interp, s: []const u8) Err!Subject {
        const units = try ustr.toUnits(it.a, s);
        try it.step(units.len / 64 + 1);
        if (units.len == s.len) return .{ .s = s, .units = units, .offs = null };
        const offs = try it.a.alloc(u32, units.len + 1);
        var i: usize = 0;
        var k: usize = 0;
        while (i < s.len) : (k += 1) {
            offs[k] = @intCast(i);
            _, const n = ustr.unitAt(s, i);
            i += n;
        }
        offs[k] = @intCast(s.len);
        return .{ .s = s, .units = units, .offs = offs };
    }

    pub fn sub(self: Subject, from: usize, to: usize) []const u8 {
        if (self.offs) |o| return self.s[o[from]..o[to]];
        return self.s[from..to];
    }
};

/// RegExpBuiltinExec: the match array or null, minding lastIndex.
pub fn execOn(it: *Interp, ro: *Object, subj: Subject) Err!Value {
    const r = ro.data.regexp;
    const re = r.re;
    const li = try it.toInteger(try it.get(ro, .{ .str = "lastIndex" }));
    const global = re.flags.global or re.flags.sticky;
    var start: f64 = if (global) li else 0;
    if (start < 0) start = 0;
    const len: f64 = @floatFromInt(subj.units.len);
    if (start > len) {
        if (global) try it.put(ro, .{ .str = "lastIndex" }, Value.num(0), true);
        return .null;
    }
    const caps = try it.a.alloc(isize, 2 * re.ngroups);
    if (!try regex.exec(re, it.a, it.budget, subj.units, @intFromFloat(start), caps)) {
        if (global) try it.put(ro, .{ .str = "lastIndex" }, Value.num(0), true);
        return .null;
    }
    if (global) try it.put(ro, .{ .str = "lastIndex" }, Value.num(@floatFromInt(caps[1])), true);
    return .{ .object = try matchArray(it, subj, caps, re.ngroups) };
}

fn matchArray(it: *Interp, subj: Subject, caps: []const isize, ngroups: u32) Err!*Object {
    const vals = try it.a.alloc(Value, ngroups);
    for (vals, 0..) |*v, g| {
        const s = caps[2 * g];
        const e = caps[2 * g + 1];
        v.* = if (s < 0 or e < 0) .undefined else Value.str(subj.sub(@intCast(s), @intCast(e)));
    }
    const a = try it.newArray(vals);
    try it.addData(a, "index", Value.num(@floatFromInt(caps[0])));
    try it.addData(a, "input", Value.str(subj.s));
    return a;
}

fn exec(it: *Interp, c: *const Call) Err!Value {
    const ro = try thisRegExp(it, c);
    const s = try it.toString(c.arg(0));
    return execOn(it, ro, try Subject.init(it, s));
}

fn testFn(it: *Interp, c: *const Call) Err!Value {
    const ro = try thisRegExp(it, c);
    const s = try it.toString(c.arg(0));
    return Value.bool_(try execOn(it, ro, try Subject.init(it, s)) != .null);
}

// String methods with regular expressions

fn isRegExp(v: Value) bool {
    return v == .object and v.object.class == .regexp;
}

fn toRegExp(it: *Interp, v: Value) Err!*Object {
    if (isRegExp(v)) return v.object;
    return create(it, if (v == .undefined) "" else try it.toString(v), "");
}

pub fn match(it: *Interp, s: []const u8, v: Value) Err!Value {
    const ro = try toRegExp(it, v);
    const subj = try Subject.init(it, s);
    const re = ro.data.regexp.re;
    if (!re.flags.global) return execOn(it, ro, subj);
    try it.put(ro, .{ .str = "lastIndex" }, Value.num(0), true);
    var found: std.ArrayList(Value) = .empty;
    const caps = try it.a.alloc(isize, 2 * re.ngroups);
    var i: usize = 0;
    while (i <= subj.units.len) {
        try it.step(1);
        if (!try regex.exec(re, it.a, it.budget, subj.units, i, caps)) break;
        const st: usize = @intCast(caps[0]);
        const e: usize = @intCast(caps[1]);
        try found.append(it.a, Value.str(subj.sub(st, e)));
        i = if (e == st) regex.advance(re, subj.units, e) else e;
    }
    try it.put(ro, .{ .str = "lastIndex" }, Value.num(0), true);
    if (found.items.len == 0) return .null;
    return .{ .object = try it.newArray(found.items) };
}

pub fn search(it: *Interp, s: []const u8, v: Value) Err!Value {
    const ro = try toRegExp(it, v);
    const subj = try Subject.init(it, s);
    const re = ro.data.regexp.re;
    const caps = try it.a.alloc(isize, 2 * re.ngroups);
    if (!try regex.exec(re, it.a, it.budget, subj.units, 0, caps)) return Value.num(-1);
    return Value.num(@floatFromInt(caps[0]));
}

/// Expand `$` patterns of a replacement string.
fn expand(it: *Interp, out: *std.ArrayList(u8), repl: []const u8, subj: Subject, caps: []const isize, ngroups: usize) Err!void {
    var i: usize = 0;
    while (i < repl.len) {
        const ch = repl[i];
        if (ch != '$' or i + 1 >= repl.len) {
            try out.append(it.a, ch);
            i += 1;
            continue;
        }
        const n = repl[i + 1];
        switch (n) {
            '$' => {
                try out.append(it.a, '$');
                i += 2;
            },
            '&' => {
                try out.appendSlice(it.a, subj.sub(@intCast(caps[0]), @intCast(caps[1])));
                i += 2;
            },
            '`' => {
                try out.appendSlice(it.a, subj.sub(0, @intCast(caps[0])));
                i += 2;
            },
            '\'' => {
                try out.appendSlice(it.a, subj.sub(@intCast(caps[1]), subj.units.len));
                i += 2;
            },
            '0'...'9' => {
                var g: usize = n - '0';
                var used: usize = 2;
                if (i + 2 < repl.len and std.ascii.isDigit(repl[i + 2])) {
                    const g2 = g * 10 + (repl[i + 2] - '0');
                    if (g2 >= 1 and g2 < ngroups) {
                        g = g2;
                        used = 3;
                    }
                }
                if (g >= 1 and g < ngroups) {
                    const s = caps[2 * g];
                    const e = caps[2 * g + 1];
                    if (s >= 0 and e >= 0) try out.appendSlice(it.a, subj.sub(@intCast(s), @intCast(e)));
                    i += used;
                } else {
                    try out.append(it.a, '$');
                    i += 1;
                }
            },
            else => {
                try out.append(it.a, '$');
                i += 1;
            },
        }
    }
}

fn replaceOne(it: *Interp, out: *std.ArrayList(u8), repl: Value, repl_str: []const u8, subj: Subject, caps: []const isize, ngroups: usize) Err!void {
    if (repl.isCallable()) {
        const args = try it.a.alloc(Value, ngroups + 2);
        for (0..ngroups) |g| {
            const s = caps[2 * g];
            const e = caps[2 * g + 1];
            args[g] = if (s < 0 or e < 0) .undefined else Value.str(subj.sub(@intCast(s), @intCast(e)));
        }
        args[ngroups] = Value.num(@floatFromInt(caps[0]));
        args[ngroups + 1] = Value.str(subj.s);
        const r = try it.call(repl, .undefined, args);
        try out.appendSlice(it.a, try it.toString(r));
    } else try expand(it, out, repl_str, subj, caps, ngroups);
    try it.checkString(out.items.len);
}

pub fn replace(it: *Interp, s: []const u8, search_v: Value, repl: Value) Err!Value {
    var out: std.ArrayList(u8) = .empty;
    if (isRegExp(search_v)) {
        const ro = search_v.object;
        const re = ro.data.regexp.re;
        const repl_str = if (repl.isCallable()) "" else try it.toString(repl);
        const subj = try Subject.init(it, s);
        const caps = try it.a.alloc(isize, 2 * re.ngroups);
        var last: usize = 0;
        if (re.flags.global) {
            try it.put(ro, .{ .str = "lastIndex" }, Value.num(0), true);
            var i: usize = 0;
            while (i <= subj.units.len) {
                try it.step(1);
                if (!try regex.exec(re, it.a, it.budget, subj.units, i, caps)) break;
                const st: usize = @intCast(caps[0]);
                const e: usize = @intCast(caps[1]);
                try out.appendSlice(it.a, subj.sub(last, st));
                try replaceOne(it, &out, repl, repl_str, subj, caps, re.ngroups);
                last = e;
                i = if (e == st) regex.advance(re, subj.units, e) else e;
            }
            try it.put(ro, .{ .str = "lastIndex" }, Value.num(0), true);
        } else {
            const m = try execOn(it, ro, subj);
            if (m == .null) return Value.str(s);
            // execOn matched from lastIndex for sticky; find the caps again.
            const idx = try it.toNumber(try it.get(m.object, .{ .str = "index" }));
            if (!try regex.matchAt(re, it.a, it.budget, subj.units, @intFromFloat(idx), caps)) return Value.str(s);
            try out.appendSlice(it.a, subj.sub(0, @intCast(caps[0])));
            try replaceOne(it, &out, repl, repl_str, subj, caps, re.ngroups);
            last = @intCast(caps[1]);
        }
        try out.appendSlice(it.a, subj.sub(last, subj.units.len));
        try it.checkString(out.items.len);
        return Value.str(ustr.fit(u8, it.a, &out));
    }
    const needle = try it.toString(search_v);
    const repl_str = if (repl.isCallable()) "" else try it.toString(repl);
    const at = std.mem.indexOf(u8, s, needle) orelse return Value.str(s);
    const subj = try Subject.init(it, s);
    const u_at = ustr.length(s[0..at]);
    const caps = [2]isize{ @intCast(u_at), @intCast(u_at + ustr.length(needle)) };
    try out.appendSlice(it.a, s[0..at]);
    if (repl.isCallable()) {
        const r = try it.call(repl, .undefined, &.{ Value.str(needle), Value.num(@floatFromInt(u_at)), Value.str(s) });
        try out.appendSlice(it.a, try it.toString(r));
    } else try expand(it, &out, repl_str, subj, &caps, 1);
    try out.appendSlice(it.a, s[at + needle.len ..]);
    try it.checkString(out.items.len);
    return Value.str(ustr.fit(u8, it.a, &out));
}

pub fn split(it: *Interp, s: []const u8, sep: Value, limit: Value) Err!Value {
    var out: std.ArrayList(Value) = .empty;
    const lim: u32 = if (limit == .undefined) std.math.maxInt(u32) else try it.toUint32(limit);
    const rx: ?*Object = if (isRegExp(sep)) sep.object else null;
    const sep_s: []const u8 = if (rx == null and sep != .undefined) try it.toString(sep) else "";
    if (lim == 0) return .{ .object = try it.newArray(&.{}) };
    if (sep == .undefined) return .{ .object = try it.newArray(&.{Value.str(s)}) };
    const subj = try Subject.init(it, s);
    const size = subj.units.len;
    const sep_units = if (rx == null) try ustr.toUnits(it.a, sep_s) else &[_]u16{};
    const re = if (rx) |r| r.data.regexp.re else null;
    const caps = try it.a.alloc(isize, if (re) |r| 2 * r.ngroups else 2);
    const Match = struct {
        fn at(i: *Interp, r: ?*const regex.Regex, su: Subject, sepu: []const u16, q: usize, cp: []isize) Err!?usize {
            if (r) |x| {
                if (!try regex.matchAt(x, i.a, i.budget, su.units, q, cp)) return null;
                return @intCast(cp[1]);
            }
            if (q + sepu.len > su.units.len) return null;
            if (!std.mem.eql(u16, su.units[q .. q + sepu.len], sepu)) return null;
            return q + sepu.len;
        }
    };
    if (size == 0) {
        if ((try Match.at(it, re, subj, sep_units, 0, caps)) != null) return .{ .object = try it.newArray(&.{}) };
        return .{ .object = try it.newArray(&.{Value.str(s)}) };
    }
    var p: usize = 0;
    var q: usize = p;
    while (q != size) {
        try it.step(1);
        const e = (try Match.at(it, re, subj, sep_units, q, caps)) orelse {
            q = if (re) |r| regex.advance(r, subj.units, q) else q + 1;
            continue;
        };
        if (e == p) {
            q = if (re) |r| regex.advance(r, subj.units, q) else q + 1;
            continue;
        }
        try out.append(it.a, Value.str(subj.sub(p, q)));
        if (out.items.len == lim) return .{ .object = try it.newArray(out.items) };
        p = e;
        if (re) |r| {
            for (1..r.ngroups) |g| {
                const cs = caps[2 * g];
                const ce = caps[2 * g + 1];
                try out.append(it.a, if (cs < 0 or ce < 0) .undefined else Value.str(subj.sub(@intCast(cs), @intCast(ce))));
                if (out.items.len == lim) return .{ .object = try it.newArray(out.items) };
            }
        }
        q = p;
    }
    try out.append(it.a, Value.str(subj.sub(p, size)));
    return .{ .object = try it.newArray(out.items) };
}
