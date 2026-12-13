//! String and String.prototype.

const std = @import("std");
const num = @import("num.zig");
const ustr = @import("str.zig");
const I = @import("interp.zig");
const B = @import("builtins.zig");
const R = @import("b_regexp.zig");
const b_symbol = @import("b_symbol.zig");
const b_array = @import("b_array.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Err = I.Err;
const method = B.method;

pub const statics = [_]Native{
    B.protoRef(.string_proto),
    method("fromCharCode", fromCharCode, 1),
    method("fromCodePoint", fromCodePoint, 1),
    method("raw", raw, 1),
};

pub const proto = [_]Native{
    B.ctorRef(.String),
    method("toString", valueOf, 0),
    method("valueOf", valueOf, 0),
    method("charAt", charAt, 1),
    method("charCodeAt", charCodeAt, 1),
    method("concat", concat, 1),
    method("indexOf", indexOf, 1),
    method("lastIndexOf", lastIndexOf, 1),
    method("localeCompare", localeCompare, 1),
    method("match", match, 1),
    method("replace", replace, 2),
    method("search", search, 1),
    method("slice", slice, 2),
    method("split", split, 2),
    method("substring", substring, 2),
    method("substr", substr, 2),
    method("toLowerCase", toLowerCase, 0),
    method("toLocaleLowerCase", toLowerCase, 0),
    method("toUpperCase", toUpperCase, 0),
    method("toLocaleUpperCase", toUpperCase, 0),
    method("trim", trim, 0),
    method("trimLeft", trimLeft, 0),
    method("trimRight", trimRight, 0),
    method("codePointAt", codePointAt, 1),
    method("repeat", repeat, 1),
    method("startsWith", startsWith, 1),
    method("endsWith", endsWith, 1),
    method("includes", includes, 1),
    method("normalize", normalize, 0),
    B.symMethod(.iterator, iterator, 0),
};

/// %StringIteratorPrototype%.
pub const iterator_proto = [_]Native{
    method("next", iteratorNext, 0),
    B.tag("String Iterator"),
};

pub fn construct(it: *Interp, c: *const Call) Err!Value {
    if (c.new_target == null and c.args.len > 0 and c.args[0] == .symbol)
        return Value.str(try b_symbol.descriptive(it, c.args[0].symbol));
    const s = Value.str(if (c.args.len == 0) "" else try it.toString(c.arg(0)));
    if (c.new_target == null) return s;
    const o = try it.toObject(s);
    o.proto = try it.protoFromCtor(c.new_target.?, .string_proto);
    return .{ .object = o };
}

fn fromCodePoint(it: *Interp, c: *const Call) Err!Value {
    var out: std.ArrayList(u8) = .empty;
    for (c.args) |a| {
        const n = try it.toNumber(a);
        if (!(n >= 0 and n <= 0x10FFFF and @trunc(n) == n)) return it.throwError(.range_error, "invalid code point", .{});
        try ustr.appendCp(it.a, &out, @intFromFloat(n));
        try it.checkString(out.items.len);
    }
    return Value.str(ustr.fit(u8, it.a, &out));
}

/// String.raw(template, ...substitutions).
fn raw(it: *Interp, c: *const Call) Err!Value {
    const cooked = try it.toObject(c.arg(0));
    const r = try it.toObject(try it.get(cooked, .{ .str = "raw" }));
    const len = try it.toLength(try it.get(r, .{ .str = "length" }));
    var out: std.ArrayList(u8) = .empty;
    var i: f64 = 0;
    while (i < len) : (i += 1) {
        try it.step(1);
        try out.appendSlice(it.a, try it.toString(try it.get(r, try it.toKey(Value.num(i)))));
        if (i + 1 >= len) break;
        const k: usize = @intFromFloat(i);
        if (k + 1 < c.args.len) try out.appendSlice(it.a, try it.toString(c.args[k + 1]));
        try it.checkString(out.items.len);
    }
    return Value.str(ustr.fit(u8, it.a, &out));
}

fn codePointAt(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const pos = try it.toInteger(c.arg(0));
    if (pos < 0 or pos >= 4294967295.0) return .undefined;
    const i: usize = @intFromFloat(pos);
    const first = (try it.unitAt(s, i)) orelse return .undefined;
    if (first < 0xD800 or first > 0xDBFF) return Value.num(@floatFromInt(first));
    const second = (try it.unitAt(s, i + 1)) orelse return Value.num(@floatFromInt(first));
    if (second < 0xDC00 or second > 0xDFFF) return Value.num(@floatFromInt(first));
    return Value.num(@floatFromInt((@as(u32, first) - 0xD800) * 0x400 + (second - 0xDC00) + 0x10000));
}

fn repeat(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const n = try it.toInteger(c.arg(0));
    if (n < 0 or std.math.isInf(n)) return it.throwError(.range_error, "invalid count", .{});
    if (n == 0 or s.len == 0) return Value.str("");
    if (n > @as(f64, @floatFromInt(it.budget.limits.max_string))) return it.throwError(.range_error, "string too long", .{});
    const k: usize = @intFromFloat(n);
    try it.checkString(s.len * k);
    try it.step(s.len * k / 64 + 1);
    const out = try it.a.alloc(u8, s.len * k);
    for (0..k) |j| @memcpy(out[j * s.len ..][0..s.len], s);
    return Value.str(out);
}

/// IsRegExp (ES2015 7.2.8).
pub fn isRegExp(it: *Interp, v: Value) Err!bool {
    if (v != .object) return false;
    const m = try it.get(v.object, I.Key.sym(.match));
    if (m != .undefined) return Interp.toBoolean(m);
    return v.object.class == .regexp;
}

fn searchArg(it: *Interp, c: *const Call) Err![]const u8 {
    if (try isRegExp(it, c.arg(0))) return it.throwError(.type_error, "the search string cannot be a regular expression", .{});
    return it.toString(c.arg(0));
}

/// The byte offset of code unit `pos` (clamped to the string).
fn offsetOf(it: *Interp, s: []const u8, pos: f64) Err!usize {
    const len = try it.unitLength(s);
    const p: usize = if (pos <= 0) 0 else if (pos >= @as(f64, @floatFromInt(len))) len else @intFromFloat(pos);
    return (try it.unitOffset(s, p)) orelse s.len;
}

fn startsWith(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const needle = try searchArg(it, c);
    const off = try offsetOf(it, s, try it.toInteger(c.arg(1)));
    try it.step(needle.len / 64);
    return Value.bool_(std.mem.startsWith(u8, s[off..], needle));
}

fn endsWith(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const needle = try searchArg(it, c);
    const end = if (c.arg(1) == .undefined) s.len else try offsetOf(it, s, try it.toInteger(c.arg(1)));
    try it.step(needle.len / 64);
    return Value.bool_(std.mem.endsWith(u8, s[0..end], needle));
}

fn includes(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const needle = try searchArg(it, c);
    const off = try offsetOf(it, s, try it.toInteger(c.arg(1)));
    try it.step((s.len + needle.len) / 64 + 1);
    return Value.bool_(ustr.find(s, needle, off) != null);
}

/// String.prototype.normalize(form).
fn normalize(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const f = if (c.arg(0) == .undefined) "NFC" else try it.toString(c.arg(0));
    const forms = [_]struct { []const u8, ustr.Form }{ .{ "NFC", .nfc }, .{ "NFD", .nfd }, .{ "NFKC", .nfkc }, .{ "NFKD", .nfkd } };
    const form = for (forms) |x| {
        if (std.mem.eql(u8, f, x[0])) break x[1];
    } else return it.throwError(.range_error, "the normalization form must be NFC, NFD, NFKC or NFKD", .{});
    try it.step(s.len / 16 + 1);
    const r = ustr.normalize(it.a, s, form, it.budget.limits.max_string) catch |e| switch (e) {
        error.TooLong => return it.throwError(.range_error, "string too long", .{}),
        error.OutOfMemory => return error.OutOfMemory,
    };
    try it.checkString(r.len);
    return Value.str(r);
}

pub fn iterator(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const o = try it.newObject(try it.intrinsic(.string_iterator_proto));
    o.data = .{ .string_iter = .{ .s = s } };
    return .{ .object = o };
}

pub fn iteratorNext(it: *Interp, c: *const Call) Err!Value {
    if (c.this != .object or c.this.object.data != .string_iter) return it.throwError(.type_error, "next called on an object that is not a string iterator", .{});
    const st = &c.this.object.data.string_iter;
    const s = st.s orelse return b_array.iterResult(it, .undefined, true);
    if (st.i >= s.len) {
        st.s = null;
        return b_array.iterResult(it, .undefined, true);
    }
    _, const n = ustr.cpAt(s, st.i);
    const v = Value.str(s[st.i .. st.i + n]);
    st.i += n;
    return b_array.iterResult(it, v, false);
}

fn fromCharCode(it: *Interp, c: *const Call) Err!Value {
    var out: std.ArrayList(u8) = .empty;
    for (c.args) |a| try ustr.appendUnit(it.a, &out, num.uint16(try it.toNumber(a)));
    return Value.str(ustr.fit(u8, it.a, &out));
}

/// The string `this` is (coercible to).
fn thisStr(it: *Interp, c: *const Call) Err![]const u8 {
    if (c.this == .undefined or c.this == .null) return it.throwError(.type_error, "String.prototype method called on null or undefined", .{});
    return it.toString(c.this);
}

fn valueOf(it: *Interp, c: *const Call) Err!Value {
    switch (c.this) {
        .string => return c.this,
        .object => |o| if (o.class == .string and o.data == .prim) return o.data.prim,
        else => {},
    }
    return it.throwError(.type_error, "not a String", .{});
}

fn charAt(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const pos = try it.toInteger(c.arg(0));
    if (pos < 0) return Value.str("");
    const u = (try it.unitAt(s, @intFromFloat(@min(pos, 1e15)))) orelse return Value.str("");
    return Value.str(try ustr.ofUnit(it.a, u));
}

fn charCodeAt(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const pos = try it.toInteger(c.arg(0));
    if (pos < 0) return Value.num(std.math.nan(f64));
    const u = (try it.unitAt(s, @intFromFloat(@min(pos, 1e15)))) orelse return Value.num(std.math.nan(f64));
    return Value.num(@floatFromInt(u));
}

fn concat(it: *Interp, c: *const Call) Err!Value {
    var s = try thisStr(it, c);
    for (c.args) |a| s = try it.concat(s, try it.toString(a));
    return Value.str(s);
}

fn clampPos(x: f64, len: usize) usize {
    if (!(x > 0)) return 0;
    return @intFromFloat(@min(x, @as(f64, @floatFromInt(len))));
}

fn indexOf(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const needle = try it.toString(c.arg(0));
    const pos = try it.toInteger(c.arg(1));
    const len = try it.unitLength(s);
    const start = clampPos(pos, len);
    try it.step((s.len + needle.len) / 64 + 1);
    if (needle.len == 0) return Value.num(@floatFromInt(start));
    const at = ustr.indexOf(s, needle, start) orelse return Value.num(-1);
    return Value.num(@floatFromInt(at));
}

fn lastIndexOf(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const needle = try it.toString(c.arg(0));
    const n = try it.toNumber(c.arg(1));
    const len = try it.unitLength(s);
    const pos: f64 = if (std.math.isNan(n)) std.math.inf(f64) else num.toInteger(n);
    const start = clampPos(pos, len);
    try it.step((s.len + needle.len) / 64 + 1);
    const nlen = try it.unitLength(needle);
    if (nlen > len) return Value.num(-1);
    const at = ustr.lastIndexOf(s, needle, @min(start, len - nlen)) orelse return Value.num(-1);
    return Value.num(@floatFromInt(at));
}

fn localeCompare(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const t = try it.toString(c.arg(0));
    try it.step((s.len + t.len) / 16 + 1);
    // Canonically equivalent strings are equal (ES5 15.5.4.9): compared
    // in Normalization Form D, by code unit.
    return Value.num(switch (std.mem.order(u8, try ustr.nfd(it.a, s), try ustr.nfd(it.a, t))) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    });
}

fn coercible(it: *Interp, c: *const Call) Err!void {
    if (c.this == .undefined or c.this == .null) return it.throwError(.type_error, "String.prototype method called on null or undefined", .{});
}

/// The argument's method at `w` (an object's only), if it has one.
fn delegate(it: *Interp, v: Value, comptime w: I.WellKnown) Err!?Value {
    if (v != .object) return null;
    return b_array.getMethod(it, v, I.Key.sym(w));
}

/// Invoke(RegExpCreate(regexp, flags), w, [s]).
fn viaRegExp(it: *Interp, regexp: Value, s: []const u8, comptime w: I.WellKnown) Err!Value {
    const rx = try R.regExpCreate(it, regexp, .undefined);
    const f = try it.get(rx, I.Key.sym(w));
    return it.call(f, .{ .object = rx }, &.{Value.str(s)});
}

fn match(it: *Interp, c: *const Call) Err!Value {
    try coercible(it, c);
    if (try delegate(it, c.arg(0), .match)) |m| return it.call(m, c.arg(0), &.{c.this});
    return viaRegExp(it, c.arg(0), try it.toString(c.this), .match);
}

fn replace(it: *Interp, c: *const Call) Err!Value {
    try coercible(it, c);
    if (try delegate(it, c.arg(0), .replace)) |m| return it.call(m, c.arg(0), &.{ c.this, c.arg(1) });
    const s = try it.toString(c.this);
    return R.replaceString(it, s, try it.toString(c.arg(0)), c.arg(1));
}

fn search(it: *Interp, c: *const Call) Err!Value {
    try coercible(it, c);
    if (try delegate(it, c.arg(0), .search)) |m| return it.call(m, c.arg(0), &.{c.this});
    return viaRegExp(it, c.arg(0), try it.toString(c.this), .search);
}

fn split(it: *Interp, c: *const Call) Err!Value {
    try coercible(it, c);
    if (try delegate(it, c.arg(0), .split)) |m| return it.call(m, c.arg(0), &.{ c.this, c.arg(1) });
    return R.splitString(it, try it.toString(c.this), c.arg(0), c.arg(1));
}

/// A relative position (negative from the end) clamped to 0..len.
fn relPos(it: *Interp, v: Value, len: usize, default: usize) Err!usize {
    if (v == .undefined) return default;
    const x = try it.toInteger(v);
    const l: f64 = @floatFromInt(len);
    if (x < 0) return @intFromFloat(@max(l + x, 0));
    return @intFromFloat(@min(x, l));
}

fn slice(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const len = try it.unitLength(s);
    const from = try relPos(it, c.arg(0), len, 0);
    const to = try relPos(it, c.arg(1), len, len);
    return Value.str(try it.unitSlice(s, from, to));
}

fn substring(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const len = try it.unitLength(s);
    const a = clampPos(try it.toInteger(c.arg(0)), len);
    const b = if (c.arg(1) == .undefined) len else clampPos(try it.toInteger(c.arg(1)), len);
    return Value.str(try it.unitSlice(s, @min(a, b), @max(a, b)));
}

fn substr(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const len = try it.unitLength(s);
    const start = try relPos(it, c.arg(0), len, 0);
    const l: f64 = if (c.arg(1) == .undefined) std.math.inf(f64) else try it.toInteger(c.arg(1));
    const n = @min(@max(l, 0), @as(f64, @floatFromInt(len - start)));
    if (n <= 0) return Value.str("");
    return Value.str(try it.unitSlice(s, start, start + @as(usize, @intFromFloat(n))));
}

fn toLowerCase(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    try it.step(s.len / 64 + 1);
    return Value.str(try ustr.changeCase(it.a, s, false));
}

fn toUpperCase(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    try it.step(s.len / 64 + 1);
    const r = try ustr.changeCase(it.a, s, true);
    try it.checkString(r.len);
    return Value.str(r);
}

fn trim(it: *Interp, c: *const Call) Err!Value {
    return trimmed(it, try thisStr(it, c), true, true);
}

fn trimLeft(it: *Interp, c: *const Call) Err!Value {
    return trimmed(it, try thisStr(it, c), true, false);
}

fn trimRight(it: *Interp, c: *const Call) Err!Value {
    return trimmed(it, try thisStr(it, c), false, true);
}

/// The blanks read are counted.
fn trimmed(it: *Interp, s: []const u8, front: bool, back: bool) Err!Value {
    const r = ustr.trim(s, front, back);
    try it.chargeBytes(s.len - r.len);
    return Value.str(r);
}
