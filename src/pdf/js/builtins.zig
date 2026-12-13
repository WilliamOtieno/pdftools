//! The built-in objects of the JavaScript interpreter: the global
//! object, Object, Function, Error, Boolean, Number, Math and JSON, and
//! the setup of every intrinsic (the others are in the b_*.zig files).

const std = @import("std");
const ast = @import("ast.zig");
const num = @import("num.zig");
const parse = @import("parse.zig");
const ustr = @import("str.zig");
const I = @import("interp.zig");
const exec = @import("exec.zig");
const b_array = @import("b_array.zig");
const b_string = @import("b_string.zig");
const b_regexp = @import("b_regexp.zig");
const b_date = @import("b_date.zig");
const b_json = @import("b_json.zig");
const b_acrobat = @import("b_acrobat.zig");
const b_generator = @import("b_generator.zig");
const b_symbol = @import("b_symbol.zig");
const b_collection = @import("b_collection.zig");
const b_promise = @import("b_promise.zig");
const b_proxy = @import("b_proxy.zig");
const b_reflect = @import("b_reflect.zig");
const b_typed = @import("b_typed.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Key = I.Key;
const Err = I.Err;
const Attrs = I.Attrs;
const Desc = I.Desc;
const Intrinsic = I.Intrinsic;
const ErrorKind = I.ErrorKind;

// Table helpers

/// A value property made from an intrinsic.
pub fn intrinsicValue(comptime name: []const u8, comptime which: Intrinsic, comptime attrs: Attrs) Native {
    return .{ .name = name, .attrs = attrs, .value = struct {
        fn f(it: *Interp) Err!Value {
            return .{ .object = try it.intrinsic(which) };
        }
    }.f };
}

pub fn ctorRef(comptime which: Intrinsic) Native {
    return intrinsicValue("constructor", which, Attrs.hidden);
}

pub fn protoRef(comptime which: Intrinsic) Native {
    return intrinsicValue("prototype", which, Attrs.none);
}

pub fn constant(comptime name: []const u8, comptime x: f64) Native {
    return .{ .name = name, .attrs = Attrs.none, .value = struct {
        fn f(_: *Interp) Err!Value {
            return Value.num(x);
        }
    }.f };
}

pub fn method(comptime name: []const u8, comptime f: I.NativeFn, comptime len: u8) Native {
    return .{ .name = name, .f = f, .len = len };
}

/// A method at a well-known symbol.
pub fn symMethod(comptime w: I.WellKnown, comptime f: I.NativeFn, comptime len: u8) Native {
    return .{ .name = w.key(), .fname = w.fname(), .f = f, .len = len };
}

/// The @@toStringTag of a prototype.
pub fn tag(comptime name: []const u8) Native {
    return .{ .name = I.WellKnown.toStringTag.key(), .attrs = .{ .configurable = true }, .value = struct {
        fn f(_: *Interp) Err!Value {
            return Value.str(name);
        }
    }.f };
}

/// A `get [Symbol.species]` that returns this.
pub const species: Native = .{ .name = I.WellKnown.species.key(), .fname = I.WellKnown.species.fname(), .get = thisValue, .attrs = .{ .configurable = true } };

pub fn thisValue(_: *Interp, c: *const Call) Err!Value {
    return c.this;
}

fn nop(_: *Interp, _: *const Call) Err!Value {
    return .undefined;
}

/// Set up an intrinsic object (allocated and registered already).
pub fn setup(it: *Interp, which: Intrinsic, o: *Object) Err!void {
    const fp = Intrinsic.function_proto;
    switch (which) {
        .object_proto => o.lazy = &object_proto,
        .function_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.class = .function;
            o.data = .{ .func = .{ .native = .{ .f = nop } } };
            o.fn_pending = true;
            o.lazy = &function_proto;
        },
        .array_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.class = .array;
            o.lazy = &b_array.proto;
        },
        .string_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.class = .string;
            o.data = .{ .prim = Value.str("") };
            o.lazy = &b_string.proto;
        },
        .number_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.class = .number;
            o.data = .{ .prim = Value.num(0) };
            o.lazy = &number_proto;
        },
        .boolean_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.class = .boolean;
            o.data = .{ .prim = Value.bool_(false) };
            o.lazy = &boolean_proto;
        },
        .date_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_date.proto;
        },
        .regexp_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_regexp.proto;
        },
        .error_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &error_proto;
        },
        inline .type_error_proto, .range_error_proto, .syntax_error_proto, .reference_error_proto, .eval_error_proto, .uri_error_proto => |w| {
            o.proto = try it.intrinsic(.error_proto);
            const kind: ErrorKind = @fromBackingInt(@intCast(@backingInt(w) - @backingInt(Intrinsic.error_proto)));
            o.lazy = &(comptime nativeErrorProto(kind));
        },
        .Object => ctor(o, ctorObject, 1, "Object", &object_statics),
        .Function => ctor(o, ctorFunction, 1, "Function", &(comptime [_]Native{protoRef(fp)})),
        .Array => ctor(o, b_array.construct, 1, "Array", &b_array.statics),
        .String => ctor(o, b_string.construct, 1, "String", &b_string.statics),
        .Number => ctor(o, ctorNumber, 1, "Number", &number_statics),
        .Boolean => ctor(o, ctorBoolean, 1, "Boolean", &(comptime [_]Native{protoRef(.boolean_proto)})),
        .Date => ctor(o, b_date.construct, 7, "Date", &b_date.statics),
        .RegExp => ctor(o, b_regexp.construct, 2, "RegExp", &b_regexp.statics),
        inline .Error, .TypeError, .RangeError, .SyntaxError, .ReferenceError, .EvalError, .URIError => |w| {
            const kind: ErrorKind = @fromBackingInt(@intCast(@backingInt(w) - @backingInt(Intrinsic.Error)));
            ctor(o, errorCtor(kind), 1, kind.name(), &(comptime [_]Native{protoRef(I.errorProto(kind))}));
            if (kind != .error_) o.proto = try it.intrinsic(.Error);
        },
        .Math => {
            o.proto = try it.intrinsic(.object_proto);
            o.class = .math;
            o.lazy = &math_natives;
        },
        .JSON => {
            o.proto = try it.intrinsic(.object_proto);
            o.class = .json;
            o.lazy = &b_json.natives;
        },
        .eval => {
            o.class = .function;
            o.data = .{ .func = .{ .native = .{ .f = gEval, .len = 1, .name = "eval" } } };
            o.fn_pending = true;
        },
        .throw_type_error => {
            o.class = .function;
            o.data = .{ .func = .{ .native = .{ .f = throwTypeError } } };
            _ = try o.props.add(it.a, .{ .key = "length", .value = Value.num(0), .attrs = Attrs.none });
            _ = try o.props.add(it.a, .{ .key = "name", .value = Value.str(""), .attrs = Attrs.none });
            o.extensible = false;
        },
        .console => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_acrobat.console;
        },
        .util => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_acrobat.util;
        },
        .app => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_acrobat.app;
        },
        .list_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_acrobat.list;
        },
        .array_iterator_proto => {
            o.proto = try it.intrinsic(.iterator_proto);
            o.lazy = &b_array.iterator_proto;
        },
        .iterator_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &iterator_proto;
        },
        .Symbol => ctor(o, b_symbol.construct, 0, "Symbol", &b_symbol.statics),
        .symbol_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_symbol.proto;
        },
        .string_iterator_proto => {
            o.proto = try it.intrinsic(.iterator_proto);
            o.lazy = &b_string.iterator_proto;
        },
        // Library
        .parse_int => nativeFn(o, gParseInt, 2, "parseInt"),
        .parse_float => nativeFn(o, gParseFloat, 1, "parseFloat"),
        .generator_proto => {
            o.proto = try it.intrinsic(.iterator_proto);
            o.lazy = &b_generator.proto;
        },
        .generator_function_proto => {
            o.proto = try it.intrinsic(.function_proto);
            o.lazy = &b_generator.function_proto;
        },
        .GeneratorFunction => {
            ctor(o, b_generator.construct, 1, "GeneratorFunction", &b_generator.statics);
            o.proto = try it.intrinsic(.Function);
        },
        // Collections and Promise
        .Map => ctor(o, b_collection.constructMap, 0, "Map", &b_collection.map_statics),
        .Set => ctor(o, b_collection.constructSet, 0, "Set", &b_collection.set_statics),
        .WeakMap => ctor(o, b_collection.constructWeakMap, 0, "WeakMap", &b_collection.weakmap_statics),
        .WeakSet => ctor(o, b_collection.constructWeakSet, 0, "WeakSet", &b_collection.weakset_statics),
        .map_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_collection.map_proto;
        },
        .set_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_collection.set_proto;
        },
        .weakmap_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_collection.weakmap_proto;
        },
        .weakset_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_collection.weakset_proto;
        },
        .map_iterator_proto => {
            o.proto = try it.intrinsic(.iterator_proto);
            o.lazy = &b_collection.map_iterator_proto;
        },
        .set_iterator_proto => {
            o.proto = try it.intrinsic(.iterator_proto);
            o.lazy = &b_collection.set_iterator_proto;
        },
        .Promise => ctor(o, b_promise.construct, 1, "Promise", &b_promise.statics),
        .promise_proto => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_promise.proto;
        },
        // Proxy and Reflect
        .Proxy => ctor(o, b_proxy.ctor, 2, "Proxy", &b_proxy.statics),
        .Reflect => {
            o.proto = try it.intrinsic(.object_proto);
            o.lazy = &b_reflect.natives;
        },
        // Binary data
        .ArrayBuffer, .array_buffer_proto, .DataView, .data_view_proto, .TypedArray, .typed_array_proto, .Int8Array, .Uint8Array, .Uint8ClampedArray, .Int16Array, .Uint16Array, .Int32Array, .Uint32Array, .Float32Array, .Float64Array, .int8_array_proto, .uint8_array_proto, .uint8_clamped_array_proto, .int16_array_proto, .uint16_array_proto, .int32_array_proto, .uint32_array_proto, .float32_array_proto, .float64_array_proto => try b_typed.setup(it, which, o),
    }
    if (o.data == .func and o.proto == null) o.proto = try it.intrinsic(.function_proto);
}

/// A function intrinsic (one object wherever it is found).
fn nativeFn(o: *Object, f: I.NativeFn, len: u8, name: []const u8) void {
    o.class = .function;
    o.data = .{ .func = .{ .native = .{ .f = f, .len = len, .name = name } } };
    o.fn_pending = true;
}

fn ctor(o: *Object, f: I.NativeFn, len: u8, name: []const u8, statics: []const Native) void {
    o.class = .function;
    o.data = .{ .func = .{ .native = .{ .f = f, .len = len, .name = name, .ctor = true } } };
    o.fn_pending = true;
    o.lazy = statics;
}

pub const globals = [_]Native{
    .{ .name = "undefined", .attrs = Attrs.none, .value = struct {
        fn f(_: *Interp) Err!Value {
            return .undefined;
        }
    }.f },
    constant("NaN", std.math.nan(f64)),
    constant("Infinity", std.math.inf(f64)),
    .{ .name = "globalThis", .value = struct {
        fn f(it: *Interp) Err!Value {
            return .{ .object = it.global };
        }
    }.f },
    intrinsicValue("Object", .Object, Attrs.hidden),
    intrinsicValue("Function", .Function, Attrs.hidden),
    intrinsicValue("Array", .Array, Attrs.hidden),
    intrinsicValue("String", .String, Attrs.hidden),
    intrinsicValue("Number", .Number, Attrs.hidden),
    intrinsicValue("Boolean", .Boolean, Attrs.hidden),
    intrinsicValue("Date", .Date, Attrs.hidden),
    intrinsicValue("RegExp", .RegExp, Attrs.hidden),
    intrinsicValue("Error", .Error, Attrs.hidden),
    intrinsicValue("TypeError", .TypeError, Attrs.hidden),
    intrinsicValue("RangeError", .RangeError, Attrs.hidden),
    intrinsicValue("SyntaxError", .SyntaxError, Attrs.hidden),
    intrinsicValue("ReferenceError", .ReferenceError, Attrs.hidden),
    intrinsicValue("EvalError", .EvalError, Attrs.hidden),
    intrinsicValue("URIError", .URIError, Attrs.hidden),
    intrinsicValue("Math", .Math, Attrs.hidden),
    intrinsicValue("Symbol", .Symbol, Attrs.hidden),
    intrinsicValue("JSON", .JSON, Attrs.hidden),
    intrinsicValue("eval", .eval, Attrs.hidden),
    intrinsicValue("util", .util, Attrs.hidden),
    intrinsicValue("console", .console, Attrs.hidden),
    intrinsicValue("app", .app, Attrs.hidden),
    intrinsicValue("parseInt", .parse_int, Attrs.hidden),
    intrinsicValue("parseFloat", .parse_float, Attrs.hidden),
    method("isNaN", gIsNaN, 1),
    method("isFinite", gIsFinite, 1),
    method("encodeURIComponent", gEncodeURIComponent, 1),
    method("encodeURI", gEncodeURI, 1),
    method("decodeURIComponent", gDecodeURIComponent, 1),
    method("decodeURI", gDecodeURI, 1),
    method("escape", gEscape, 1),
    method("unescape", gUnescape, 1),
    // Collections and Promise
    intrinsicValue("Map", .Map, Attrs.hidden),
    intrinsicValue("Set", .Set, Attrs.hidden),
    intrinsicValue("WeakMap", .WeakMap, Attrs.hidden),
    intrinsicValue("WeakSet", .WeakSet, Attrs.hidden),
    intrinsicValue("Promise", .Promise, Attrs.hidden),
    // Proxy and Reflect
    intrinsicValue("Proxy", .Proxy, Attrs.hidden),
    intrinsicValue("Reflect", .Reflect, Attrs.hidden),
    // Binary data
    intrinsicValue("ArrayBuffer", .ArrayBuffer, Attrs.hidden),
    intrinsicValue("DataView", .DataView, Attrs.hidden),
    intrinsicValue("Int8Array", .Int8Array, Attrs.hidden),
    intrinsicValue("Uint8Array", .Uint8Array, Attrs.hidden),
    intrinsicValue("Uint8ClampedArray", .Uint8ClampedArray, Attrs.hidden),
    intrinsicValue("Int16Array", .Int16Array, Attrs.hidden),
    intrinsicValue("Uint16Array", .Uint16Array, Attrs.hidden),
    intrinsicValue("Int32Array", .Int32Array, Attrs.hidden),
    intrinsicValue("Uint32Array", .Uint32Array, Attrs.hidden),
    intrinsicValue("Float32Array", .Float32Array, Attrs.hidden),
    intrinsicValue("Float64Array", .Float64Array, Attrs.hidden),
};

fn throwTypeError(it: *Interp, _: *const Call) Err!Value {
    return it.throwError(.type_error, "'caller', 'callee' and 'arguments' may not be accessed in strict mode", .{});
}

// Global functions

fn gEval(it: *Interp, c: *const Call) Err!Value {
    const x = c.arg(0);
    if (x != .string) return x;
    return exec.evalCode(it, it.global_env, x.string, false);
}

fn gParseInt(it: *Interp, c: *const Call) Err!Value {
    const text = try it.toString(c.arg(0));
    try it.chargeBytes(text.len);
    const s0 = ustr.trim(text, true, false);
    var s = s0;
    var neg = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        neg = s[0] == '-';
        s = s[1..];
    }
    var radix: i32 = try it.toInt32(c.arg(1));
    var strip = true;
    if (radix != 0) {
        if (radix < 2 or radix > 36) return Value.num(std.math.nan(f64));
        if (radix != 16) strip = false;
    } else radix = 10;
    if (strip and s.len >= 2 and s[0] == '0' and (s[1] | 0x20) == 'x') {
        s = s[2..];
        radix = 16;
    }
    var n: usize = 0;
    for (s) |ch| {
        const dv = std.fmt.charToDigit(ch, 36) catch break;
        if (dv >= radix) break;
        n += 1;
    }
    if (n == 0) return Value.num(std.math.nan(f64));
    const digits = s[0..n];
    var v: f64 = 0;
    if (radix == 10) {
        v = num.parseDecimalText(digits);
    } else if (radix == 2 or radix == 4 or radix == 8 or radix == 16 or radix == 32) {
        v = @import("lex.zig").parseRadix(digits, @intCast(radix));
    } else {
        for (digits) |ch| {
            const dv = std.fmt.charToDigit(ch, 36) catch unreachable;
            v = v * @as(f64, @floatFromInt(radix)) + @as(f64, @floatFromInt(dv));
        }
    }
    return Value.num(if (neg) -v else v);
}

fn gParseFloat(it: *Interp, c: *const Call) Err!Value {
    const text = try it.toString(c.arg(0));
    try it.chargeBytes(text.len);
    const s = ustr.trim(text, true, false);
    const n = num.decimalPrefix(s);
    if (n == 0) return Value.num(std.math.nan(f64));
    return Value.num(num.parseDecimalText(s[0..n]));
}

fn gIsNaN(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_(std.math.isNan(try it.toNumber(c.arg(0))));
}

fn gIsFinite(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_(std.math.isFinite(try it.toNumber(c.arg(0))));
}

const uri_unreserved = "-_.!~*'()";
const uri_reserved = ";/?:@&=+$,";

fn uriEncode(it: *Interp, c: *const Call, keep: []const u8) Err!Value {
    const s = try it.toString(c.arg(0));
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    try it.step(s.len / 16 + 1);
    while (i < s.len) {
        const ch = s[i];
        if (ch < 0x80 and (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, uri_unreserved, ch) != null or std.mem.indexOfScalar(u8, keep, ch) != null)) {
            try out.append(it.a, ch);
            i += 1;
            continue;
        }
        const cp, const n = ustr.cpAt(s, i);
        if (cp >= 0xD800 and cp < 0xE000) return it.throwError(.uri_error, "URI malformed", .{});
        var buf: [4]u8 = undefined;
        const k = std.unicode.utf8Encode(cp, &buf) catch return it.throwError(.uri_error, "URI malformed", .{});
        for (buf[0..k]) |b| try out.print(it.a, "%{X:0>2}", .{b});
        i += n;
    }
    try it.checkString(out.items.len);
    return Value.str(ustr.fit(u8, it.a, &out));
}

fn gEncodeURIComponent(it: *Interp, c: *const Call) Err!Value {
    return uriEncode(it, c, "");
}

fn gEncodeURI(it: *Interp, c: *const Call) Err!Value {
    return uriEncode(it, c, uri_reserved ++ "#");
}

fn hexByte(s: []const u8, i: usize) ?u8 {
    if (i + 3 > s.len or s[i] != '%') return null;
    return @intCast(ustr.hexValue(s[i + 1 .. i + 3]) orelse return null);
}

fn uriDecode(it: *Interp, c: *const Call, reserved: []const u8) Err!Value {
    const s = try it.toString(c.arg(0));
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    try it.step(s.len / 16 + 1);
    while (i < s.len) {
        if (s[i] != '%') {
            try out.append(it.a, s[i]);
            i += 1;
            continue;
        }
        const b = hexByte(s, i) orelse return it.throwError(.uri_error, "URI malformed", .{});
        if (b < 0x80) {
            if (std.mem.indexOfScalar(u8, reserved, b) != null) {
                try out.appendSlice(it.a, s[i .. i + 3]);
            } else try out.append(it.a, b);
            i += 3;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch return it.throwError(.uri_error, "URI malformed", .{});
        if (n == 1) return it.throwError(.uri_error, "URI malformed", .{});
        var buf: [4]u8 = undefined;
        buf[0] = b;
        i += 3;
        for (1..n) |j| {
            buf[j] = hexByte(s, i) orelse return it.throwError(.uri_error, "URI malformed", .{});
            if (buf[j] & 0xC0 != 0x80) return it.throwError(.uri_error, "URI malformed", .{});
            i += 3;
        }
        const cp = std.unicode.utf8Decode(buf[0..n]) catch return it.throwError(.uri_error, "URI malformed", .{});
        try ustr.appendCp(it.a, &out, cp);
    }
    return Value.str(ustr.fit(u8, it.a, &out));
}

fn gDecodeURIComponent(it: *Interp, c: *const Call) Err!Value {
    return uriDecode(it, c, "");
}

fn gDecodeURI(it: *Interp, c: *const Call) Err!Value {
    return uriDecode(it, c, uri_reserved ++ "#");
}

fn gEscape(it: *Interp, c: *const Call) Err!Value {
    const s = try it.toString(c.arg(0));
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const u, const n = ustr.unitAt(s, i);
        i += n;
        if (u < 0x80 and (std.ascii.isAlphanumeric(@intCast(u)) or std.mem.indexOfScalar(u8, "@*_+-./", @intCast(u)) != null)) {
            try out.append(it.a, @intCast(u));
        } else if (u < 256) {
            try out.print(it.a, "%{X:0>2}", .{u});
        } else try out.print(it.a, "%u{X:0>4}", .{u});
    }
    try it.checkString(out.items.len);
    return Value.str(ustr.fit(u8, it.a, &out));
}

fn gUnescape(it: *Interp, c: *const Call) Err!Value {
    const s = try it.toString(c.arg(0));
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%') {
            if (i + 6 <= s.len and s[i + 1] == 'u') {
                if (ustr.hexValue(s[i + 2 .. i + 6])) |u| {
                    try ustr.appendUnit(it.a, &out, @intCast(u));
                    i += 6;
                    continue;
                }
            }
            if (i + 3 <= s.len) {
                if (ustr.hexValue(s[i + 1 .. i + 3])) |b| {
                    try ustr.appendUnit(it.a, &out, @intCast(b));
                    i += 3;
                    continue;
                }
            }
        }
        try out.append(it.a, s[i]);
        i += 1;
    }
    return Value.str(ustr.fit(u8, it.a, &out));
}

// Object

const object_statics = [_]Native{
    protoRef(.object_proto),
    method("getPrototypeOf", objGetPrototypeOf, 1),
    method("getOwnPropertyDescriptor", objGetOwnPropertyDescriptor, 2),
    method("getOwnPropertyNames", objGetOwnPropertyNames, 1),
    method("create", objCreate, 2),
    method("defineProperty", objDefineProperty, 3),
    method("defineProperties", objDefineProperties, 2),
    method("seal", objSeal, 1),
    method("freeze", objFreeze, 1),
    method("preventExtensions", objPreventExtensions, 1),
    method("isSealed", objIsSealed, 1),
    method("isFrozen", objIsFrozen, 1),
    method("isExtensible", objIsExtensible, 1),
    method("keys", objKeys, 1),
    method("getOwnPropertySymbols", objGetOwnPropertySymbols, 1),
    method("assign", objAssign, 2),
    method("is", objIs, 2),
    method("setPrototypeOf", objSetPrototypeOf, 2),
};

const iterator_proto = [_]Native{symMethod(.iterator, thisValue, 0)};

const object_proto = [_]Native{
    ctorRef(.Object),
    method("toString", objToString, 0),
    method("toLocaleString", objToLocaleString, 0),
    method("valueOf", objValueOf, 0),
    method("hasOwnProperty", objHasOwnProperty, 1),
    method("isPrototypeOf", objIsPrototypeOf, 1),
    method("propertyIsEnumerable", objPropertyIsEnumerable, 1),
    .{ .name = "__proto__", .get = objProtoGet, .set = objProtoSet, .attrs = .{ .configurable = true } },
};

fn ctorObject(it: *Interp, c: *const Call) Err!Value {
    // As the parent of a class: an object from new.target's prototype.
    if (c.new_target) |nt| if (nt != c.callee) return .{ .object = try it.newObject(try it.protoFromCtor(nt, .object_proto)) };
    const v = c.arg(0);
    if (v == .undefined or v == .null) return .{ .object = try it.newPlain() };
    return .{ .object = try it.toObject(v) };
}

fn argObject(it: *Interp, c: *const Call, comptime what: []const u8) Err!*Object {
    const v = c.arg(0);
    if (v != .object) return it.throwError(.type_error, what ++ " called on a non-object", .{});
    return v.object;
}

fn objGetPrototypeOf(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.arg(0));
    return if (try it.getProto(o)) |p| .{ .object = p } else .null;
}

fn objGetOwnPropertyDescriptor(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.arg(0));
    const key = try it.toKey(c.arg(1));
    const p = (try it.getOwn(o, key)) orelse return .undefined;
    return it.fromDesc(p);
}

pub fn keysArray(it: *Interp, keys: []const Key) Err!Value {
    const vals = try it.a.alloc(Value, keys.len);
    for (keys, vals) |k, *v| v.* = try it.keyValue(k);
    return .{ .object = try it.newArray(vals) };
}

fn objGetOwnPropertyNames(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.arg(0));
    return keysArray(it, try it.ownKeys(o, false));
}

fn objKeys(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.arg(0));
    return keysArray(it, try it.ownKeys(o, true));
}

fn objGetOwnPropertySymbols(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.arg(0));
    const keys = try it.ownPropertyKeys(o);
    var syms: std.ArrayList(Value) = .empty;
    for (keys) |k| if (k.isSym()) try syms.append(it.a, try it.keyValue(k));
    return .{ .object = try it.newArray(syms.items) };
}

/// Object.assign(target, ...sources): their own enumerable properties,
/// symbols too, set on the target.
fn objAssign(it: *Interp, c: *const Call) Err!Value {
    const to = try it.toObject(c.arg(0));
    if (c.args.len > 1) for (c.args[1..]) |src| {
        if (src == .undefined or src == .null) continue;
        const from = try it.toObject(src);
        for (try it.ownPropertyKeys(from)) |k| {
            const p = (try it.getOwn(from, k)) orelse continue;
            if (!p.attrs.enumerable) continue;
            try it.put(to, k, try it.get(from, k), true);
        }
    };
    return .{ .object = to };
}

fn objIs(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_(try it.same(c.arg(0), c.arg(1)));
}

fn objSetPrototypeOf(it: *Interp, c: *const Call) Err!Value {
    const v = c.arg(0);
    if (v == .undefined or v == .null) return it.throwError(.type_error, "Object.setPrototypeOf called on null or undefined", .{});
    const p = c.arg(1);
    if (p != .object and p != .null) return it.throwError(.type_error, "Object prototype may only be an Object or null", .{});
    if (v != .object) return v;
    if (!try it.setProto(v.object, if (p == .object) p.object else null))
        return it.throwError(.type_error, "cannot set the prototype of this object", .{});
    return v;
}

/// Object.prototype.__proto__ (Annex B).
fn objProtoGet(it: *Interp, c: *const Call) Err!Value {
    const o = try it.toObject(c.this);
    return if (try it.getProto(o)) |p| .{ .object = p } else .null;
}

fn objProtoSet(it: *Interp, c: *const Call) Err!Value {
    if (c.this == .undefined or c.this == .null) return it.throwError(.type_error, "Object.prototype.__proto__ called on null or undefined", .{});
    const p = c.arg(0);
    if (p != .object and p != .null) return .undefined;
    if (c.this != .object) return .undefined;
    if (!try it.setProto(c.this.object, if (p == .object) p.object else null))
        return it.throwError(.type_error, "cannot set the prototype of this object", .{});
    return .undefined;
}

fn objCreate(it: *Interp, c: *const Call) Err!Value {
    const p = c.arg(0);
    if (p != .object and p != .null) return it.throwError(.type_error, "Object prototype may only be an Object or null", .{});
    const o = try it.newObject(if (p == .object) p.object else null);
    if (c.arg(1) != .undefined) try defineProperties(it, o, c.arg(1));
    return .{ .object = o };
}

fn objDefineProperty(it: *Interp, c: *const Call) Err!Value {
    const o = try argObject(it, c, "Object.defineProperty");
    const key = try it.toKey(c.arg(1));
    const d = try it.toDesc(c.arg(2));
    _ = try it.defineOwn(o, key, d, true);
    return .{ .object = o };
}

fn defineProperties(it: *Interp, o: *Object, props_v: Value) Err!void {
    const props = try it.toObject(props_v);
    const keys = try it.ownPropertyKeys(props);
    var descs: std.ArrayList(struct { Key, Desc }) = .empty;
    for (keys) |k| {
        const p = (try it.getOwn(props, k)) orelse continue;
        if (!p.attrs.enumerable) continue;
        try descs.append(it.a, .{ k, try it.toDesc(try it.get(props, k)) });
    }
    for (descs.items) |kd| _ = try it.defineOwn(o, kd[0], kd[1], true);
}

fn objDefineProperties(it: *Interp, c: *const Call) Err!Value {
    const o = try argObject(it, c, "Object.defineProperties");
    try defineProperties(it, o, c.arg(1));
    return .{ .object = o };
}

/// SetIntegrityLevel (ES2015 7.3.14).
fn setIntegrity(it: *Interp, o: *Object, frozen: bool) Err!void {
    if (!try it.preventExtensions(o)) return it.throwError(.type_error, "cannot prevent extensions", .{});
    const keys = try it.ownPropertyKeys(o);
    for (keys) |k| {
        var d: Desc = .{ .configurable = false };
        if (frozen) {
            const p = (try it.getOwn(o, k)) orelse continue;
            if (!p.attrs.accessor) d.writable = false;
        }
        _ = try it.defineOwn(o, k, d, true);
    }
}

fn objSeal(it: *Interp, c: *const Call) Err!Value {
    if (c.arg(0) != .object) return c.arg(0);
    try setIntegrity(it, c.arg(0).object, false);
    return c.arg(0);
}

fn objFreeze(it: *Interp, c: *const Call) Err!Value {
    if (c.arg(0) != .object) return c.arg(0);
    try setIntegrity(it, c.arg(0).object, true);
    return c.arg(0);
}

fn objPreventExtensions(it: *Interp, c: *const Call) Err!Value {
    if (c.arg(0) == .object and !try it.preventExtensions(c.arg(0).object))
        return it.throwError(.type_error, "cannot prevent extensions", .{});
    return c.arg(0);
}

fn testIntegrity(it: *Interp, o: *Object, frozen: bool) Err!bool {
    if (try it.isExtensible(o)) return false;
    for (try it.ownPropertyKeys(o)) |k| {
        const p = (try it.getOwn(o, k)) orelse continue;
        if (p.attrs.configurable) return false;
        if (frozen and !p.attrs.accessor and p.attrs.writable) return false;
    }
    return true;
}

fn objIsSealed(it: *Interp, c: *const Call) Err!Value {
    if (c.arg(0) != .object) return Value.bool_(true);
    return Value.bool_(try testIntegrity(it, c.arg(0).object, false));
}

fn objIsFrozen(it: *Interp, c: *const Call) Err!Value {
    if (c.arg(0) != .object) return Value.bool_(true);
    return Value.bool_(try testIntegrity(it, c.arg(0).object, true));
}

fn objIsExtensible(it: *Interp, c: *const Call) Err!Value {
    if (c.arg(0) != .object) return Value.bool_(false);
    return Value.bool_(try it.isExtensible(c.arg(0).object));
}

/// The builtinTag of Object.prototype.toString.
pub fn className(o: *const Object) []const u8 {
    return switch (o.class) {
        .object, .host, .list, .symbol, .math, .json, .array_buffer, .typed_array, .data_view => "Object",
        .array => "Array",
        .arguments => "Arguments",
        .function => "Function",
        .error_ => "Error",
        .boolean => "Boolean",
        .number => "Number",
        .string => "String",
        .date => "Date",
        .regexp => "RegExp",
        .proxy => if (o.callable()) "Function" else "Object",
    };
}

fn objToString(it: *Interp, c: *const Call) Err!Value {
    return objectToString(it, c.this);
}

/// Object.prototype.toString (ES2015 19.1.3.6): the builtinTag or the
/// object's @@toStringTag.
pub fn objectToString(it: *Interp, v: Value) Err!Value {
    return switch (v) {
        .undefined => Value.str("[object Undefined]"),
        .null => Value.str("[object Null]"),
        else => blk: {
            const o = try it.toObject(v);
            const builtin = if (try it.isArray(.{ .object = o })) "Array" else className(o);
            const t = try it.get(o, Key.sym(.toStringTag));
            const name = if (t == .string) t.string else builtin;
            break :blk Value.str(try std.mem.concat(it.a, u8, &.{ "[object ", name, "]" }));
        },
    };
}

fn objToLocaleString(it: *Interp, c: *const Call) Err!Value {
    const f = try it.getV(c.this, .{ .str = "toString" });
    if (!f.isCallable()) return it.throwError(.type_error, "toString is not a function", .{});
    return it.call(f, c.this, &.{});
}

fn objValueOf(it: *Interp, c: *const Call) Err!Value {
    return .{ .object = try it.toObject(c.this) };
}

fn objHasOwnProperty(it: *Interp, c: *const Call) Err!Value {
    const key = try it.toKey(c.arg(0));
    const o = try it.toObject(c.this);
    return Value.bool_(try it.hasOwn(o, key));
}

fn objIsPrototypeOf(it: *Interp, c: *const Call) Err!Value {
    const v = c.arg(0);
    if (v != .object) return Value.bool_(false);
    const o = try it.toObject(c.this);
    var p = try it.getProto(v.object);
    while (p) |x| : (p = try it.getProto(x)) {
        if (x == o) return Value.bool_(true);
        try it.step(1);
    }
    return Value.bool_(false);
}

fn objPropertyIsEnumerable(it: *Interp, c: *const Call) Err!Value {
    const key = try it.toKey(c.arg(0));
    const o = try it.toObject(c.this);
    const p = (try it.getOwn(o, key)) orelse return Value.bool_(false);
    return Value.bool_(p.attrs.enumerable);
}

// Function

const function_proto = [_]Native{
    ctorRef(.Function),
    method("toString", fnToString, 0),
    method("apply", fnApply, 2),
    method("call", fnCall, 1),
    method("bind", fnBind, 1),
    .{ .name = I.WellKnown.hasInstance.key(), .fname = I.WellKnown.hasInstance.fname(), .f = fnHasInstance, .len = 1, .attrs = Attrs.none },
    .{ .name = "caller", .thrower = true, .attrs = .{ .configurable = true } },
    .{ .name = "arguments", .thrower = true, .attrs = .{ .configurable = true } },
};

fn fnHasInstance(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_(try it.ordinaryHasInstance(c.this, c.arg(0)));
}

fn ctorFunction(it: *Interp, c: *const Call) Err!Value {
    return dynamicFunction(it, c, false);
}

/// Function(p1, ..., body), and GeneratorFunction's.
pub fn dynamicFunction(it: *Interp, c: *const Call, generator: bool) Err!Value {
    var params: std.ArrayList(u8) = .empty;
    var body: []const u8 = "";
    if (c.args.len > 0) {
        for (c.args[0 .. c.args.len - 1], 0..) |p, i| {
            if (i > 0) try params.append(it.a, ',');
            try params.appendSlice(it.a, try it.toString(p));
        }
        body = try it.toString(c.args[c.args.len - 1]);
    }
    var d: @import("../sandbox.zig").Diag = .{};
    try it.step((params.items.len + body.len) / 32 + 1);
    var funcs: []const *ast.Func = &.{};
    const f = parse.parseFunction(it.a, params.items, body, &d, it.budget, generator, if (it.code_log != null) &funcs else null) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooDeep => return error.TooDeep,
        error.ScriptError => {
            const msg = d.message;
            const p = "syntax error: ";
            return it.throwError(.syntax_error, "{s}", .{if (std.mem.startsWith(u8, msg, p)) msg[p.len..] else msg});
        },
    };
    try exec.logCode(it, if (generator) .generator_function else .function, body, params.items, funcs, false);
    const fo = try it.newClosure(f, it.global_env, null);
    if (c.new_target) |nt| fo.proto = try it.protoFromCtor(nt, if (generator) .generator_function_proto else .function_proto);
    return .{ .object = fo };
}

fn thisFunction(it: *Interp, c: *const Call) Err!*Object {
    if (c.this != .object or !c.this.object.callable()) return it.throwError(.type_error, "not a function", .{});
    return c.this.object;
}

fn fnCall(it: *Interp, c: *const Call) Err!Value {
    const f = try thisFunction(it, c);
    const rest = if (c.args.len > 1) c.args[1..] else &.{};
    return it.call(.{ .object = f }, c.arg(0), rest);
}

fn fnApply(it: *Interp, c: *const Call) Err!Value {
    const f = try thisFunction(it, c);
    const args = try it.listOf(c.arg(1));
    return it.call(.{ .object = f }, c.arg(0), args);
}

fn fnBind(it: *Interp, c: *const Call) Err!Value {
    const target = try thisFunction(it, c);
    const rest = if (c.args.len > 1) try it.a.dupe(Value, c.args[1..]) else &.{};
    const o = try it.newObject(try it.getProto(target));
    o.class = .function;
    o.data = .{ .func = .{ .bound = .{ .target = target, .this = c.arg(0), .args = rest } } };
    // length and name from the target.
    var len: f64 = 0;
    if (try it.hasOwn(target, .{ .str = "length" })) {
        const l = try it.get(target, .{ .str = "length" });
        if (l == .number) {
            const t = num.toInteger(l.number);
            len = @max(0, t - @as(f64, @floatFromInt(rest.len)));
        }
    }
    const nv = try it.get(target, .{ .str = "name" });
    const name = if (nv == .string) nv.string else "";
    _ = try o.props.add(it.a, .{ .key = "length", .value = Value.num(len), .attrs = .{ .configurable = true } });
    _ = try o.props.add(it.a, .{ .key = "name", .value = Value.str(try std.mem.concat(it.a, u8, &.{ "bound ", name })), .attrs = .{ .configurable = true } });
    return .{ .object = o };
}

fn fnToString(it: *Interp, c: *const Call) Err!Value {
    const f = try thisFunction(it, c);
    if (f.data == .proxy) return Value.str("function () { [native code] }");
    switch (f.data.func) {
        .script => |s| {
            try it.chargeBytes(s.f.src.len);
            return Value.str(try ustr.fromUtf8(it.a, s.f.src));
        },
        .native => |n| return Value.str(try std.fmt.allocPrint(it.a, "function {s}() {{ [native code] }}", .{n.name})),
        .host => |h| return Value.str(try std.fmt.allocPrint(it.a, "function {s}() {{ [native code] }}", .{try ustr.fromUtf8(it.a, h.name)})),
        .bound => return Value.str("function () { [native code] }"),
    }
}

// Error

const error_proto = [_]Native{
    ctorRef(.Error),
    .{ .name = "name", .value = struct {
        fn f(_: *Interp) Err!Value {
            return Value.str("Error");
        }
    }.f },
    .{ .name = "message", .value = struct {
        fn f(_: *Interp) Err!Value {
            return Value.str("");
        }
    }.f },
    method("toString", errToString, 0),
};

fn nativeErrorProto(comptime kind: ErrorKind) [3]Native {
    return .{
        ctorRef(I.errorCtor(kind)),
        .{ .name = "name", .value = struct {
            fn f(_: *Interp) Err!Value {
                return Value.str(kind.name());
            }
        }.f },
        .{ .name = "message", .value = struct {
            fn f(_: *Interp) Err!Value {
                return Value.str("");
            }
        }.f },
    };
}

fn errorCtor(comptime kind: ErrorKind) I.NativeFn {
    return struct {
        fn f(it: *Interp, c: *const Call) Err!Value {
            const o = try it.newObject(if (c.new_target) |nt| try it.protoFromCtor(nt, I.errorProto(kind)) else try it.intrinsic(I.errorProto(kind)));
            o.class = .error_;
            if (c.arg(0) != .undefined) {
                const msg = try it.toString(c.arg(0));
                _ = try o.props.add(it.a, .{ .key = "message", .value = Value.str(msg), .attrs = Attrs.hidden });
            }
            _ = try o.props.add(it.a, .{ .key = "lineNumber", .value = Value.num(@floatFromInt(it.line)), .attrs = Attrs.hidden });
            return .{ .object = o };
        }
    }.f;
}

fn errToString(it: *Interp, c: *const Call) Err!Value {
    if (c.this != .object) return it.throwError(.type_error, "Error.prototype.toString called on a non-object", .{});
    const name_v = try it.get(c.this.object, .{ .str = "name" });
    const name = if (name_v == .undefined) "Error" else try it.toString(name_v);
    const msg_v = try it.get(c.this.object, .{ .str = "message" });
    const msg = if (msg_v == .undefined) "" else try it.toString(msg_v);
    if (msg.len == 0) return Value.str(name);
    if (name.len == 0) return Value.str(msg);
    return Value.str(try std.mem.concat(it.a, u8, &.{ name, ": ", msg }));
}

// Boolean

const boolean_proto = [_]Native{
    ctorRef(.Boolean),
    method("toString", boolToString, 0),
    method("valueOf", boolValueOf, 0),
};

fn ctorBoolean(it: *Interp, c: *const Call) Err!Value {
    const b = Value.bool_(Interp.toBoolean(c.arg(0)));
    if (c.new_target == null) return b;
    const o = try it.toObject(b);
    o.proto = try it.protoFromCtor(c.new_target.?, .boolean_proto);
    return .{ .object = o };
}

fn thisBool(it: *Interp, c: *const Call) Err!bool {
    switch (c.this) {
        .boolean => |b| return b,
        .object => |o| if (o.class == .boolean and o.data == .prim) return o.data.prim.boolean,
        else => {},
    }
    return it.throwError(.type_error, "not a Boolean", .{});
}

fn boolToString(it: *Interp, c: *const Call) Err!Value {
    return Value.str(if (try thisBool(it, c)) "true" else "false");
}

fn boolValueOf(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_(try thisBool(it, c));
}

// Number

const number_statics = [_]Native{
    protoRef(.number_proto),
    constant("MAX_VALUE", std.math.floatMax(f64)),
    constant("MIN_VALUE", 5e-324),
    constant("NaN", std.math.nan(f64)),
    constant("NEGATIVE_INFINITY", -std.math.inf(f64)),
    constant("POSITIVE_INFINITY", std.math.inf(f64)),
    method("isNaN", numIsNaN, 1),
    method("isFinite", numIsFinite, 1),
    method("isInteger", numIsInteger, 1),
    constant("EPSILON", std.math.floatEps(f64)),
    constant("MAX_SAFE_INTEGER", 9007199254740991),
    constant("MIN_SAFE_INTEGER", -9007199254740991),
    method("isSafeInteger", numIsSafeInteger, 1),
    intrinsicValue("parseFloat", .parse_float, Attrs.hidden),
    intrinsicValue("parseInt", .parse_int, Attrs.hidden),
};

const number_proto = [_]Native{
    ctorRef(.Number),
    method("toString", numToString, 1),
    method("toLocaleString", numToLocaleString, 0),
    method("valueOf", numValueOf, 0),
    method("toFixed", numToFixed, 1),
    method("toExponential", numToExponential, 1),
    method("toPrecision", numToPrecision, 1),
};

fn ctorNumber(it: *Interp, c: *const Call) Err!Value {
    const x = Value.num(if (c.args.len == 0) 0 else try it.toNumber(c.arg(0)));
    if (c.new_target == null) return x;
    const o = try it.toObject(x);
    o.proto = try it.protoFromCtor(c.new_target.?, .number_proto);
    return .{ .object = o };
}

fn numIsNaN(_: *Interp, c: *const Call) Err!Value {
    return Value.bool_(c.arg(0) == .number and std.math.isNan(c.arg(0).number));
}

fn numIsFinite(_: *Interp, c: *const Call) Err!Value {
    return Value.bool_(c.arg(0) == .number and std.math.isFinite(c.arg(0).number));
}

fn numIsInteger(_: *Interp, c: *const Call) Err!Value {
    const v = c.arg(0);
    return Value.bool_(v == .number and std.math.isFinite(v.number) and @trunc(v.number) == v.number);
}

fn numIsSafeInteger(_: *Interp, c: *const Call) Err!Value {
    const v = c.arg(0);
    return Value.bool_(v == .number and std.math.isFinite(v.number) and @trunc(v.number) == v.number and @abs(v.number) <= 9007199254740991);
}

fn thisNumber(it: *Interp, c: *const Call) Err!f64 {
    switch (c.this) {
        .number => |x| return x,
        .object => |o| if (o.class == .number and o.data == .prim) return o.data.prim.number,
        else => {},
    }
    return it.throwError(.type_error, "not a Number", .{});
}

fn numValueOf(it: *Interp, c: *const Call) Err!Value {
    return Value.num(try thisNumber(it, c));
}

fn numToString(it: *Interp, c: *const Call) Err!Value {
    const x = try thisNumber(it, c);
    const radix: f64 = if (c.arg(0) == .undefined) 10 else try it.toInteger(c.arg(0));
    if (radix < 2 or radix > 36) return it.throwError(.range_error, "toString() radix must be between 2 and 36", .{});
    if (radix == 10) return Value.str(try num.toString(it.a, x));
    return Value.str(try num.toRadixString(it.a, x, @intFromFloat(radix)));
}

fn numToLocaleString(it: *Interp, c: *const Call) Err!Value {
    const x = try thisNumber(it, c);
    if (!std.math.isFinite(x)) return Value.str(try num.toString(it.a, x));
    // en-US: grouped thousands, at most three decimals.
    const fixed = try num.toFixedExact(it.a, x, 3);
    var t = fixed;
    while (t[t.len - 1] == '0') t = t[0 .. t.len - 1];
    if (t[t.len - 1] == '.') t = t[0 .. t.len - 1];
    return Value.str(try num.groupThousands(it.a, t, ',', '.'));
}

fn numToFixed(it: *Interp, c: *const Call) Err!Value {
    const x = try thisNumber(it, c);
    const f = try it.toInteger(c.arg(0));
    if (f < 0 or f > 100) return it.throwError(.range_error, "toFixed() digits argument must be between 0 and 100", .{});
    return Value.str(try num.toFixedExact(it.a, x, @intFromFloat(f)));
}

fn numToPrecision(it: *Interp, c: *const Call) Err!Value {
    const x = try thisNumber(it, c);
    if (c.arg(0) == .undefined) return Value.str(try num.toString(it.a, x));
    const p = try it.toInteger(c.arg(0));
    if (!std.math.isFinite(x)) return Value.str(try num.toString(it.a, x));
    if (p < 1 or p > 100) return it.throwError(.range_error, "toPrecision() argument must be between 1 and 100", .{});
    return Value.str(try num.toPrecision(it.a, x, @intFromFloat(p)));
}

fn numToExponential(it: *Interp, c: *const Call) Err!Value {
    const x = try thisNumber(it, c);
    const f = try it.toInteger(c.arg(0));
    if (!std.math.isFinite(x)) return Value.str(try num.toString(it.a, x));
    if (f < 0 or f > 100) return it.throwError(.range_error, "toExponential() argument must be between 0 and 100", .{});
    return Value.str(try num.toExponential(it.a, x, if (c.arg(0) == .undefined) null else @as(u32, @intFromFloat(f))));
}

// Math

const math_natives = [_]Native{
    tag("Math"),
    constant("E", std.math.e),
    constant("LN10", std.math.ln10),
    constant("LN2", std.math.ln2),
    constant("LOG2E", std.math.log2e),
    constant("LOG10E", std.math.log10e),
    constant("PI", std.math.pi),
    constant("SQRT1_2", std.math.sqrt1_2),
    constant("SQRT2", std.math.sqrt2),
    method("abs", math1(mAbs), 1),
    method("acos", math1(mAcos), 1),
    method("asin", math1(mAsin), 1),
    method("atan", math1(mAtan), 1),
    method("atan2", mAtan2, 2),
    method("ceil", math1(mCeil), 1),
    method("cos", math1(mCos), 1),
    method("exp", math1(mExp), 1),
    method("floor", math1(mFloor), 1),
    method("log", math1(mLog), 1),
    method("max", mMax, 2),
    method("min", mMin, 2),
    method("pow", mPow, 2),
    method("random", mRandom, 0),
    method("round", math1(mRound), 1),
    method("sin", math1(mSin), 1),
    method("sqrt", math1(mSqrt), 1),
    method("tan", math1(mTan), 1),
    method("log10", math1(mLog10), 1),
    method("trunc", math1(mTrunc), 1),
    method("sign", math1(mSign), 1),
    method("acosh", math1(mAcosh), 1),
    method("asinh", math1(mAsinh), 1),
    method("atanh", math1(mAtanh), 1),
    method("cbrt", math1(mCbrt), 1),
    method("clz32", mClz32, 1),
    method("cosh", math1(mCosh), 1),
    method("expm1", math1(mExpm1), 1),
    method("fround", math1(mFround), 1),
    method("hypot", mHypot, 2),
    method("imul", mImul, 2),
    method("log1p", math1(mLog1p), 1),
    method("log2", math1(mLog2), 1),
    method("sinh", math1(mSinh), 1),
    method("tanh", math1(mTanh), 1),
};

fn mAcosh(x: f64) f64 {
    return std.math.acosh(x);
}
fn mAsinh(x: f64) f64 {
    return std.math.asinh(x);
}
fn mAtanh(x: f64) f64 {
    return std.math.atanh(x);
}
fn mCbrt(x: f64) f64 {
    return std.math.cbrt(x);
}
fn mCosh(x: f64) f64 {
    return std.math.cosh(x);
}
fn mSinh(x: f64) f64 {
    return std.math.sinh(x);
}
fn mTanh(x: f64) f64 {
    return std.math.tanh(x);
}
fn mExpm1(x: f64) f64 {
    return std.math.expm1(x);
}
fn mLog1p(x: f64) f64 {
    return std.math.log1p(x);
}
fn mLog2(x: f64) f64 {
    return @log2(x);
}
fn mFround(x: f64) f64 {
    return @floatCast(@as(f32, @floatCast(x)));
}

fn mClz32(it: *Interp, c: *const Call) Err!Value {
    const n = try it.toUint32(c.arg(0));
    return Value.num(@floatFromInt(@clz(n)));
}

fn mImul(it: *Interp, c: *const Call) Err!Value {
    const a = try it.toUint32(c.arg(0));
    const b = try it.toUint32(c.arg(1));
    const p: i32 = @bitCast(a *% b);
    return Value.num(@floatFromInt(p));
}

/// Math.hypot: every argument converted first; an infinity wins over
/// NaN; scaled so the squares do not overflow.
fn mHypot(it: *Interp, c: *const Call) Err!Value {
    const xs = try it.a.alloc(f64, c.args.len);
    for (c.args, xs) |a, *x| x.* = try it.toNumber(a);
    var nan = false;
    var big: f64 = 0;
    for (xs) |x| {
        if (std.math.isInf(x)) return Value.num(std.math.inf(f64));
        if (std.math.isNan(x)) nan = true else big = @max(big, @abs(x));
    }
    if (nan) return Value.num(std.math.nan(f64));
    if (big == 0) return Value.num(0);
    var sum: f64 = 0;
    var comp: f64 = 0;
    for (xs) |x| {
        const r = x / big;
        // Kahan summation of the squares.
        const y = r * r - comp;
        const t = sum + y;
        comp = (t - sum) - y;
        sum = t;
    }
    return Value.num(@sqrt(sum) * big);
}

fn math1(comptime f: fn (f64) f64) I.NativeFn {
    return struct {
        fn g(it: *Interp, c: *const Call) Err!Value {
            return Value.num(f(try it.toNumber(c.arg(0))));
        }
    }.g;
}

fn mAcos(x: f64) f64 {
    return std.math.acos(x);
}
fn mAsin(x: f64) f64 {
    return std.math.asin(x);
}
fn mAtan(x: f64) f64 {
    return std.math.atan(x);
}
fn mAbs(x: f64) f64 {
    return @abs(x);
}
fn mCeil(x: f64) f64 {
    return @ceil(x);
}
fn mFloor(x: f64) f64 {
    return @floor(x);
}
fn mCos(x: f64) f64 {
    return @cos(x);
}
fn mSin(x: f64) f64 {
    return @sin(x);
}
fn mTan(x: f64) f64 {
    return @tan(x);
}
fn mExp(x: f64) f64 {
    return @exp(x);
}
fn mLog(x: f64) f64 {
    return @log(x);
}
fn mLog10(x: f64) f64 {
    return @log10(x);
}
fn mSqrt(x: f64) f64 {
    return @sqrt(x);
}
fn mTrunc(x: f64) f64 {
    return @trunc(x);
}
fn mSign(x: f64) f64 {
    if (std.math.isNan(x) or x == 0) return x;
    return if (x > 0) 1 else -1;
}
fn mRound(x: f64) f64 {
    if (std.math.isNan(x) or std.math.isInf(x)) return x;
    if (x == 0) return x;
    if (x > 0 and x < 0.5) return 0;
    if (x < 0 and x >= -0.5) return -0.0;
    const f = @floor(x);
    return if (x - f >= 0.5) f + 1 else f;
}

fn mAtan2(it: *Interp, c: *const Call) Err!Value {
    const y = try it.toNumber(c.arg(0));
    const x = try it.toNumber(c.arg(1));
    return Value.num(std.math.atan2(y, x));
}

fn mPow(it: *Interp, c: *const Call) Err!Value {
    const x = try it.toNumber(c.arg(0));
    const y = try it.toNumber(c.arg(1));
    return Value.num(exec.pow(x, y));
}

fn mMax(it: *Interp, c: *const Call) Err!Value {
    var r = -std.math.inf(f64);
    var nan = false;
    for (c.args) |a| {
        const x = try it.toNumber(a);
        if (std.math.isNan(x)) nan = true;
        if (x > r or (x == 0 and r == 0 and !std.math.signbit(x))) r = x;
    }
    return Value.num(if (nan) std.math.nan(f64) else r);
}

fn mMin(it: *Interp, c: *const Call) Err!Value {
    var r = std.math.inf(f64);
    var nan = false;
    for (c.args) |a| {
        const x = try it.toNumber(a);
        if (std.math.isNan(x)) nan = true;
        if (x < r or (x == 0 and r == 0 and std.math.signbit(x))) r = x;
    }
    return Value.num(if (nan) std.math.nan(f64) else r);
}

/// Deterministic: a sandboxed run must not depend on outside state.
fn mRandom(it: *Interp, _: *const Call) Err!Value {
    var x = it.seed;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    it.seed = x;
    return Value.num(@as(f64, @floatFromInt(x >> 11)) / 9007199254740992.0);
}
