//! Binary data: ArrayBuffer and DataView (ES2015 24.1, 24.2, with
//! today's semantics), and the element types typed arrays share
//! (b_typed.zig). Elements are stored little-endian on every platform;
//! a DataView reads and writes either order.

const std = @import("std");
const num = @import("num.zig");
const I = @import("interp.zig");
const B = @import("builtins.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Err = I.Err;
const Key = I.Key;
const Intrinsic = I.Intrinsic;
const method = B.method;

/// An ArrayBuffer's data block. Detaching drops the bytes.
pub const Buffer = struct {
    bytes: []u8,
    detached: bool = false,
};

/// A typed array: a view of `length` elements of `kind` at byte
/// `offset` of an ArrayBuffer.
pub const TypedArray = struct {
    buffer: *Object,
    kind: Kind,
    offset: usize,
    length: usize,
};

/// A DataView: `length` bytes at `offset` of an ArrayBuffer.
pub const View = struct {
    buffer: *Object,
    offset: usize,
    length: usize,
};

/// The element types, in the order of their constructors.
pub const Kind = enum(u8) {
    int8,
    uint8,
    uint8c,
    int16,
    uint16,
    int32,
    uint32,
    float32,
    float64,

    pub fn size(k: Kind) usize {
        return switch (k) {
            .int8, .uint8, .uint8c => 1,
            .int16, .uint16 => 2,
            .int32, .uint32, .float32 => 4,
            .float64 => 8,
        };
    }

    /// The constructor's name.
    pub fn name(k: Kind) []const u8 {
        return switch (k) {
            .int8 => "Int8Array",
            .uint8 => "Uint8Array",
            .uint8c => "Uint8ClampedArray",
            .int16 => "Int16Array",
            .uint16 => "Uint16Array",
            .int32 => "Int32Array",
            .uint32 => "Uint32Array",
            .float32 => "Float32Array",
            .float64 => "Float64Array",
        };
    }
};

/// GetValueFromBuffer: an element at the start of `b`.
pub fn read(k: Kind, b: []const u8, little: bool) f64 {
    const e: std.builtin.Endian = if (little) .little else .big;
    return switch (k) {
        .int8 => @floatFromInt(@as(i8, @bitCast(b[0]))),
        .uint8, .uint8c => @floatFromInt(b[0]),
        .int16 => @floatFromInt(std.mem.readInt(i16, b[0..2], e)),
        .uint16 => @floatFromInt(std.mem.readInt(u16, b[0..2], e)),
        .int32 => @floatFromInt(std.mem.readInt(i32, b[0..4], e)),
        .uint32 => @floatFromInt(std.mem.readInt(u32, b[0..4], e)),
        .float32 => @floatCast(@as(f32, @bitCast(std.mem.readInt(u32, b[0..4], e)))),
        .float64 => @bitCast(std.mem.readInt(u64, b[0..8], e)),
    };
}

/// SetValueInBuffer: a number (already ToNumber'd) at the start of `b`,
/// with the conversion of its type.
pub fn write(k: Kind, b: []u8, x: f64, little: bool) void {
    const e: std.builtin.Endian = if (little) .little else .big;
    switch (k) {
        .int8, .uint8 => b[0] = @truncate(num.uint32(x)),
        .uint8c => b[0] = clampU8(x),
        .int16, .uint16 => std.mem.writeInt(u16, b[0..2], @truncate(num.uint32(x)), e),
        .int32, .uint32 => std.mem.writeInt(u32, b[0..4], num.uint32(x), e),
        .float32 => std.mem.writeInt(u32, b[0..4], @bitCast(@as(f32, @floatCast(x))), e),
        .float64 => std.mem.writeInt(u64, b[0..8], @bitCast(x), e),
    }
}

/// ToUint8Clamp: rounded half to even.
fn clampU8(x: f64) u8 {
    if (std.math.isNan(x) or x <= 0) return 0;
    if (x >= 255) return 255;
    const f = @floor(x);
    const fi: u8 = @intFromFloat(f);
    if (f + 0.5 < x) return fi + 1;
    if (x < f + 0.5) return fi;
    return if (fi % 2 == 1) fi + 1 else fi;
}

/// ToIndex (ES2017 7.1.22).
pub fn toIndex(it: *Interp, v: Value) Err!f64 {
    if (v == .undefined) return 0;
    const i = try it.toInteger(v);
    if (i < 0 or i > 9007199254740991.0) return it.throwError(.range_error, "invalid index", .{});
    return i;
}

/// The data block of an ArrayBuffer object, null for other values.
pub fn bufferOf(v: Value) ?*Buffer {
    if (v == .object and v.object.data == .array_buffer) return v.object.data.array_buffer;
    return null;
}

pub fn isDetached(buffer: *Object) bool {
    return buffer.data.array_buffer.detached;
}

/// The most bytes one ArrayBuffer may hold: the run's memory, and never
/// more than a typed array's index (u32) reaches.
fn maxBytes(it: *Interp) usize {
    return @min(it.budget.limits.run_memory, std.math.maxInt(u32));
}

/// A zeroed ArrayBuffer of `n` bytes (CreateByteDataBlock), with the
/// given prototype.
pub fn newBuffer(it: *Interp, proto: *Object, n: f64) Err!*Object {
    if (n > @as(f64, @floatFromInt(maxBytes(it)))) return it.throwError(.range_error, "array buffer too large", .{});
    const len: usize = @intFromFloat(n);
    try it.step(len / 64 + 1);
    const bytes = try it.a.alloc(u8, len);
    @memset(bytes, 0);
    const b = try it.a.create(Buffer);
    b.* = .{ .bytes = bytes };
    const o = try it.newObject(proto);
    o.class = .array_buffer;
    o.data = .{ .array_buffer = b };
    return o;
}

/// Detach an ArrayBuffer (as test262's $262.detachArrayBuffer, or a
/// transfer, would).
pub fn detach(it: *Interp, v: Value) Err!Value {
    const b = bufferOf(v) orelse return it.throwError(.type_error, "not an ArrayBuffer", .{});
    b.bytes = &.{};
    b.detached = true;
    return .null;
}

/// SpeciesConstructor (ES2015 7.3.20).
pub fn speciesCtor(it: *Interp, o: *Object, default: Intrinsic) Err!*Object {
    const c = try it.get(o, .{ .str = "constructor" });
    if (c == .undefined) return it.intrinsic(default);
    if (c != .object) return it.throwError(.type_error, "the constructor is not an object", .{});
    const s = try it.get(c.object, Key.sym(.species));
    if (s == .undefined or s == .null) return it.intrinsic(default);
    if (s == .object and s.object.isCtor()) return s.object;
    return it.throwError(.type_error, "the species is not a constructor", .{});
}

/// A built-in constructor with its static properties.
pub fn ctor(o: *Object, f: I.NativeFn, len: u8, name: []const u8, statics: []const Native) void {
    o.class = .function;
    o.data = .{ .func = .{ .native = .{ .f = f, .len = len, .name = name, .ctor = true } } };
    o.fn_pending = true;
    o.lazy = statics;
}

/// A relative index (a start or end argument) resolved against `len`.
pub fn relative(it: *Interp, v: Value, len: f64, default: f64) Err!f64 {
    if (v == .undefined) return default;
    const r = try it.toInteger(v);
    if (r < 0) return @max(len + r, 0);
    return @min(r, len);
}

// ArrayBuffer

pub const buffer_statics = [_]Native{
    B.protoRef(.array_buffer_proto),
    method("isView", isView, 1),
    B.species,
};

pub const buffer_proto = [_]Native{
    B.ctorRef(.ArrayBuffer),
    .{ .name = "byteLength", .get = bufferByteLength, .attrs = .{ .configurable = true } },
    method("slice", slice, 2),
    B.tag("ArrayBuffer"),
};

pub fn construct(it: *Interp, c: *const Call) Err!Value {
    const nt = c.new_target orelse return it.throwError(.type_error, "Constructor ArrayBuffer requires 'new'", .{});
    const n = try toIndex(it, c.arg(0));
    const proto = try it.protoFromCtor(nt, .array_buffer_proto);
    return .{ .object = try newBuffer(it, proto, n) };
}

fn isView(_: *Interp, c: *const Call) Err!Value {
    const v = c.arg(0);
    return Value.bool_(v == .object and (v.object.data == .typed_array or v.object.data == .data_view));
}

fn thisBuffer(it: *Interp, c: *const Call, comptime what: []const u8) Err!*Object {
    if (bufferOf(c.this) != null) return c.this.object;
    return it.throwError(.type_error, "ArrayBuffer.prototype." ++ what ++ " called on an object that is not an ArrayBuffer", .{});
}

fn bufferByteLength(it: *Interp, c: *const Call) Err!Value {
    const o = try thisBuffer(it, c, "byteLength");
    return Value.num(@floatFromInt(o.data.array_buffer.bytes.len));
}

fn slice(it: *Interp, c: *const Call) Err!Value {
    const o = try thisBuffer(it, c, "slice");
    if (isDetached(o)) return it.throwError(.type_error, "the ArrayBuffer is detached", .{});
    const len: f64 = @floatFromInt(o.data.array_buffer.bytes.len);
    const first = try relative(it, c.arg(0), len, 0);
    const final = try relative(it, c.arg(1), len, len);
    const new_len = @max(final - first, 0);
    const ctor_obj = try speciesCtor(it, o, .ArrayBuffer);
    const r = try it.construct(ctor_obj, &.{Value.num(new_len)});
    const nb = bufferOf(r) orelse return it.throwError(.type_error, "the species constructor made no ArrayBuffer", .{});
    if (nb.detached) return it.throwError(.type_error, "the new ArrayBuffer is detached", .{});
    if (r.object == o) return it.throwError(.type_error, "the species constructor returned the same ArrayBuffer", .{});
    if (@as(f64, @floatFromInt(nb.bytes.len)) < new_len) return it.throwError(.type_error, "the new ArrayBuffer is too small", .{});
    if (isDetached(o)) return it.throwError(.type_error, "the ArrayBuffer is detached", .{});
    const from: usize = @intFromFloat(first);
    const n: usize = @intFromFloat(new_len);
    try it.step(n / 64 + 1);
    @memcpy(nb.bytes[0..n], o.data.array_buffer.bytes[from..][0..n]);
    return r;
}

// DataView

pub const view_statics = [_]Native{B.protoRef(.data_view_proto)};

pub const view_proto = [_]Native{
    B.ctorRef(.DataView),
    .{ .name = "buffer", .get = viewBuffer, .attrs = .{ .configurable = true } },
    .{ .name = "byteLength", .get = viewByteLength, .attrs = .{ .configurable = true } },
    .{ .name = "byteOffset", .get = viewByteOffset, .attrs = .{ .configurable = true } },
    getter("getInt8", .int8),
    setter("setInt8", .int8),
    getter("getUint8", .uint8),
    setter("setUint8", .uint8),
    getter("getInt16", .int16),
    setter("setInt16", .int16),
    getter("getUint16", .uint16),
    setter("setUint16", .uint16),
    getter("getInt32", .int32),
    setter("setInt32", .int32),
    getter("getUint32", .uint32),
    setter("setUint32", .uint32),
    getter("getFloat32", .float32),
    setter("setFloat32", .float32),
    getter("getFloat64", .float64),
    setter("setFloat64", .float64),
    B.tag("DataView"),
};

pub fn constructView(it: *Interp, c: *const Call) Err!Value {
    const nt = c.new_target orelse return it.throwError(.type_error, "Constructor DataView requires 'new'", .{});
    const bv = c.arg(0);
    if (bufferOf(bv) == null) return it.throwError(.type_error, "DataView: the first argument is not an ArrayBuffer", .{});
    const buffer = bv.object;
    const offset = try toIndex(it, c.arg(1));
    if (isDetached(buffer)) return it.throwError(.type_error, "the ArrayBuffer is detached", .{});
    const buf_len: f64 = @floatFromInt(buffer.data.array_buffer.bytes.len);
    if (offset > buf_len) return it.throwError(.range_error, "DataView: the offset is past the end of the buffer", .{});
    const view_len = if (c.arg(2) == .undefined) buf_len - offset else try toIndex(it, c.arg(2));
    if (offset + view_len > buf_len) return it.throwError(.range_error, "DataView: the length is past the end of the buffer", .{});
    const proto = try it.protoFromCtor(nt, .data_view_proto);
    // Getting the prototype may have detached the buffer.
    if (isDetached(buffer)) return it.throwError(.type_error, "the ArrayBuffer is detached", .{});
    const o = try it.newObject(proto);
    o.class = .data_view;
    o.data = .{ .data_view = .{ .buffer = buffer, .offset = @intFromFloat(offset), .length = @intFromFloat(view_len) } };
    return .{ .object = o };
}

fn thisView(it: *Interp, c: *const Call) Err!*View {
    if (c.this == .object and c.this.object.data == .data_view) return &c.this.object.data.data_view;
    return it.throwError(.type_error, "not a DataView", .{});
}

fn viewBuffer(it: *Interp, c: *const Call) Err!Value {
    return .{ .object = (try thisView(it, c)).buffer };
}

/// 0 once the buffer is detached (IsViewOutOfBounds).
fn viewByteLength(it: *Interp, c: *const Call) Err!Value {
    const v = try thisView(it, c);
    return Value.num(if (isDetached(v.buffer)) 0 else @floatFromInt(v.length));
}

fn viewByteOffset(it: *Interp, c: *const Call) Err!Value {
    const v = try thisView(it, c);
    return Value.num(if (isDetached(v.buffer)) 0 else @floatFromInt(v.offset));
}

fn getter(comptime name: []const u8, comptime k: Kind) Native {
    return method(name, struct {
        fn f(it: *Interp, c: *const Call) Err!Value {
            const v = try thisView(it, c);
            const at = try toIndex(it, c.arg(0));
            const little = Interp.toBoolean(c.arg(1));
            const bytes = try viewBytes(it, v, at, k.size());
            return Value.num(read(k, bytes, little));
        }
    }.f, 1);
}

fn setter(comptime name: []const u8, comptime k: Kind) Native {
    return method(name, struct {
        fn f(it: *Interp, c: *const Call) Err!Value {
            const v = try thisView(it, c);
            const at = try toIndex(it, c.arg(0));
            const x = try it.toNumber(c.arg(1));
            const little = Interp.toBoolean(c.arg(2));
            const bytes = try viewBytes(it, v, at, k.size());
            write(k, bytes, x, little);
            return .undefined;
        }
    }.f, 2);
}

/// The bytes of an element at `at` of a view (GetViewValue's checks).
fn viewBytes(it: *Interp, v: *View, at: f64, size: usize) Err![]u8 {
    if (isDetached(v.buffer)) return it.throwError(.type_error, "the ArrayBuffer is detached", .{});
    if (at + @as(f64, @floatFromInt(size)) > @as(f64, @floatFromInt(v.length))) return it.throwError(.range_error, "offset is outside the bounds of the DataView", .{});
    const i: usize = @intFromFloat(at);
    return v.buffer.data.array_buffer.bytes[v.offset + i ..][0..size];
}
