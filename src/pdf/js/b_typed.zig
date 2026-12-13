//! Typed arrays (ES2015 22.2, with today's semantics): %TypedArray%,
//! its prototype, the nine constructors, and the integer-indexed exotic
//! behaviour of their objects (the hooks of interp.zig call in here).
//! ArrayBuffer and DataView are in b_buffer.zig.

const std = @import("std");
const num = @import("num.zig");
const I = @import("interp.zig");
const B = @import("builtins.zig");
const exec = @import("exec.zig");
const b_array = @import("b_array.zig");
const b_buffer = @import("b_buffer.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Err = I.Err;
const Key = I.Key;
const Desc = I.Desc;
const Attrs = I.Attrs;
const Intrinsic = I.Intrinsic;
const Kind = b_buffer.Kind;
const method = B.method;

const kinds = std.enums.values(Kind);

// The integer-indexed exotic object

/// CanonicalNumericIndexString of a key: the number it is, if it is the
/// text of one (or "-0").
pub fn numericIndex(key: Key) ?f64 {
    switch (key) {
        .idx => |i| return @floatFromInt(i),
        .str => |s| {
            if (s.len == 0 or s.len > 40) return null;
            const ch = s[0];
            if (!(ch >= '0' and ch <= '9') and ch != '-' and ch != 'I' and ch != 'N') return null;
            if (std.mem.eql(u8, s, "-0")) return -0.0;
            const n = num.stringToNumber(s);
            // ToString(n) == s, in a buffer of this frame (not kept).
            var buf: [512]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buf);
            const back = num.toString(fba.allocator(), n) catch return null;
            return if (std.mem.eql(u8, back, s)) n else null;
        },
    }
}

pub fn isDetached(o: *const Object) bool {
    return o.data.typed_array.buffer.data.array_buffer.detached;
}

/// [[ArrayLength]], 0 once the buffer is detached.
pub fn lengthOf(o: *const Object) usize {
    return if (isDetached(o)) 0 else o.data.typed_array.length;
}

/// IsValidIntegerIndex.
pub fn validIndex(o: *const Object, n: f64) bool {
    if (isDetached(o)) return false;
    if (@trunc(n) != n) return false;
    if (n == 0 and std.math.signbit(n)) return false;
    return n >= 0 and n < @as(f64, @floatFromInt(o.data.typed_array.length));
}

fn elemBytes(o: *const Object, i: usize) []u8 {
    const t = o.data.typed_array;
    const size = t.kind.size();
    return t.buffer.data.array_buffer.bytes[t.offset + i * size ..][0..size];
}

/// The element at a valid index.
pub fn getAt(o: *const Object, i: usize) f64 {
    return b_buffer.read(o.data.typed_array.kind, elemBytes(o, i), true);
}

pub fn setAt(o: *const Object, i: usize, x: f64) void {
    b_buffer.write(o.data.typed_array.kind, elemBytes(o, i), x, true);
}

/// Get of an index: the element, undefined past the end or detached.
fn getElem(o: *const Object, i: usize) Value {
    if (isDetached(o) or i >= o.data.typed_array.length) return .undefined;
    return Value.num(getAt(o, i));
}

/// [[GetOwnProperty]] of a numeric key.
pub fn ownElem(o: *const Object, n: f64) ?I.Own {
    if (!validIndex(o, n)) return null;
    return .{ .value = Value.num(getAt(o, @intFromFloat(n))), .attrs = Attrs.all };
}

/// TypedArraySetElement: the value is converted even when the index is
/// not valid.
pub fn setElem(it: *Interp, o: *Object, n: f64, v: Value) Err!void {
    const x = try it.toNumber(v);
    if (validIndex(o, n)) setAt(o, @intFromFloat(n), x);
}

/// Whether a set that found nothing on the chain from `p` stopped at a
/// typed array: a numeric key it has no element for, which [[Set]]
/// ignores.
pub fn stopsSet(p: *Object, key: Key) bool {
    var o: ?*Object = p;
    var n: usize = 0;
    while (o) |x| : (o = x.proto) {
        if (x.class == .typed_array) return numericIndex(key) != null;
        n += 1;
        if (n > 100_000) break;
    }
    return false;
}

/// [[DefineOwnProperty]] of a numeric key.
pub fn defineElem(it: *Interp, o: *Object, key: Key, n: f64, desc: Desc, throw: bool) Err!bool {
    if (!validIndex(o, n)) return it.reject(throw, key, "define");
    if (desc.configurable == false or desc.enumerable == false or desc.isAccessor() or desc.writable == false)
        return it.reject(throw, key, "redefine");
    if (desc.value) |v| try setElem(it, o, n, v);
    return true;
}

// Making typed arrays

fn ctorIntrinsic(k: Kind) Intrinsic {
    return switch (k) {
        .int8 => .Int8Array,
        .uint8 => .Uint8Array,
        .uint8c => .Uint8ClampedArray,
        .int16 => .Int16Array,
        .uint16 => .Uint16Array,
        .int32 => .Int32Array,
        .uint32 => .Uint32Array,
        .float32 => .Float32Array,
        .float64 => .Float64Array,
    };
}

fn protoIntrinsic(k: Kind) Intrinsic {
    return switch (k) {
        .int8 => .int8_array_proto,
        .uint8 => .uint8_array_proto,
        .uint8c => .uint8_clamped_array_proto,
        .int16 => .int16_array_proto,
        .uint16 => .uint16_array_proto,
        .int32 => .int32_array_proto,
        .uint32 => .uint32_array_proto,
        .float32 => .float32_array_proto,
        .float64 => .float64_array_proto,
    };
}

fn newTyped(it: *Interp, proto: *Object, k: Kind, buffer: *Object, offset: usize, length: usize) Err!*Object {
    const o = try it.newObject(proto);
    o.class = .typed_array;
    o.data = .{ .typed_array = .{ .buffer = buffer, .kind = k, .offset = offset, .length = length } };
    return o;
}

/// AllocateTypedArray with a length: a new buffer of zeros.
fn allocate(it: *Interp, proto: *Object, k: Kind, n: f64) Err!*Object {
    const buffer = try b_buffer.newBuffer(it, try it.intrinsic(.array_buffer_proto), n * @as(f64, @floatFromInt(k.size())));
    return newTyped(it, proto, k, buffer, 0, @intFromFloat(n));
}

/// An index key (lengths are below 2^32 - 1: buffers are capped).
fn idxKey(i: usize) Key {
    return .{ .idx = @intCast(i) };
}

fn ctorFn(comptime k: Kind) I.NativeFn {
    return struct {
        fn f(it: *Interp, c: *const Call) Err!Value {
            return construct(it, c, k);
        }
    }.f;
}

/// The typed array constructors (ES2015 22.2.4).
fn construct(it: *Interp, c: *const Call, k: Kind) Err!Value {
    const nt = c.new_target orelse return it.throwError(.type_error, "Constructor {s} requires 'new'", .{k.name()});
    const first = c.arg(0);
    if (first != .object) {
        const n = try b_buffer.toIndex(it, first);
        const proto = try it.protoFromCtor(nt, protoIntrinsic(k));
        return .{ .object = try allocate(it, proto, k, n) };
    }
    const proto = try it.protoFromCtor(nt, protoIntrinsic(k));
    const src = first.object;
    return .{ .object = switch (src.data) {
        .typed_array => try fromTyped(it, proto, k, src),
        .array_buffer => try fromBuffer(it, proto, k, src, c.arg(1), c.arg(2)),
        else => try fromObject(it, proto, k, src),
    } };
}

fn fromTyped(it: *Interp, proto: *Object, k: Kind, src: *Object) Err!*Object {
    if (isDetached(src)) return it.throwError(.type_error, "the source's ArrayBuffer is detached", .{});
    const len = src.data.typed_array.length;
    const o = try allocate(it, proto, k, @floatFromInt(len));
    if (src.data.typed_array.kind == k) {
        const n = len * k.size();
        const s = src.data.typed_array;
        @memcpy(o.data.typed_array.buffer.data.array_buffer.bytes[0..n], s.buffer.data.array_buffer.bytes[s.offset..][0..n]);
    } else for (0..len) |i| {
        if (i % 64 == 0) try it.step(1);
        setAt(o, i, getAt(src, i));
    }
    return o;
}

fn fromBuffer(it: *Interp, proto: *Object, k: Kind, buffer: *Object, off_v: Value, len_v: Value) Err!*Object {
    const size: f64 = @floatFromInt(k.size());
    const offset = try b_buffer.toIndex(it, off_v);
    if (@mod(offset, size) != 0) return it.throwError(.range_error, "the start offset of {s} must be a multiple of {d}", .{ k.name(), k.size() });
    const new_len: f64 = if (len_v != .undefined) try b_buffer.toIndex(it, len_v) else 0;
    if (b_buffer.isDetached(buffer)) return it.throwError(.type_error, "the ArrayBuffer is detached", .{});
    const buf_len: f64 = @floatFromInt(buffer.data.array_buffer.bytes.len);
    var byte_len: f64 = undefined;
    if (len_v == .undefined) {
        if (@mod(buf_len, size) != 0) return it.throwError(.range_error, "the byte length of {s} must be a multiple of {d}", .{ k.name(), k.size() });
        byte_len = buf_len - offset;
        if (byte_len < 0) return it.throwError(.range_error, "the start offset is past the end of the buffer", .{});
    } else {
        byte_len = new_len * size;
        if (offset + byte_len > buf_len) return it.throwError(.range_error, "the length is past the end of the buffer", .{});
    }
    return newTyped(it, proto, k, buffer, @intFromFloat(offset), @intFromFloat(byte_len / size));
}

/// The iterator of `v` its @@iterator `m` gives; arrays with the
/// built-in iteration directly.
fn iteratorFrom(it: *Interp, v: Value, m: Value) Err!exec.Iter {
    if (exec.isNative(m, b_array.values) and v == .object and v.object.class != .typed_array) {
        if (exec.isNative(try it.get(try it.intrinsic(.array_iterator_proto), .{ .str = "next" }), b_array.iteratorNext))
            return .{ .obj = v.object };
    }
    const r = try it.call(m, v, &.{});
    if (r != .object) return it.throwError(.type_error, "Symbol.iterator returned a non-object", .{});
    return .{ .iter = r.object, .next_fn = try it.get(r.object, .{ .str = "next" }) };
}

/// The values of an iterable (IterableToList).
fn listOf(it: *Interp, v: Value, m: Value) Err![]Value {
    var iter = try iteratorFrom(it, v, m);
    var list: std.ArrayList(Value) = .empty;
    while (try iter.next(it)) |x| {
        if (list.items.len >= it.budget.limits.max_array) return it.throwError(.range_error, "too many values", .{});
        try list.append(it.a, x);
    }
    return list.items;
}

fn fromObject(it: *Interp, proto: *Object, k: Kind, src: *Object) Err!*Object {
    const m = try it.get(src, Key.sym(.iterator));
    if (m != .undefined and m != .null) {
        if (!m.isCallable()) return it.throwError(.type_error, "Symbol.iterator is not a function", .{});
        const vals = try listOf(it, .{ .object = src }, m);
        const o = try allocate(it, proto, k, @floatFromInt(vals.len));
        for (vals, 0..) |v, i| {
            try it.step(1);
            try setElem(it, o, @floatFromInt(i), v);
        }
        return o;
    }
    const len = try it.toLength(try it.get(src, .{ .str = "length" }));
    const o = try allocate(it, proto, k, len);
    for (0..o.data.typed_array.length) |i| {
        try it.step(1);
        try setElem(it, o, @floatFromInt(i), try it.get(src, idxKey(i)));
    }
    return o;
}

/// ValidateTypedArray.
fn validate(it: *Interp, v: Value) Err!*Object {
    if (v != .object or v.object.data != .typed_array) return it.throwError(.type_error, "not a typed array", .{});
    if (isDetached(v.object)) return it.throwError(.type_error, "the typed array's ArrayBuffer is detached", .{});
    return v.object;
}

fn thisTyped(it: *Interp, c: *const Call) Err!*Object {
    return validate(it, c.this);
}

/// TypedArrayCreate: a typed array a constructor makes, at least as long
/// as a single length argument asks.
fn create(it: *Interp, ctor: *Object, args: []const Value) Err!*Object {
    const r = try it.construct(ctor, args);
    const o = try validate(it, r);
    if (args.len == 1 and args[0] == .number and @as(f64, @floatFromInt(o.data.typed_array.length)) < args[0].number)
        return it.throwError(.type_error, "the typed array made is too short", .{});
    return o;
}

/// TypedArraySpeciesCreate.
fn speciesCreate(it: *Interp, o: *Object, args: []const Value) Err!*Object {
    const ctor = try b_buffer.speciesCtor(it, o, ctorIntrinsic(o.data.typed_array.kind));
    return create(it, ctor, args);
}

// Set-up

pub fn setup(it: *Interp, which: Intrinsic, o: *Object) Err!void {
    switch (which) {
        .ArrayBuffer => b_buffer.ctor(o, b_buffer.construct, 1, "ArrayBuffer", &b_buffer.buffer_statics),
        .array_buffer_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_buffer.buffer_proto;
        },
        .DataView => b_buffer.ctor(o, b_buffer.constructView, 1, "DataView", &b_buffer.view_statics),
        .data_view_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_buffer.view_proto;
        },
        .TypedArray => b_buffer.ctor(o, constructAbstract, 0, "TypedArray", &ta_statics),
        .typed_array_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &ta_proto;
        },
        inline .Int8Array, .Uint8Array, .Uint8ClampedArray, .Int16Array, .Uint16Array, .Int32Array, .Uint32Array, .Float32Array, .Float64Array => |w| {
            const k = comptime kindOf(w, false);
            b_buffer.ctor(o, ctorFn(k), 3, k.name(), &(comptime kindStatics(k)));
            o.proto = try it.intrinsic(.TypedArray);
        },
        inline .int8_array_proto, .uint8_array_proto, .uint8_clamped_array_proto, .int16_array_proto, .uint16_array_proto, .int32_array_proto, .uint32_array_proto, .float32_array_proto, .float64_array_proto => |w| {
            const k = comptime kindOf(w, true);
            o.proto = try it.intrinsic(.typed_array_proto);
            o.lazy = &(comptime kindProto(k));
        },
        else => unreachable,
    }
}

fn kindOf(comptime w: Intrinsic, comptime is_proto: bool) Kind {
    for (kinds) |k| if ((if (is_proto) protoIntrinsic(k) else ctorIntrinsic(k)) == w) return k;
    unreachable;
}

fn kindStatics(comptime k: Kind) [2]Native {
    return .{ B.protoRef(protoIntrinsic(k)), B.constant("BYTES_PER_ELEMENT", @floatFromInt(k.size())) };
}

fn kindProto(comptime k: Kind) [2]Native {
    return .{ B.ctorRef(ctorIntrinsic(k)), B.constant("BYTES_PER_ELEMENT", @floatFromInt(k.size())) };
}

fn constructAbstract(it: *Interp, _: *const Call) Err!Value {
    return it.throwError(.type_error, "Abstract class TypedArray not directly constructable", .{});
}

// %TypedArray%

const ta_statics = [_]Native{
    B.protoRef(.typed_array_proto),
    method("from", from, 1),
    method("of", of, 0),
    B.species,
};

fn thisCtor(it: *Interp, c: *const Call) Err!*Object {
    if (c.this == .object and c.this.object.isCtor()) return c.this.object;
    return it.throwError(.type_error, "this is not a constructor", .{});
}

fn from(it: *Interp, c: *const Call) Err!Value {
    const ctor = try thisCtor(it, c);
    const mapfn = c.arg(1);
    const mapping = mapfn != .undefined;
    if (mapping and !mapfn.isCallable()) return it.throwError(.type_error, "the map function is not a function", .{});
    const src = c.arg(0);
    const m = try it.getV(src, Key.sym(.iterator));
    if (m != .undefined and m != .null) {
        if (!m.isCallable()) return it.throwError(.type_error, "Symbol.iterator is not a function", .{});
        const vals = try listOf(it, src, m);
        const o = try create(it, ctor, &.{Value.num(@floatFromInt(vals.len))});
        for (vals, 0..) |v, i| {
            try it.step(1);
            const x = if (mapping) try it.call(mapfn, c.arg(2), &.{ v, Value.num(@floatFromInt(i)) }) else v;
            try it.put(o, idxKey(i), x, true);
        }
        return .{ .object = o };
    }
    const like = try it.toObject(src);
    const len = try it.toLength(try it.get(like, .{ .str = "length" }));
    const o = try create(it, ctor, &.{Value.num(len)});
    var i: f64 = 0;
    while (i < len) : (i += 1) {
        try it.step(1);
        const key = try it.toKey(Value.num(i));
        const v = try it.get(like, key);
        const x = if (mapping) try it.call(mapfn, c.arg(2), &.{ v, Value.num(i) }) else v;
        try it.put(o, key, x, true);
    }
    return .{ .object = o };
}

fn of(it: *Interp, c: *const Call) Err!Value {
    const ctor = try thisCtor(it, c);
    const o = try create(it, ctor, &.{Value.num(@floatFromInt(c.args.len))});
    for (c.args, 0..) |v, i| {
        try it.step(1);
        try it.put(o, idxKey(i), v, true);
    }
    return .{ .object = o };
}

// %TypedArray%.prototype

const ta_proto = [_]Native{
    B.ctorRef(.TypedArray),
    .{ .name = "buffer", .get = getBuffer, .attrs = .{ .configurable = true } },
    .{ .name = "byteLength", .get = getByteLength, .attrs = .{ .configurable = true } },
    .{ .name = "byteOffset", .get = getByteOffset, .attrs = .{ .configurable = true } },
    .{ .name = "length", .get = getLength, .attrs = .{ .configurable = true } },
    method("copyWithin", copyWithin, 2),
    method("entries", entries, 0),
    method("every", every, 1),
    method("fill", fill, 1),
    method("filter", filter, 1),
    method("find", find, 1),
    method("findIndex", findIndex, 1),
    method("forEach", forEach, 1),
    method("indexOf", indexOf, 1),
    method("join", join, 1),
    method("keys", keys, 0),
    method("lastIndexOf", lastIndexOf, 1),
    method("map", map, 1),
    method("reduce", reduce, 1),
    method("reduceRight", reduceRight, 1),
    method("reverse", reverse, 0),
    method("set", set, 1),
    method("slice", slice, 2),
    method("some", some, 1),
    method("sort", sort, 1),
    method("subarray", subarray, 2),
    method("toLocaleString", toLocaleString, 0),
    // The same function as Array.prototype.toString.
    .{ .name = "toString", .value = struct {
        fn f(it: *Interp) Err!Value {
            return it.get(try it.intrinsic(.array_proto), Key.of("toString"));
        }
    }.f },
    method("values", values, 0),
    // The same function as values.
    .{ .name = I.WellKnown.iterator.key(), .value = struct {
        fn f(it: *Interp) Err!Value {
            return it.get(try it.intrinsic(.typed_array_proto), Key.of("values"));
        }
    }.f },
    .{ .name = I.WellKnown.toStringTag.key(), .fname = I.WellKnown.toStringTag.fname(), .get = getTag, .attrs = .{ .configurable = true } },
};

fn thisSlot(it: *Interp, c: *const Call) Err!*Object {
    if (c.this == .object and c.this.object.data == .typed_array) return c.this.object;
    return it.throwError(.type_error, "not a typed array", .{});
}

fn getBuffer(it: *Interp, c: *const Call) Err!Value {
    return .{ .object = (try thisSlot(it, c)).data.typed_array.buffer };
}

fn getByteLength(it: *Interp, c: *const Call) Err!Value {
    const o = try thisSlot(it, c);
    return Value.num(@floatFromInt(lengthOf(o) * o.data.typed_array.kind.size()));
}

fn getByteOffset(it: *Interp, c: *const Call) Err!Value {
    const o = try thisSlot(it, c);
    return Value.num(if (isDetached(o)) 0 else @floatFromInt(o.data.typed_array.offset));
}

fn getLength(it: *Interp, c: *const Call) Err!Value {
    return Value.num(@floatFromInt(lengthOf(try thisSlot(it, c))));
}

fn getTag(_: *Interp, c: *const Call) Err!Value {
    if (c.this == .object and c.this.object.data == .typed_array) return Value.str(c.this.object.data.typed_array.kind.name());
    return .undefined;
}

fn lenF(o: *const Object) f64 {
    return @floatFromInt(lengthOf(o));
}

fn callbackArg(it: *Interp, c: *const Call) Err!Value {
    const f = c.arg(0);
    if (!f.isCallable()) return it.throwError(.type_error, "the callback is not a function", .{});
    return f;
}

fn copyWithin(it: *Interp, c: *const Call) Err!Value {
    const o = try thisTyped(it, c);
    const len = lenF(o);
    const to = try b_buffer.relative(it, c.arg(0), len, 0);
    const start = try b_buffer.relative(it, c.arg(1), len, 0);
    const final = try b_buffer.relative(it, c.arg(2), len, len);
    const count = @min(final - start, len - to);
    if (count > 0) {
        if (isDetached(o)) return it.throwError(.type_error, "the typed array's ArrayBuffer is detached", .{});
        const t = o.data.typed_array;
        const size = t.kind.size();
        const bytes = t.buffer.data.array_buffer.bytes;
        const n = @as(usize, @intFromFloat(count)) * size;
        const dst = t.offset + @as(usize, @intFromFloat(to)) * size;
        const src = t.offset + @as(usize, @intFromFloat(start)) * size;
        try it.step(n / 64 + 1);
        if (dst <= src) std.mem.copyForwards(u8, bytes[dst..][0..n], bytes[src..][0..n]) else std.mem.copyBackwards(u8, bytes[dst..][0..n], bytes[src..][0..n]);
    }
    return .{ .object = o };
}

fn iterator(it: *Interp, c: *const Call, kind: I.IterKind) Err!Value {
    const o = try thisTyped(it, c);
    const r = try it.newObject(try it.intrinsic(.array_iterator_proto));
    r.data = .{ .array_iter = .{ .target = o, .kind = kind } };
    return .{ .object = r };
}

fn entries(it: *Interp, c: *const Call) Err!Value {
    return iterator(it, c, .entries);
}

fn keys(it: *Interp, c: *const Call) Err!Value {
    return iterator(it, c, .keys);
}

fn values(it: *Interp, c: *const Call) Err!Value {
    return iterator(it, c, .values);
}

const Test = enum { every, some, find, find_index, for_each };

fn loop(it: *Interp, c: *const Call, comptime what: Test) Err!Value {
    const o = try thisTyped(it, c);
    const len = lengthOf(o);
    const f = try callbackArg(it, c);
    for (0..len) |i| {
        try it.step(1);
        const v = getElem(o, i);
        const r = try it.call(f, c.arg(1), &.{ v, Value.num(@floatFromInt(i)), .{ .object = o } });
        const t = Interp.toBoolean(r);
        switch (what) {
            .every => if (!t) return Value.bool_(false),
            .some => if (t) return Value.bool_(true),
            .find => if (t) return v,
            .find_index => if (t) return Value.num(@floatFromInt(i)),
            .for_each => {},
        }
    }
    return switch (what) {
        .every => Value.bool_(true),
        .some => Value.bool_(false),
        .find, .for_each => .undefined,
        .find_index => Value.num(-1),
    };
}

fn every(it: *Interp, c: *const Call) Err!Value {
    return loop(it, c, .every);
}

fn some(it: *Interp, c: *const Call) Err!Value {
    return loop(it, c, .some);
}

fn find(it: *Interp, c: *const Call) Err!Value {
    return loop(it, c, .find);
}

fn findIndex(it: *Interp, c: *const Call) Err!Value {
    return loop(it, c, .find_index);
}

fn forEach(it: *Interp, c: *const Call) Err!Value {
    return loop(it, c, .for_each);
}

fn fill(it: *Interp, c: *const Call) Err!Value {
    const o = try thisTyped(it, c);
    const len = lenF(o);
    const x = try it.toNumber(c.arg(0));
    const start = try b_buffer.relative(it, c.arg(1), len, 0);
    const final = try b_buffer.relative(it, c.arg(2), len, len);
    if (isDetached(o)) return it.throwError(.type_error, "the typed array's ArrayBuffer is detached", .{});
    var i: usize = @intFromFloat(start);
    const end: usize = @intFromFloat(@max(final, start));
    try it.step((end - i) / 16 + 1);
    while (i < end) : (i += 1) setAt(o, i, x);
    return .{ .object = o };
}

fn filter(it: *Interp, c: *const Call) Err!Value {
    const o = try thisTyped(it, c);
    const len = lengthOf(o);
    const f = try callbackArg(it, c);
    var kept: std.ArrayList(Value) = .empty;
    for (0..len) |i| {
        try it.step(1);
        const v = getElem(o, i);
        if (Interp.toBoolean(try it.call(f, c.arg(1), &.{ v, Value.num(@floatFromInt(i)), .{ .object = o } })))
            try kept.append(it.a, v);
    }
    const a = try speciesCreate(it, o, &.{Value.num(@floatFromInt(kept.items.len))});
    for (kept.items, 0..) |v, i| try setElem(it, a, @floatFromInt(i), v);
    return .{ .object = a };
}

fn indexOf(it: *Interp, c: *const Call) Err!Value {
    const o = try thisTyped(it, c);
    const len = lenF(o);
    if (len == 0) return Value.num(-1);
    const n = try it.toInteger(c.arg(1));
    if (n == std.math.inf(f64)) return Value.num(-1);
    var k: f64 = if (n >= 0) n else @max(len + n, 0);
    while (k < len) : (k += 1) {
        try it.step(1);
        const i: usize = @intFromFloat(k);
        if (!validIndex(o, k)) continue;
        if (I.strictEquals(c.arg(0), Value.num(getAt(o, i)))) return Value.num(k);
    }
    return Value.num(-1);
}

fn lastIndexOf(it: *Interp, c: *const Call) Err!Value {
    const o = try thisTyped(it, c);
    const len = lenF(o);
    if (len == 0) return Value.num(-1);
    const n = if (c.args.len > 1) try it.toInteger(c.args[1]) else len - 1;
    if (n == -std.math.inf(f64)) return Value.num(-1);
    var k: f64 = if (n >= 0) @min(n, len - 1) else len + n;
    while (k >= 0) : (k -= 1) {
        try it.step(1);
        if (!validIndex(o, k)) continue;
        if (I.strictEquals(c.arg(0), Value.num(getAt(o, @intFromFloat(k))))) return Value.num(k);
    }
    return Value.num(-1);
}

fn join(it: *Interp, c: *const Call) Err!Value {
    const o = try thisTyped(it, c);
    const len = lengthOf(o);
    const sep = if (c.arg(0) == .undefined) "," else try it.toString(c.arg(0));
    var out: std.ArrayList(u8) = .empty;
    for (0..len) |i| {
        try it.step(1);
        if (i > 0) try out.appendSlice(it.a, sep);
        const v = getElem(o, i);
        if (v != .undefined) try out.appendSlice(it.a, try num.toString(it.a, v.number));
        try it.checkString(out.items.len);
    }
    return Value.str(out.items);
}

fn map(it: *Interp, c: *const Call) Err!Value {
    const o = try thisTyped(it, c);
    const len = lengthOf(o);
    const f = try callbackArg(it, c);
    const a = try speciesCreate(it, o, &.{Value.num(@floatFromInt(len))});
    for (0..len) |i| {
        try it.step(1);
        const v = try it.call(f, c.arg(1), &.{ getElem(o, i), Value.num(@floatFromInt(i)), .{ .object = o } });
        try setElem(it, a, @floatFromInt(i), v);
    }
    return .{ .object = a };
}

fn reduceIn(it: *Interp, c: *const Call, right: bool) Err!Value {
    const o = try thisTyped(it, c);
    const len = lengthOf(o);
    const f = try callbackArg(it, c);
    if (len == 0 and c.args.len < 2) return it.throwError(.type_error, "reduce of an empty typed array with no initial value", .{});
    var acc: Value = undefined;
    var k: usize = 0;
    if (c.args.len >= 2) {
        acc = c.args[1];
    } else {
        acc = getElem(o, if (right) len - 1 else 0);
        k = 1;
    }
    while (k < len) : (k += 1) {
        try it.step(1);
        const i = if (right) len - 1 - k else k;
        acc = try it.call(f, .undefined, &.{ acc, getElem(o, i), Value.num(@floatFromInt(i)), .{ .object = o } });
    }
    return acc;
}

fn reduce(it: *Interp, c: *const Call) Err!Value {
    return reduceIn(it, c, false);
}

fn reduceRight(it: *Interp, c: *const Call) Err!Value {
    return reduceIn(it, c, true);
}

fn reverse(it: *Interp, c: *const Call) Err!Value {
    const o = try thisTyped(it, c);
    const len = lengthOf(o);
    try it.step(len / 16 + 1);
    var lo: usize = 0;
    var hi: usize = len;
    while (lo + 1 < hi) {
        hi -= 1;
        const x = getAt(o, lo);
        setAt(o, lo, getAt(o, hi));
        setAt(o, hi, x);
        lo += 1;
    }
    return .{ .object = o };
}

/// %TypedArray%.prototype.set(source, offset).
fn set(it: *Interp, c: *const Call) Err!Value {
    const target = try thisSlot(it, c);
    const off = try it.toInteger(c.arg(1));
    if (off < 0) return it.throwError(.range_error, "the offset is negative", .{});
    const src = c.arg(0);
    if (src == .object and src.object.data == .typed_array) {
        try setFromTyped(it, target, off, src.object);
    } else try setFromArrayLike(it, target, off, src);
    return .undefined;
}

fn setFromTyped(it: *Interp, target: *Object, off: f64, src: *Object) Err!void {
    if (isDetached(target)) return it.throwError(.type_error, "the typed array's ArrayBuffer is detached", .{});
    if (isDetached(src)) return it.throwError(.type_error, "the source's ArrayBuffer is detached", .{});
    const t = target.data.typed_array;
    const s = src.data.typed_array;
    if (@as(f64, @floatFromInt(s.length)) + off > @as(f64, @floatFromInt(t.length))) return it.throwError(.range_error, "the source is too long", .{});
    const at: usize = @intFromFloat(off);
    try it.step(s.length / 16 + 1);
    if (s.kind == t.kind) {
        const size = t.kind.size();
        const n = s.length * size;
        const dst = t.buffer.data.array_buffer.bytes[t.offset + at * size ..][0..n];
        const from_bytes = s.buffer.data.array_buffer.bytes[s.offset..][0..n];
        if (@intFromPtr(dst.ptr) <= @intFromPtr(from_bytes.ptr)) std.mem.copyForwards(u8, dst, from_bytes) else std.mem.copyBackwards(u8, dst, from_bytes);
        return;
    }
    // Different types: the source read first when the two share a buffer.
    const vals = try it.a.alloc(f64, s.length);
    for (vals, 0..) |*x, i| x.* = getAt(src, i);
    for (vals, 0..) |x, i| setAt(target, at + i, x);
}

fn setFromArrayLike(it: *Interp, target: *Object, off: f64, src_v: Value) Err!void {
    if (isDetached(target)) return it.throwError(.type_error, "the typed array's ArrayBuffer is detached", .{});
    const tlen: f64 = @floatFromInt(target.data.typed_array.length);
    const src = try it.toObject(src_v);
    const slen = try it.toLength(try it.get(src, .{ .str = "length" }));
    if (slen + off > tlen) return it.throwError(.range_error, "the source is too long", .{});
    const n: usize = @intFromFloat(slen);
    for (0..n) |k| {
        try it.step(1);
        const v = try it.get(src, idxKey(k));
        try setElem(it, target, off + @as(f64, @floatFromInt(k)), v);
    }
}

fn slice(it: *Interp, c: *const Call) Err!Value {
    const o = try thisTyped(it, c);
    const len = lenF(o);
    const start = try b_buffer.relative(it, c.arg(0), len, 0);
    var final = try b_buffer.relative(it, c.arg(1), len, len);
    var count = @max(final - start, 0);
    const a = try speciesCreate(it, o, &.{Value.num(count)});
    if (count > 0) {
        if (isDetached(o)) return it.throwError(.type_error, "the typed array's ArrayBuffer is detached", .{});
        final = @min(final, lenF(o));
        count = @max(final - start, 0);
        const from_i: usize = @intFromFloat(start);
        const n: usize = @intFromFloat(count);
        try it.step(n / 16 + 1);
        const s = o.data.typed_array;
        const t = a.data.typed_array;
        if (s.kind == t.kind) {
            // Byte by byte, forwards, as the specification copies.
            const size = s.kind.size();
            const sb = s.buffer.data.array_buffer.bytes;
            const tb = t.buffer.data.array_buffer.bytes;
            const si = s.offset + from_i * size;
            for (0..n * size) |j| tb[t.offset + j] = sb[si + j];
        } else for (0..n) |j| try setElem(it, a, @floatFromInt(j), getElem(o, from_i + j));
    }
    return .{ .object = a };
}

fn compare(it: *Interp, cmp: Value, x: f64, y: f64) Err!f64 {
    if (cmp != .undefined) {
        const v = try it.toNumber(try it.call(cmp, .undefined, &.{ Value.num(x), Value.num(y) }));
        return if (std.math.isNan(v)) 0 else v;
    }
    return order(x, y);
}

/// The default order: numbers ascending, -0 before +0, NaN last.
fn order(x: f64, y: f64) f64 {
    if (std.math.isNan(x)) return if (std.math.isNan(y)) 0 else 1;
    if (std.math.isNan(y)) return -1;
    if (x < y) return -1;
    if (x > y) return 1;
    if (x == 0 and y == 0) {
        const sx = std.math.signbit(x);
        const sy = std.math.signbit(y);
        if (sx and !sy) return -1;
        if (!sx and sy) return 1;
    }
    return 0;
}

/// A stable merge sort whose comparisons may throw.
fn mergeSort(it: *Interp, v: []f64, cmp: Value) Err!void {
    if (v.len < 2) return;
    const tmp = try it.a.alloc(f64, v.len);
    var width: usize = 1;
    var src = v;
    var dst = tmp;
    while (width < v.len) : (width *= 2) {
        var lo: usize = 0;
        while (lo < v.len) : (lo += 2 * width) {
            const mid = @min(lo + width, v.len);
            const hi = @min(lo + 2 * width, v.len);
            var i = lo;
            var j = mid;
            var k = lo;
            while (k < hi) : (k += 1) {
                try it.step(1);
                if (i < mid and (j >= hi or try compare(it, cmp, src[i], src[j]) <= 0)) {
                    dst[k] = src[i];
                    i += 1;
                } else {
                    dst[k] = src[j];
                    j += 1;
                }
            }
        }
        const t = src;
        src = dst;
        dst = t;
    }
    if (src.ptr != v.ptr) @memcpy(v, src);
}

fn sort(it: *Interp, c: *const Call) Err!Value {
    const cmp = c.arg(0);
    if (cmp != .undefined and !cmp.isCallable()) return it.throwError(.type_error, "the comparison function is not a function", .{});
    const o = try thisTyped(it, c);
    const len = lengthOf(o);
    if (cmp == .undefined) {
        // The default order cannot throw or detach: sort in place.
        try it.step(len * (std.math.log2_int_ceil(usize, len + 1) + 1) / 16 + 1);
        const Ctx = struct {
            o: *Object,
            pub fn lessThan(ctx: @This(), i: usize, j: usize) bool {
                return order(getAt(ctx.o, i), getAt(ctx.o, j)) < 0;
            }
            pub fn swap(ctx: @This(), i: usize, j: usize) void {
                const x = getAt(ctx.o, i);
                setAt(ctx.o, i, getAt(ctx.o, j));
                setAt(ctx.o, j, x);
            }
        };
        std.sort.pdqContext(0, len, Ctx{ .o = o });
        return .{ .object = o };
    }
    const vals = try it.a.alloc(f64, len);
    for (vals, 0..) |*x, i| x.* = getAt(o, i);
    try mergeSort(it, vals, cmp);
    // The comparisons may have detached the buffer: writes then do nothing.
    for (vals, 0..) |x, i| if (validIndex(o, @floatFromInt(i))) setAt(o, i, x);
    return .{ .object = o };
}

fn subarray(it: *Interp, c: *const Call) Err!Value {
    const o = try thisSlot(it, c);
    const t = o.data.typed_array;
    const len = lenF(o);
    const begin = try b_buffer.relative(it, c.arg(0), len, 0);
    const end = try b_buffer.relative(it, c.arg(1), len, len);
    const new_len = @max(end - begin, 0);
    const begin_byte = @as(f64, @floatFromInt(t.offset)) + begin * @as(f64, @floatFromInt(t.kind.size()));
    return .{ .object = try speciesCreate(it, o, &.{ .{ .object = t.buffer }, Value.num(begin_byte), Value.num(new_len) }) };
}

fn toLocaleString(it: *Interp, c: *const Call) Err!Value {
    const o = try thisTyped(it, c);
    const len = lengthOf(o);
    var out: std.ArrayList(u8) = .empty;
    for (0..len) |i| {
        try it.step(1);
        if (i > 0) try out.append(it.a, ',');
        const v = getElem(o, i);
        if (v == .undefined) continue;
        const f = try it.getV(v, .{ .str = "toLocaleString" });
        if (!f.isCallable()) return it.throwError(.type_error, "toLocaleString is not a function", .{});
        try out.appendSlice(it.a, try it.toString(try it.call(f, v, &.{})));
        try it.checkString(out.items.len);
    }
    return Value.str(out.items);
}
