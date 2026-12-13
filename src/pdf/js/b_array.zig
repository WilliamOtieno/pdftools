//! Array and Array.prototype: the generic algorithms of the
//! specification, so they work on any array-like object.

const std = @import("std");
const num = @import("num.zig");
const ustr = @import("str.zig");
const I = @import("interp.zig");
const B = @import("builtins.zig");
const b_typed = @import("b_typed.zig");
const exec = @import("exec.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Key = I.Key;
const Err = I.Err;
const Attrs = I.Attrs;
const Desc = I.Desc;
const method = B.method;

pub const statics = [_]Native{
    B.protoRef(.array_proto),
    method("isArray", isArray, 1),
    method("from", arrayFrom, 1),
    method("of", of, 0),
    B.species,
};

pub const proto = [_]Native{
    B.ctorRef(.Array),
    method("toString", toString, 0),
    method("toLocaleString", toLocaleString, 0),
    method("concat", concat, 1),
    method("join", join, 1),
    method("pop", pop, 0),
    method("push", push, 1),
    method("reverse", reverse, 0),
    method("shift", shift, 0),
    method("slice", slice, 2),
    method("sort", sort, 1),
    method("splice", splice, 2),
    method("unshift", unshift, 1),
    method("indexOf", indexOf, 1),
    method("lastIndexOf", lastIndexOf, 1),
    method("every", every, 1),
    method("some", some, 1),
    method("forEach", forEach, 1),
    method("map", map, 1),
    method("filter", filter, 1),
    method("reduce", reduce, 1),
    method("reduceRight", reduceRight, 1),
    method("keys", keys, 0),
    method("values", values, 0),
    method("entries", entries, 0),
    method("find", find, 1),
    method("findIndex", findIndex, 1),
    method("fill", fill, 1),
    method("copyWithin", copyWithin, 2),
    // The same function as values.
    .{ .name = I.WellKnown.iterator.key(), .value = struct {
        fn f(it: *Interp) Err!Value {
            return it.get(try it.intrinsic(.array_proto), I.Key.of("values"));
        }
    }.f },
    .{ .name = I.WellKnown.unscopables.key(), .attrs = .{ .configurable = true }, .value = unscopables },
};

fn unscopables(it: *Interp) Err!Value {
    const o = try it.newObject(null);
    for ([_][]const u8{ "copyWithin", "entries", "fill", "find", "findIndex", "keys", "values" }) |n|
        _ = try o.props.add(it.a, .{ .key = n, .value = Value.bool_(true), .attrs = I.Attrs.all });
    return .{ .object = o };
}

/// %ArrayIteratorPrototype% (ES2015 22.1.5.2).
pub const iterator_proto = [_]Native{
    method("next", iteratorNext, 0),
    B.tag("Array Iterator"),
};

fn keys(it: *Interp, c: *const Call) Err!Value {
    return makeIterator(it, c, .keys);
}

pub fn values(it: *Interp, c: *const Call) Err!Value {
    return makeIterator(it, c, .values);
}

fn entries(it: *Interp, c: *const Call) Err!Value {
    return makeIterator(it, c, .entries);
}

fn makeIterator(it: *Interp, c: *const Call, kind: I.IterKind) Err!Value {
    const target = try it.toObject(c.this);
    const o = try it.newObject(try it.intrinsic(.array_iterator_proto));
    o.data = .{ .array_iter = .{ .target = target, .kind = kind } };
    return .{ .object = o };
}

pub fn iteratorNext(it: *Interp, c: *const Call) Err!Value {
    if (c.this != .object or c.this.object.data != .array_iter) return it.throwError(.type_error, "next called on an object that is not an array iterator", .{});
    const st = &c.this.object.data.array_iter;
    const o = st.target orelse return iterResult(it, .undefined, true);
    // The index before the length (a getter of it may call next).
    const i = st.i;
    const n: u32 = if (o.class == .typed_array) blk: {
        if (b_typed.isDetached(o)) return it.throwError(.type_error, "the typed array's ArrayBuffer is detached", .{});
        break :blk @intCast(b_typed.lengthOf(o));
    } else try it.lengthOf(o);
    if (i >= n) {
        st.target = null;
        return iterResult(it, .undefined, true);
    }
    st.i = i + 1;
    const v: Value = switch (st.kind) {
        .keys => Value.num(@floatFromInt(i)),
        .values => try it.get(o, .{ .idx = i }),
        .entries => blk: {
            const pair = [2]Value{ Value.num(@floatFromInt(i)), try it.get(o, .{ .idx = i }) };
            break :blk .{ .object = try it.newArray(&pair) };
        },
    };
    return iterResult(it, v, false);
}

/// CreateIterResultObject.
pub fn iterResult(it: *Interp, v: Value, done: bool) Err!Value {
    const o = try it.newPlain();
    _ = try o.props.add(it.a, .{ .key = "value", .value = v, .attrs = Attrs.all });
    _ = try o.props.add(it.a, .{ .key = "done", .value = Value.bool_(done), .attrs = Attrs.all });
    return .{ .object = o };
}

pub fn construct(it: *Interp, c: *const Call) Err!Value {
    // The prototype of the constructor `new` was applied to (a subclass;
    // Array's own is fixed, so not asked for).
    const sub: ?*Object = if (c.new_target) |nt| (if (nt != c.callee) try it.protoFromCtor(nt, .array_proto) else null) else null;
    var o: *Object = undefined;
    if (c.args.len == 1 and c.args[0] == .number) {
        const x = c.args[0].number;
        const n = num.uint32(x);
        if (@as(f64, @floatFromInt(n)) != x) return it.throwError(.range_error, "invalid array length", .{});
        o = try it.newArray(&.{});
        o.length = n;
    } else o = try it.newArray(c.args);
    if (sub) |p| o.proto = p;
    return .{ .object = o };
}

/// Construct(C, args) for Array.from and Array.of: an object.
fn constructFrom(it: *Interp, ctor: Value, args: []const Value) Err!*Object {
    const r = try it.construct(ctor.object, args);
    if (r != .object) return it.throwError(.type_error, "the constructor made no object", .{});
    return r.object;
}

fn isCtorValue(v: Value) bool {
    return v == .object and v.object.isCtor();
}

/// GetMethod(v, key): null for undefined or null.
pub fn getMethod(it: *Interp, v: Value, key: Key) Err!?Value {
    const f = try it.getV(v, key);
    if (f == .undefined or f == .null) return null;
    if (!f.isCallable()) return it.throwError(.type_error, "not a function", .{});
    return f;
}

/// GetIteratorFromMethod: an array whose iterator is the built-in one
/// directly, as exec.iterate does.
pub fn iteratorFrom(it: *Interp, v: Value, m: Value) Err!exec.Iter {
    if (exec.isNative(m, values)) {
        if (exec.isNative(try it.get(try it.intrinsic(.array_iterator_proto), .{ .str = "next" }), iteratorNext))
            return .{ .obj = try it.toObject(v) };
    }
    const r = try it.call(m, v, &.{});
    if (r != .object) return it.throwError(.type_error, "Symbol.iterator returned a non-object", .{});
    const f = try it.get(r.object, .{ .str = "next" });
    return .{ .iter = r.object, .next_fn = f };
}

/// Array.from(items, mapfn, thisArg).
fn arrayFrom(it: *Interp, c: *const Call) Err!Value {
    const items = c.arg(0);
    const mapfn = c.arg(1);
    const this_arg = c.arg(2);
    const mapping = mapfn != .undefined;
    if (mapping and !mapfn.isCallable()) return it.throwError(.type_error, "Array.from: the map function is not callable", .{});
    if (try getMethod(it, items, Key.sym(.iterator))) |m| {
        const a = if (isCtorValue(c.this)) try constructFrom(it, c.this, &.{}) else try newArrayOfLength(it, 0);
        var iter = try iteratorFrom(it, items, m);
        var k: f64 = 0;
        while (true) : (k += 1) {
            const next = (try iter.next(it)) orelse {
                try setLength(it, a, k);
                return .{ .object = a };
            };
            var v = next;
            if (mapping) v = it.call(mapfn, this_arg, &.{ v, Value.num(k) }) catch |e| return iter.closeOn(it, e);
            createAt(it, a, k, v) catch |e| return iter.closeOn(it, e);
        }
    }
    const al = try it.toObject(items);
    const len = try lengthOf(it, al);
    const a = if (isCtorValue(c.this)) try constructFrom(it, c.this, &.{Value.num(len)}) else try newArrayOfLength(it, len);
    var k: f64 = 0;
    while (k < len) : (k += 1) {
        try it.step(1);
        var v = try getAt(it, al, k);
        if (mapping) v = try it.call(mapfn, this_arg, &.{ v, Value.num(k) });
        try createAt(it, a, k, v);
    }
    try setLength(it, a, len);
    return .{ .object = a };
}

/// Array.of(...items).
fn of(it: *Interp, c: *const Call) Err!Value {
    const len: f64 = @floatFromInt(c.args.len);
    const a = if (isCtorValue(c.this)) try constructFrom(it, c.this, &.{Value.num(len)}) else try newArrayOfLength(it, len);
    for (c.args, 0..) |v, k| {
        try it.step(1);
        try createAt(it, a, @floatFromInt(k), v);
    }
    try setLength(it, a, len);
    return .{ .object = a };
}

fn isArray(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_(try it.isArray(c.arg(0)));
}

fn findIn(it: *Interp, c: *const Call, comptime index: bool) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    const f = try callbackArg(it, c);
    var k: f64 = 0;
    while (k < len) : (k += 1) {
        try it.step(1);
        const v = try getAt(it, o, k);
        if (Interp.toBoolean(try it.call(f, c.arg(1), &.{ v, Value.num(k), .{ .object = o } })))
            return if (index) Value.num(k) else v;
    }
    return if (index) Value.num(-1) else .undefined;
}

fn find(it: *Interp, c: *const Call) Err!Value {
    return findIn(it, c, false);
}

fn findIndex(it: *Interp, c: *const Call) Err!Value {
    return findIn(it, c, true);
}

fn fill(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    var k = try relative(it, c.arg(1), len, 0);
    const end = try relative(it, c.arg(2), len, len);
    while (k < end) : (k += 1) {
        try it.step(1);
        try putAt(it, o, k, c.arg(0));
    }
    return .{ .object = o };
}

fn copyWithin(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    var to = try relative(it, c.arg(0), len, 0);
    var fr = try relative(it, c.arg(1), len, 0);
    const end = try relative(it, c.arg(2), len, len);
    var count = @min(end - fr, len - to);
    var dir: f64 = 1;
    if (fr < to and to < fr + count) {
        dir = -1;
        fr += count - 1;
        to += count - 1;
    }
    while (count > 0) : (count -= 1) {
        try it.step(1);
        if (try hasAt(it, o, fr)) {
            try putAt(it, o, to, try getAt(it, o, fr));
        } else try deleteAt(it, o, to);
        fr += dir;
        to += dir;
    }
    return .{ .object = o };
}

// Helpers

/// The key of index `k` (any length up to 2^53 - 1).
pub fn keyAt(it: *Interp, k: f64) Err!Key {
    if (k < 4294967295.0) return .{ .idx = @intFromFloat(k) };
    return .{ .str = try num.toString(it.a, k) };
}

/// ToLength(o.length).
pub fn lengthOf(it: *Interp, o: *Object) Err!f64 {
    if (o.class == .array) return @floatFromInt(o.length);
    const x = try it.toInteger(try it.get(o, .{ .str = "length" }));
    if (x <= 0) return 0;
    return @min(x, 9007199254740991.0);
}

fn getAt(it: *Interp, o: *Object, k: f64) Err!Value {
    return it.get(o, try keyAt(it, k));
}

fn hasAt(it: *Interp, o: *Object, k: f64) Err!bool {
    if (o.class == .array and k < @as(f64, @floatFromInt(o.elems.items.len))) {
        if (o.elems.items[@intFromFloat(k)] != null) return true;
    }
    return it.hasProperty(o, try keyAt(it, k));
}

fn putAt(it: *Interp, o: *Object, k: f64, v: Value) Err!void {
    try it.put(o, try keyAt(it, k), v, true);
}

fn deleteAt(it: *Interp, o: *Object, k: f64) Err!void {
    _ = try it.delete(o, try keyAt(it, k), true);
}

/// CreateDataPropertyOrThrow.
fn createAt(it: *Interp, o: *Object, k: f64, v: Value) Err!void {
    _ = try it.defineOwn(o, try keyAt(it, k), Desc.data(v, Attrs.all), true);
}

fn setLength(it: *Interp, o: *Object, n: f64) Err!void {
    try it.put(o, .{ .str = "length" }, Value.num(n), true);
}

/// A relative index argument resolved against `len`.
fn relative(it: *Interp, v: Value, len: f64, default: f64) Err!f64 {
    if (v == .undefined) return default;
    const r = try it.toInteger(v);
    if (r < 0) return @max(len + r, 0);
    return @min(r, len);
}

fn callbackArg(it: *Interp, c: *const Call) Err!Value {
    const f = c.arg(0);
    if (!f.isCallable()) return it.throwError(.type_error, "callback is not a function", .{});
    return f;
}

/// ArraySpeciesCreate without species: the constructor of an array
/// is still read, and must be an object or undefined.
/// ArraySpeciesCreate (ES2015 9.4.2.3).
fn speciesCreate(it: *Interp, o: *Object, n: f64) Err!*Object {
    if (!try it.isArray(.{ .object = o })) return newArrayOfLength(it, n);
    var ctor = try it.get(o, .{ .str = "constructor" });
    if (ctor == .object) {
        ctor = try it.get(ctor.object, I.Key.sym(.species));
        if (ctor == .null) ctor = .undefined;
    }
    if (ctor == .undefined) return newArrayOfLength(it, n);
    if (ctor != .object or !ctor.object.isCtor()) return it.throwError(.type_error, "the species of an array is not a constructor", .{});
    const r = try it.construct(ctor.object, &.{Value.num(n)});
    if (r != .object) return it.throwError(.type_error, "the species constructor made no object", .{});
    return r.object;
}

fn isConcatSpreadable(it: *Interp, v: Value) Err!bool {
    if (v != .object) return false;
    const s = try it.get(v.object, I.Key.sym(.isConcatSpreadable));
    if (s != .undefined) return Interp.toBoolean(s);
    return it.isArray(v);
}

fn newArrayOfLength(it: *Interp, n: f64) Err!*Object {
    if (n > 4294967295.0) return it.throwError(.range_error, "invalid array length", .{});
    const o = try it.newArray(&.{});
    o.length = @intFromFloat(n);
    return o;
}

// Methods

fn toString(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const f = try it.get(o, .{ .str = "join" });
    if (f.isCallable()) return it.call(f, .{ .object = o }, &.{});
    return B.objectToString(it, .{ .object = o });
}

fn toLocaleString(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    var out: std.ArrayList(u8) = .empty;
    var k: f64 = 0;
    while (k < len) : (k += 1) {
        try it.step(1);
        if (k > 0) try out.append(it.a, ',');
        const e = try getAt(it, o, k);
        if (e == .undefined or e == .null) continue;
        const f = try it.getV(e, .{ .str = "toLocaleString" });
        if (!f.isCallable()) return it.throwError(.type_error, "toLocaleString is not a function", .{});
        try out.appendSlice(it.a, try it.toString(try it.call(f, e, &.{})));
        try it.checkString(out.items.len);
    }
    return Value.str(ustr.fit(u8, it.a, &out));
}

fn concat(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const a = try speciesCreate(it, o, 0);
    var n: f64 = 0;
    var i: usize = 0;
    while (i <= c.args.len) : (i += 1) {
        const e: Value = if (i == 0) .{ .object = o } else c.args[i - 1];
        if (try isConcatSpreadable(it, e)) {
            const eo = e.object;
            const len = try lengthOf(it, eo);
            if (n + len > 9007199254740991.0) return it.throwError(.type_error, "array too long", .{});
            var k: f64 = 0;
            while (k < len) : (k += 1) {
                try it.step(1);
                if (try hasAt(it, eo, k)) try createAt(it, a, n, try getAt(it, eo, k));
                n += 1;
            }
        } else {
            try createAt(it, a, n, e);
            n += 1;
        }
    }
    try setLength(it, a, n);
    return .{ .object = a };
}

fn join(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    const sep = if (c.arg(0) == .undefined) "," else try it.toString(c.arg(0));
    var out: std.ArrayList(u8) = .empty;
    var k: f64 = 0;
    while (k < len) : (k += 1) {
        try it.step(1);
        if (k > 0) try out.appendSlice(it.a, sep);
        const e = try getAt(it, o, k);
        if (e != .undefined and e != .null) try out.appendSlice(it.a, try it.toString(e));
        try it.checkString(out.items.len);
    }
    return Value.str(ustr.fit(u8, it.a, &out));
}

fn pop(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    if (len == 0) {
        try setLength(it, o, 0);
        return .undefined;
    }
    const e = try getAt(it, o, len - 1);
    try deleteAt(it, o, len - 1);
    try setLength(it, o, len - 1);
    return e;
}

fn push(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    var n = try lengthOf(it, o);
    if (n + @as(f64, @floatFromInt(c.args.len)) > 9007199254740991.0) return it.throwError(.type_error, "array too long", .{});
    for (c.args) |v| {
        try putAt(it, o, n, v);
        n += 1;
    }
    try setLength(it, o, n);
    return Value.num(n);
}

fn reverse(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    const middle = @floor(len / 2);
    var lower: f64 = 0;
    while (lower != middle) : (lower += 1) {
        try it.step(1);
        const upper = len - lower - 1;
        const lower_exists = try hasAt(it, o, lower);
        const lower_v = if (lower_exists) try getAt(it, o, lower) else Value.undefined;
        const upper_exists = try hasAt(it, o, upper);
        const upper_v = if (upper_exists) try getAt(it, o, upper) else Value.undefined;
        if (lower_exists and upper_exists) {
            try putAt(it, o, lower, upper_v);
            try putAt(it, o, upper, lower_v);
        } else if (upper_exists) {
            try putAt(it, o, lower, upper_v);
            try deleteAt(it, o, upper);
        } else if (lower_exists) {
            try deleteAt(it, o, lower);
            try putAt(it, o, upper, lower_v);
        }
    }
    return .{ .object = o };
}

fn shift(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    if (len == 0) {
        try setLength(it, o, 0);
        return .undefined;
    }
    const first = try getAt(it, o, 0);
    // A dense array: move the elements in one go.
    if (o.class == .array and !o.index_props and o.elems.items.len == o.length and o.length_writable and o.extensible and noneMissing(o)) {
        try it.step(o.elems.items.len / 8 + 1);
        _ = o.elems.orderedRemove(0);
        o.length -= 1;
        return first;
    }
    var k: f64 = 1;
    while (k < len) : (k += 1) {
        try it.step(1);
        if (try hasAt(it, o, k)) {
            try putAt(it, o, k - 1, try getAt(it, o, k));
        } else try deleteAt(it, o, k - 1);
    }
    try deleteAt(it, o, len - 1);
    try setLength(it, o, len - 1);
    return first;
}

fn noneMissing(o: *const Object) bool {
    for (o.elems.items) |e| if (e == null) return false;
    return true;
}

fn slice(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    var k = try relative(it, c.arg(0), len, 0);
    const final = try relative(it, c.arg(1), len, len);
    const a = try speciesCreate(it, o, @max(final - k, 0));
    var n: f64 = 0;
    while (k < final) : (k += 1) {
        try it.step(1);
        if (try hasAt(it, o, k)) try createAt(it, a, n, try getAt(it, o, k));
        n += 1;
    }
    try setLength(it, a, n);
    return .{ .object = a };
}

/// SortCompare (ES5 15.4.4.11): undefined last, then the comparator or
/// string order.
fn sortLess(it: *Interp, cmp: Value, x: Value, y: Value) Err!bool {
    if (x == .undefined) return false;
    if (y == .undefined) return true;
    try it.step(1);
    if (cmp != .undefined) {
        const r = try it.toNumber(try it.call(cmp, .undefined, &.{ x, y }));
        return r < 0;
    }
    const xs = try it.toString(x);
    const ys = try it.toString(y);
    return (try it.orderStr(xs, ys)) == .lt;
}

/// A stable merge sort whose comparisons may fail.
fn mergeSort(it: *Interp, cmp: Value, items: []Value, tmp: []Value) Err!void {
    if (items.len < 2) return;
    const mid = items.len / 2;
    try mergeSort(it, cmp, items[0..mid], tmp[0..mid]);
    try mergeSort(it, cmp, items[mid..], tmp[mid..]);
    @memcpy(tmp[0..items.len], items);
    var i: usize = 0;
    var j: usize = mid;
    var k: usize = 0;
    while (i < mid and j < items.len) : (k += 1) {
        if (try sortLess(it, cmp, tmp[j], tmp[i])) {
            items[k] = tmp[j];
            j += 1;
        } else {
            items[k] = tmp[i];
            i += 1;
        }
    }
    while (i < mid) : (i += 1) {
        items[k] = tmp[i];
        k += 1;
    }
    while (j < items.len) : (j += 1) {
        items[k] = tmp[j];
        k += 1;
    }
}

fn sort(it: *Interp, c: *const Call) Err!Value {
    const cmp = c.arg(0);
    if (cmp != .undefined and !cmp.isCallable()) return it.throwError(.type_error, "the comparison function must be a function", .{});
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    var items: std.ArrayList(Value) = .empty;
    var k: f64 = 0;
    while (k < len) : (k += 1) {
        try it.step(1);
        if (try hasAt(it, o, k)) try items.append(it.a, try getAt(it, o, k));
    }
    const tmp = try it.a.alloc(Value, items.items.len);
    try mergeSort(it, cmp, items.items, tmp);
    var i: f64 = 0;
    for (items.items) |v| {
        try putAt(it, o, i, v);
        i += 1;
    }
    while (i < len) : (i += 1) {
        try it.step(1);
        try deleteAt(it, o, i);
    }
    return .{ .object = o };
}

fn splice(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    const start = try relative(it, c.arg(0), len, 0);
    var insert: []const Value = &.{};
    var del: f64 = 0;
    if (c.args.len == 0) {
        del = 0;
    } else if (c.args.len == 1) {
        del = len - start;
    } else {
        insert = c.args[2..];
        del = @min(@max(try it.toInteger(c.args[1]), 0), len - start);
    }
    const items: f64 = @floatFromInt(insert.len);
    if (len + items - del > 9007199254740991.0) return it.throwError(.type_error, "array too long", .{});
    const a = try speciesCreate(it, o, del);
    var k: f64 = 0;
    while (k < del) : (k += 1) {
        try it.step(1);
        const from = start + k;
        if (try hasAt(it, o, from)) try createAt(it, a, k, try getAt(it, o, from));
    }
    try setLength(it, a, del);
    if (items < del) {
        k = start;
        while (k < len - del) : (k += 1) {
            try it.step(1);
            const from = k + del;
            const to = k + items;
            if (try hasAt(it, o, from)) {
                try putAt(it, o, to, try getAt(it, o, from));
            } else try deleteAt(it, o, to);
        }
        k = len;
        while (k > len - del + items) : (k -= 1) {
            try it.step(1);
            try deleteAt(it, o, k - 1);
        }
    } else if (items > del) {
        k = len - del;
        while (k > start) : (k -= 1) {
            try it.step(1);
            const from = k + del - 1;
            const to = k + items - 1;
            if (try hasAt(it, o, from)) {
                try putAt(it, o, to, try getAt(it, o, from));
            } else try deleteAt(it, o, to);
        }
    }
    for (insert, 0..) |v, i| try putAt(it, o, start + @as(f64, @floatFromInt(i)), v);
    try setLength(it, o, len - del + items);
    return .{ .object = a };
}

fn unshift(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    const n: f64 = @floatFromInt(c.args.len);
    if (n > 0) {
        if (len + n > 9007199254740991.0) return it.throwError(.type_error, "array too long", .{});
        var k = len;
        while (k > 0) : (k -= 1) {
            try it.step(1);
            const from = k - 1;
            const to = k + n - 1;
            if (try hasAt(it, o, from)) {
                try putAt(it, o, to, try getAt(it, o, from));
            } else try deleteAt(it, o, to);
        }
        for (c.args, 0..) |v, j| try putAt(it, o, @floatFromInt(j), v);
    }
    try setLength(it, o, len + n);
    return Value.num(len + n);
}

fn indexOf(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    if (len == 0) return Value.num(-1);
    var k: f64 = 0;
    if (c.args.len > 1) {
        const n = try it.toInteger(c.args[1]);
        if (n >= len) return Value.num(-1);
        k = if (n >= 0) n else @max(len + n, 0);
    }
    while (k < len) : (k += 1) {
        try it.step(1);
        if (try hasAt(it, o, k)) {
            if (try it.strictEq(try getAt(it, o, k), c.arg(0))) return Value.num(k);
        }
    }
    return Value.num(-1);
}

fn lastIndexOf(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    if (len == 0) return Value.num(-1);
    var k: f64 = len - 1;
    if (c.args.len > 1) {
        const n = try it.toInteger(c.args[1]);
        k = if (n >= 0) @min(n, len - 1) else len + n;
    }
    while (k >= 0) : (k -= 1) {
        try it.step(1);
        if (try hasAt(it, o, k)) {
            if (try it.strictEq(try getAt(it, o, k), c.arg(0))) return Value.num(k);
        }
    }
    return Value.num(-1);
}

const Iterate = enum { every, some, for_each, map, filter };

fn iterate(it: *Interp, c: *const Call, comptime kind: Iterate) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    const f = try callbackArg(it, c);
    const this = c.arg(1);
    var out: ?*Object = null;
    if (kind == .map) out = try speciesCreate(it, o, len);
    if (kind == .filter) out = try speciesCreate(it, o, 0);
    var to: f64 = 0;
    var k: f64 = 0;
    while (k < len) : (k += 1) {
        try it.step(1);
        if (!try hasAt(it, o, k)) continue;
        const v = try getAt(it, o, k);
        const r = try it.call(f, this, &.{ v, Value.num(k), .{ .object = o } });
        switch (kind) {
            .every => if (!Interp.toBoolean(r)) return Value.bool_(false),
            .some => if (Interp.toBoolean(r)) return Value.bool_(true),
            .for_each => {},
            .map => try createAt(it, out.?, k, r),
            .filter => if (Interp.toBoolean(r)) {
                try createAt(it, out.?, to, v);
                to += 1;
            },
        }
    }
    return switch (kind) {
        .every => Value.bool_(true),
        .some => Value.bool_(false),
        .for_each => .undefined,
        .map, .filter => .{ .object = out.? },
    };
}

fn every(it: *Interp, c: *const Call) Err!Value {
    return iterate(it, c, .every);
}
fn some(it: *Interp, c: *const Call) Err!Value {
    return iterate(it, c, .some);
}
fn forEach(it: *Interp, c: *const Call) Err!Value {
    return iterate(it, c, .for_each);
}
fn map(it: *Interp, c: *const Call) Err!Value {
    return iterate(it, c, .map);
}
fn filter(it: *Interp, c: *const Call) Err!Value {
    return iterate(it, c, .filter);
}

fn reduceImpl(it: *Interp, c: *const Call, right: bool) Err!Value {
    const o = try it.toObject(c.this);
    const len = try lengthOf(it, o);
    const f = try callbackArg(it, c);
    var k: f64 = if (right) len - 1 else 0;
    const step: f64 = if (right) -1 else 1;
    var acc: Value = undefined;
    if (c.args.len >= 2) {
        acc = c.args[1];
    } else {
        var found = false;
        while (k >= 0 and k < len) : (k += step) {
            try it.step(1);
            if (try hasAt(it, o, k)) {
                acc = try getAt(it, o, k);
                found = true;
                k += step;
                break;
            }
        }
        if (!found) return it.throwError(.type_error, "reduce of empty array with no initial value", .{});
    }
    while (k >= 0 and k < len) : (k += step) {
        try it.step(1);
        if (try hasAt(it, o, k)) {
            const v = try getAt(it, o, k);
            acc = try it.call(f, .undefined, &.{ acc, v, Value.num(k), .{ .object = o } });
        }
    }
    return acc;
}

fn reduce(it: *Interp, c: *const Call) Err!Value {
    return reduceImpl(it, c, false);
}

fn reduceRight(it: *Interp, c: *const Call) Err!Value {
    return reduceImpl(it, c, true);
}
