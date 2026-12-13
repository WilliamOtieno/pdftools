//! String and String.prototype.

const std = @import("std");
const num = @import("num.zig");
const ustr = @import("str.zig");
const I = @import("interp.zig");
const B = @import("builtins.zig");
const R = @import("b_regexp.zig");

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
};

pub fn construct(it: *Interp, c: *const Call) Err!Value {
    const s = Value.str(if (c.args.len == 0) "" else try it.toString(c.arg(0)));
    if (c.new_target == null) return s;
    return .{ .object = try it.toObject(s) };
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
    const len = it.unitLength(s);
    const start = clampPos(pos, len);
    try it.step(s.len / 64 + 1);
    if (needle.len == 0) return Value.num(@floatFromInt(start));
    const at = ustr.indexOf(s, needle, start) orelse return Value.num(-1);
    return Value.num(@floatFromInt(at));
}

fn lastIndexOf(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const needle = try it.toString(c.arg(0));
    const n = try it.toNumber(c.arg(1));
    const len = it.unitLength(s);
    const pos: f64 = if (std.math.isNan(n)) std.math.inf(f64) else num.toInteger(n);
    const start = clampPos(pos, len);
    try it.step(s.len / 64 + 1);
    const nlen = it.unitLength(needle);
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

fn match(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    return R.match(it, s, c.arg(0));
}

fn replace(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    return R.replace(it, s, c.arg(0), c.arg(1));
}

fn search(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    return R.search(it, s, c.arg(0));
}

fn split(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    return R.split(it, s, c.arg(0), c.arg(1));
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
    const len = it.unitLength(s);
    const from = try relPos(it, c.arg(0), len, 0);
    const to = try relPos(it, c.arg(1), len, len);
    return Value.str(try it.unitSlice(s, from, to));
}

fn substring(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const len = it.unitLength(s);
    const a = clampPos(try it.toInteger(c.arg(0)), len);
    const b = if (c.arg(1) == .undefined) len else clampPos(try it.toInteger(c.arg(1)), len);
    return Value.str(try it.unitSlice(s, @min(a, b), @max(a, b)));
}

fn substr(it: *Interp, c: *const Call) Err!Value {
    const s = try thisStr(it, c);
    const len = it.unitLength(s);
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
    return Value.str(ustr.trim(try thisStr(it, c), true, true));
}

fn trimLeft(it: *Interp, c: *const Call) Err!Value {
    return Value.str(ustr.trim(try thisStr(it, c), true, false));
}

fn trimRight(it: *Interp, c: *const Call) Err!Value {
    return Value.str(ustr.trim(try thisStr(it, c), false, true));
}
