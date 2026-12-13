//! RegExp and RegExp.prototype, and the matching String.prototype
//! methods build on (match, replace, search, split).

const std = @import("std");
const ast = @import("ast.zig");
const num = @import("num.zig");
const regex = @import("regex.zig");
const ustr = @import("str.zig");
const I = @import("interp.zig");
const B = @import("builtins.zig");
const exec_ = @import("exec.zig");
const b_string = @import("b_string.zig");
const b_array = @import("b_array.zig");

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
    B.species,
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
    B.symMethod(.match, symMatch, 1),
    B.symMethod(.replace, symReplace, 2),
    B.symMethod(.search, symSearch, 1),
    B.symMethod(.split, symSplit, 2),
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

/// RegExp(pattern, flags) (ES2015 21.2.3.1, as amended).
pub fn construct(it: *Interp, c: *const Call) Err!Value {
    const pattern = c.arg(0);
    const flags = c.arg(1);
    const pattern_is_regexp = try b_string.isRegExp(it, pattern);
    const new_target = c.new_target orelse blk: {
        if (pattern_is_regexp and flags == .undefined) {
            const pc = try it.get(pattern.object, .{ .str = "constructor" });
            if (pc == .object and pc.object == c.callee) return pattern;
        }
        break :blk c.callee;
    };
    var p = pattern;
    var f = flags;
    if (pattern == .object and pattern.object.class == .regexp) {
        const r = pattern.object.data.regexp;
        p = Value.str(r.source);
        if (flags == .undefined) f = Value.str(r.flags);
    } else if (pattern_is_regexp) {
        p = try it.get(pattern.object, .{ .str = "source" });
        if (flags == .undefined) f = try it.get(pattern.object, .{ .str = "flags" });
    }
    const o = try it.newObject(try it.protoFromCtor(new_target, .regexp_proto));
    _ = try o.props.add(it.a, .{ .key = "lastIndex", .value = Value.num(0), .attrs = .{ .writable = true } });
    try initialize(it, o, p, f);
    return .{ .object = o };
}

/// RegExpInitialize: the pattern and flags made strings and compiled.
fn initialize(it: *Interp, o: *Object, pattern: Value, flags: Value) Err!void {
    const ps = if (pattern == .undefined) "" else try it.toString(pattern);
    const fs = if (flags == .undefined) "" else try it.toString(flags);
    var msg: []const u8 = "";
    const re = (try regex.compile(it.a, ps, fs, &msg)) orelse
        return it.throwError(.syntax_error, "invalid regular expression /{s}/{s}: {s}", .{ ps[0..@min(ps.len, 60)], fs, msg });
    o.class = .regexp;
    o.data = .{ .regexp = .{ .re = re, .source = ps, .flags = fs } };
    try it.put(o, .{ .str = "lastIndex" }, Value.num(0), true);
}

/// RegExpCreate(pattern, flags): a new %RegExp%.
pub fn regExpCreate(it: *Interp, pattern: Value, flags: Value) Err!*Object {
    const o = try it.newObject(try it.intrinsic(.regexp_proto));
    _ = try o.props.add(it.a, .{ .key = "lastIndex", .value = Value.num(0), .attrs = .{ .writable = true } });
    try initialize(it, o, pattern, flags);
    return o;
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
    const ngroups = ro.data.regexp.re.ngroups;
    const caps = try it.a.alloc(isize, 2 * ngroups);
    if (!try execCaps(it, ro, subj, caps)) {
        it.a.free(caps);
        return .null;
    }
    return .{ .object = try matchArray(it, subj, caps, ngroups) };
}

/// RegExpBuiltinExec up to the match array: the capture offsets, in
/// `caps` (2 * ngroups long).
fn execCaps(it: *Interp, ro: *Object, subj: Subject, caps: []isize) Err!bool {
    const r = ro.data.regexp;
    const re = r.re;
    const li = try it.toInteger(try it.get(ro, .{ .str = "lastIndex" }));
    const global = re.flags.global or re.flags.sticky;
    var start: f64 = if (global) li else 0;
    if (start < 0) start = 0;
    const len: f64 = @floatFromInt(subj.units.len);
    if (start > len) {
        if (global) try it.put(ro, .{ .str = "lastIndex" }, Value.num(0), true);
        return false;
    }
    if (!try regex.exec(re, it.a, it.budget, subj.units, @intFromFloat(start), caps)) {
        if (global) try it.put(ro, .{ .str = "lastIndex" }, Value.num(0), true);
        return false;
    }
    if (global) try it.put(ro, .{ .str = "lastIndex" }, Value.num(@floatFromInt(caps[1])), true);
    return true;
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

// The @@match, @@replace, @@search and @@split methods, and the String
// methods without a regular expression

/// SpeciesConstructor(o, default).
pub fn speciesConstructor(it: *Interp, o: *Object, default: I.Intrinsic) Err!*Object {
    const ctor = try it.get(o, .{ .str = "constructor" });
    if (ctor == .undefined) return it.intrinsic(default);
    if (ctor != .object) return it.throwError(.type_error, "the constructor is not an object", .{});
    const sp = try it.get(ctor.object, Key.sym(.species));
    if (sp == .undefined or sp == .null) return it.intrinsic(default);
    if (sp == .object and sp.object.isCtor()) return sp.object;
    return it.throwError(.type_error, "the species is not a constructor", .{});
}

/// The string a method works on, with its code units made once.
const Input = struct {
    s: []const u8,
    subj: ?Subject = null,

    fn get(self: *Input, it: *Interp) Err!Subject {
        if (self.subj) |x| return x;
        self.subj = try Subject.init(it, self.s);
        return self.subj.?;
    }
};

/// What RegExpExec found: the built-in exec's capture offsets (its
/// match array, which no script sees in the loops below, not made), or
/// another exec's result. The offsets are the caller's buffer.
const Found = union(enum) {
    caps: struct { at: []isize, ngroups: u32 },
    obj: *Object,

    /// The match: ToString(result[0]).
    fn matched(f: Found, it: *Interp, subj: Subject) Err![]const u8 {
        return switch (f) {
            .caps => |c| subj.sub(@intCast(c.at[0]), @intCast(c.at[1])),
            .obj => |o| it.toString(try it.get(o, .{ .idx = 0 })),
        };
    }

    /// The number of captures: max(LengthOfArrayLike(result) - 1, 0).
    fn count(f: Found, it: *Interp) Err!f64 {
        return switch (f) {
            .caps => |c| @floatFromInt(c.ngroups - 1),
            .obj => |o| @max(try b_array.lengthOf(it, o), 1) - 1,
        };
    }

    /// Capture n (from 1): result[n].
    fn capture(f: Found, it: *Interp, subj: Subject, n: f64) Err!Value {
        switch (f) {
            .caps => |c| {
                const g: usize = @intFromFloat(n);
                const s = c.at[2 * g];
                const e = c.at[2 * g + 1];
                return if (s < 0 or e < 0) .undefined else Value.str(subj.sub(@intCast(s), @intCast(e)));
            },
            .obj => |o| return it.get(o, try b_array.keyAt(it, n)),
        }
    }
};

/// RegExpExec(R, S): R's exec, the built-in one directly, with the
/// capture offsets in `buf` (grown as needed, reused across calls).
fn regExpFind(it: *Interp, rx: *Object, in: *Input, buf: *[]isize) Err!?Found {
    const f = try it.get(rx, .{ .str = "exec" });
    if (f.isCallable() and !(exec_.isNative(f, exec) and rx.class == .regexp)) {
        const r = try it.call(f, .{ .object = rx }, &.{Value.str(in.s)});
        if (r == .null) return null;
        if (r != .object) return it.throwError(.type_error, "exec returned neither an object nor null", .{});
        return .{ .obj = r.object };
    }
    if (rx.class != .regexp) return it.throwError(.type_error, "not a RegExp", .{});
    const ngroups = rx.data.regexp.re.ngroups;
    if (buf.len < 2 * ngroups) buf.* = try it.a.alloc(isize, 2 * ngroups);
    const caps = buf.*[0 .. 2 * ngroups];
    if (!try execCaps(it, rx, try in.get(it), caps)) return null;
    return .{ .caps = .{ .at = caps, .ngroups = ngroups } };
}

/// RegExpExec(R, S) as a value: the match array or null.
fn regExpExec(it: *Interp, rx: *Object, in: *Input) Err!Value {
    var buf: []isize = &.{};
    const f = try regExpFind(it, rx, in, &buf) orelse return .null;
    return switch (f) {
        .caps => |c| .{ .object = try matchArray(it, try in.get(it), c.at, c.ngroups) },
        .obj => |o| .{ .object = o },
    };
}

/// AdvanceStringIndex.
fn advanceIndex(it: *Interp, in: *Input, index: f64, unicode: bool) Err!f64 {
    if (!unicode) return index + 1;
    const units = (try in.get(it)).units;
    if (index + 1 >= @as(f64, @floatFromInt(units.len))) return index + 1;
    const i: usize = @intFromFloat(index);
    if (units[i] >= 0xD800 and units[i] <= 0xDBFF and units[i + 1] >= 0xDC00 and units[i + 1] <= 0xDFFF) return index + 2;
    return index + 1;
}

fn flagsOf(it: *Interp, rx: *Object) Err![]const u8 {
    return it.toString(try it.get(rx, .{ .str = "flags" }));
}

fn hasFlag(flags: []const u8, f: u8) bool {
    return std.mem.indexOfScalar(u8, flags, f) != null;
}

fn thisObject(it: *Interp, c: *const Call) Err!*Object {
    if (c.this != .object) return it.throwError(.type_error, "RegExp method called on a non-object", .{});
    return c.this.object;
}

const last_index: Key = .{ .str = "lastIndex" };

/// A list the methods build may not outgrow the sandbox's arrays.
fn checkLength(it: *Interp, n: usize) Err!void {
    if (n > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
}

fn setLastIndex(it: *Interp, rx: *Object, v: f64) Err!void {
    try it.put(rx, last_index, Value.num(v), true);
}

/// After an empty match of a global or sticky loop: lastIndex moved on.
fn skipEmpty(it: *Interp, rx: *Object, in: *Input, unicode: bool) Err!void {
    const this_index = try it.toLength(try it.get(rx, last_index));
    try setLastIndex(it, rx, try advanceIndex(it, in, this_index, unicode));
}

/// RegExp.prototype[@@match](string).
fn symMatch(it: *Interp, c: *const Call) Err!Value {
    const rx = try thisObject(it, c);
    var in: Input = .{ .s = try it.toString(c.arg(0)) };
    const flags = try flagsOf(it, rx);
    if (!hasFlag(flags, 'g')) return regExpExec(it, rx, &in);
    const unicode = hasFlag(flags, 'u') or hasFlag(flags, 'v');
    try setLastIndex(it, rx, 0);
    var found: std.ArrayList(Value) = .empty;
    var buf: []isize = &.{};
    while (true) {
        try it.step(1);
        const r = try regExpFind(it, rx, &in, &buf) orelse {
            if (found.items.len == 0) return .null;
            return .{ .object = try it.newArray(found.items) };
        };
        const m = try r.matched(it, try in.get(it));
        try found.append(it.a, Value.str(m));
        try checkLength(it, found.items.len);
        if (m.len == 0) try skipEmpty(it, rx, &in, unicode);
    }
}

/// RegExp.prototype[@@search](string).
fn symSearch(it: *Interp, c: *const Call) Err!Value {
    const rx = try thisObject(it, c);
    var in: Input = .{ .s = try it.toString(c.arg(0)) };
    const previous = try it.get(rx, last_index);
    if (!try it.same(previous, Value.num(0))) try it.put(rx, last_index, Value.num(0), true);
    const r = try regExpExec(it, rx, &in);
    const current = try it.get(rx, last_index);
    if (!try it.same(current, previous)) try it.put(rx, last_index, previous, true);
    if (r == .null) return Value.num(-1);
    return it.get(r.object, .{ .str = "index" });
}

/// GetSubstitution: `replacement` with its $ patterns expanded, for a
/// match `matched` at code unit `position` of `subj`.
fn substitute(it: *Interp, out: *std.ArrayList(u8), matched: []const u8, subj: Subject, position: usize, captures: []const Value, named: Value, repl: []const u8) Err!void {
    const len = subj.units.len;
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
                try out.appendSlice(it.a, matched);
                i += 2;
            },
            '`' => {
                try out.appendSlice(it.a, subj.sub(0, @min(position, len)));
                i += 2;
            },
            '\'' => {
                const tail = @min(position + ustr.length(matched), len);
                try out.appendSlice(it.a, subj.sub(tail, len));
                i += 2;
            },
            '0'...'9' => {
                var digits: usize = if (i + 2 < repl.len and std.ascii.isDigit(repl[i + 2])) 2 else 1;
                var index: usize = n - '0';
                if (digits == 2) {
                    index = index * 10 + (repl[i + 2] - '0');
                    if (index > captures.len) {
                        digits = 1;
                        index = n - '0';
                    }
                }
                if (index >= 1 and index <= captures.len) {
                    const cap = captures[index - 1];
                    if (cap != .undefined) try out.appendSlice(it.a, cap.string);
                } else try out.appendSlice(it.a, repl[i .. i + 1 + digits]);
                i += 1 + digits;
            },
            '<' => {
                const gt = std.mem.indexOfScalarPos(u8, repl, i + 2, '>');
                if (gt == null or named == .undefined) {
                    try out.appendSlice(it.a, "$<");
                    i += 2;
                } else {
                    const cap = try it.get(named.object, Key.of(repl[i + 2 .. gt.?]));
                    if (cap != .undefined) try out.appendSlice(it.a, try it.toString(cap));
                    i = gt.? + 1;
                }
            },
            else => {
                try out.append(it.a, '$');
                i += 1;
            },
        }
        try it.checkString(out.items.len);
    }
}

/// RegExp.prototype[@@replace](string, replaceValue).
fn symReplace(it: *Interp, c: *const Call) Err!Value {
    const rx = try thisObject(it, c);
    var in: Input = .{ .s = try it.toString(c.arg(0)) };
    var repl = c.arg(1);
    const functional = repl.isCallable();
    if (!functional) repl = Value.str(try it.toString(repl));
    const flags = try flagsOf(it, rx);
    const global = hasFlag(flags, 'g');
    var unicode = false;
    if (global) {
        unicode = hasFlag(flags, 'u') or hasFlag(flags, 'v');
        try setLastIndex(it, rx, 0);
    }
    // The results: of the built-in exec, ngroups and the offsets; of
    // another, -1 and the object's place in objs. One flat list, so that
    // many matches take little memory.
    var flat: std.ArrayList(isize) = .empty;
    var objs: std.ArrayList(*Object) = .empty;
    var buf: []isize = &.{};
    var count: usize = 0;
    while (true) {
        try it.step(1);
        const r = try regExpFind(it, rx, &in, &buf) orelse break;
        count += 1;
        try checkLength(it, count);
        switch (r) {
            .caps => |x| {
                try flat.append(it.a, x.ngroups);
                try flat.appendSlice(it.a, x.at);
            },
            .obj => |o| {
                try flat.appendSlice(it.a, &.{ -1, @intCast(objs.items.len) });
                try objs.append(it.a, o);
            },
        }
        if (!global) break;
        const m = try r.matched(it, try in.get(it));
        if (m.len == 0) try skipEmpty(it, rx, &in, unicode);
    }
    const subj = try in.get(it);
    const len = subj.units.len;
    var out: std.ArrayList(u8) = .empty;
    var scratch: std.ArrayList(u8) = .empty;
    var captures: std.ArrayList(Value) = .empty;
    var next_pos: usize = 0;
    var cursor: usize = 0;
    while (cursor < flat.items.len) {
        const r: Found = if (flat.items[cursor] < 0) blk: {
            const o = objs.items[@intCast(flat.items[cursor + 1])];
            cursor += 2;
            break :blk .{ .obj = o };
        } else blk: {
            const ng: u32 = @intCast(flat.items[cursor]);
            const at = flat.items[cursor + 1 ..][0 .. 2 * ng];
            cursor += 1 + 2 * ng;
            break :blk .{ .caps = .{ .at = at, .ngroups = ng } };
        };
        try it.step(1);
        const ncaps = try r.count(it);
        const matched = try r.matched(it, subj);
        const pos_f = switch (r) {
            .caps => |x| @as(f64, @floatFromInt(x.at[0])),
            .obj => |o| try it.toInteger(try it.get(o, .{ .str = "index" })),
        };
        const position: usize = @intFromFloat(@max(@min(pos_f, @as(f64, @floatFromInt(len))), 0));
        captures.clearRetainingCapacity();
        var n: f64 = 1;
        while (n <= ncaps) : (n += 1) {
            try it.step(1);
            var cap = try r.capture(it, subj, n);
            if (cap != .undefined) cap = Value.str(try it.toString(cap));
            try captures.append(it.a, cap);
            try checkLength(it, captures.items.len);
        }
        var named: Value = switch (r) {
            .caps => .undefined,
            .obj => |o| try it.get(o, .{ .str = "groups" }),
        };
        // The replacement goes straight to the result when it is kept
        // (a match before the last one's end is not).
        const keep = position >= next_pos;
        if (keep) try out.appendSlice(it.a, subj.sub(next_pos, position));
        if (functional) {
            const extra: usize = if (named != .undefined) 1 else 0;
            const args = try it.a.alloc(Value, captures.items.len + 3 + extra);
            args[0] = Value.str(matched);
            @memcpy(args[1..][0..captures.items.len], captures.items);
            args[captures.items.len + 1] = Value.num(@floatFromInt(position));
            args[captures.items.len + 2] = Value.str(in.s);
            if (extra == 1) args[args.len - 1] = named;
            const replacement = try it.toString(try it.call(repl, .undefined, args));
            if (keep) try out.appendSlice(it.a, replacement);
        } else {
            if (named != .undefined) named = .{ .object = try it.toObject(named) };
            scratch.clearRetainingCapacity();
            try substitute(it, if (keep) &out else &scratch, matched, subj, position, captures.items, named, repl.string);
        }
        if (keep) {
            try it.checkString(out.items.len);
            next_pos = @min(position + ustr.length(matched), len);
        }
    }
    if (next_pos < len) try out.appendSlice(it.a, subj.sub(next_pos, len));
    try it.checkString(out.items.len);
    return Value.str(ustr.fit(u8, it.a, &out));
}

/// RegExp.prototype[@@split](string, limit): through a sticky copy made
/// by the species constructor.
fn symSplit(it: *Interp, c: *const Call) Err!Value {
    const rx = try thisObject(it, c);
    var in: Input = .{ .s = try it.toString(c.arg(0)) };
    const ctor = try speciesConstructor(it, rx, .RegExp);
    const flags = try flagsOf(it, rx);
    const unicode = hasFlag(flags, 'u') or hasFlag(flags, 'v');
    const new_flags = if (hasFlag(flags, 'y')) flags else try std.mem.concat(it.a, u8, &.{ flags, "y" });
    const sr = try it.construct(ctor, &.{ .{ .object = rx }, Value.str(new_flags) });
    if (sr != .object) return it.throwError(.type_error, "the species constructor made no object", .{});
    const splitter = sr.object;
    var out: std.ArrayList(Value) = .empty;
    const lim: u32 = if (c.arg(1) == .undefined) std.math.maxInt(u32) else try it.toUint32(c.arg(1));
    if (lim == 0) return .{ .object = try it.newArray(&.{}) };
    const size: f64 = @floatFromInt((try in.get(it)).units.len);
    if (size == 0) {
        if (try regExpExec(it, splitter, &in) != .null) return .{ .object = try it.newArray(&.{}) };
        return .{ .object = try it.newArray(&.{Value.str(in.s)}) };
    }
    const subj = try in.get(it);
    var buf: []isize = &.{};
    var p: f64 = 0;
    var q: f64 = 0;
    while (q < size) {
        try it.step(1);
        try setLastIndex(it, splitter, q);
        const z = try regExpFind(it, splitter, &in, &buf) orelse {
            q = try advanceIndex(it, &in, q, unicode);
            continue;
        };
        const e = @min(try it.toLength(try it.get(splitter, last_index)), size);
        if (e == p) {
            q = try advanceIndex(it, &in, q, unicode);
            continue;
        }
        try out.append(it.a, Value.str(subj.sub(@intFromFloat(p), @intFromFloat(q))));
        try checkLength(it, out.items.len);
        if (out.items.len == lim) return .{ .object = try it.newArray(out.items) };
        p = e;
        const ncaps = try z.count(it);
        var i: f64 = 1;
        while (i <= ncaps) : (i += 1) {
            try it.step(1);
            try out.append(it.a, try z.capture(it, subj, i));
            try checkLength(it, out.items.len);
            if (out.items.len == lim) return .{ .object = try it.newArray(out.items) };
        }
        q = p;
    }
    try out.append(it.a, Value.str(subj.sub(@intFromFloat(p), subj.units.len)));
    return .{ .object = try it.newArray(out.items) };
}

/// String.prototype.replace with a string to search for.
pub fn replaceString(it: *Interp, s: []const u8, needle: []const u8, repl: Value) Err!Value {
    const functional = repl.isCallable();
    const repl_str = if (functional) "" else try it.toString(repl);
    try it.step((s.len + needle.len) / 64 + 1);
    const at = ustr.find(s, needle, 0) orelse return Value.str(s);
    const position = ustr.length(s[0..at]);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(it.a, s[0..at]);
    if (functional) {
        const r = try it.call(repl, .undefined, &.{ Value.str(needle), Value.num(@floatFromInt(position)), Value.str(s) });
        try out.appendSlice(it.a, try it.toString(r));
    } else {
        const subj = try Subject.init(it, s);
        try substitute(it, &out, needle, subj, position, &.{}, .undefined, repl_str);
    }
    try out.appendSlice(it.a, s[at + needle.len ..]);
    try it.checkString(out.items.len);
    return Value.str(ustr.fit(u8, it.a, &out));
}

/// String.prototype.split with a string separator (or none).
pub fn splitString(it: *Interp, s: []const u8, sep: Value, limit: Value) Err!Value {
    const lim: u32 = if (limit == .undefined) std.math.maxInt(u32) else try it.toUint32(limit);
    const r = try it.toString(sep);
    if (lim == 0) return .{ .object = try it.newArray(&.{}) };
    if (sep == .undefined) return .{ .object = try it.newArray(&.{Value.str(s)}) };
    var out: std.ArrayList(Value) = .empty;
    if (r.len == 0) {
        // Its code units, as many as the limit allows.
        var i: usize = 0;
        while (i < s.len and out.items.len < lim) {
            try it.step(1);
            _, const n = ustr.unitAt(s, i);
            try out.append(it.a, Value.str(s[i .. i + n]));
            try checkLength(it, out.items.len);
            i += n;
        }
        return .{ .object = try it.newArray(out.items) };
    }
    if (s.len == 0) return .{ .object = try it.newArray(&.{Value.str(s)}) };
    var i: usize = 0;
    // Linear in all: each search reads from the last match on.
    const finder: ustr.Finder = .init(r);
    try it.step(r.len / 64);
    while (finder.next(s, i)) |j| {
        try it.step(1 + (j - i + r.len) / 64);
        try out.append(it.a, Value.str(s[i..j]));
        try checkLength(it, out.items.len);
        if (out.items.len == lim) return .{ .object = try it.newArray(out.items) };
        i = j + r.len;
    }
    try it.step((s.len - i) / 64);
    try out.append(it.a, Value.str(s[i..]));
    return .{ .object = try it.newArray(out.items) };
}
