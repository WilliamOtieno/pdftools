//! Reflect (ES2015 26.1): the internal methods of objects as functions.

const I = @import("interp.zig");
const B = @import("builtins.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Err = I.Err;

const method = B.method;

pub const natives = [_]Native{
    method("apply", apply, 3),
    method("construct", construct, 2),
    method("defineProperty", defineProperty, 3),
    method("deleteProperty", deleteProperty, 2),
    method("get", get, 2),
    method("getOwnPropertyDescriptor", getOwnPropertyDescriptor, 2),
    method("getPrototypeOf", getPrototypeOf, 1),
    method("has", has, 2),
    method("isExtensible", isExtensible, 1),
    method("ownKeys", ownKeys, 1),
    method("preventExtensions", preventExtensions, 1),
    method("set", set, 3),
    method("setPrototypeOf", setPrototypeOf, 2),
    B.tag("Reflect"),
};

fn target(it: *Interp, c: *const Call, comptime name: []const u8) Err!*Object {
    const v = c.arg(0);
    if (v != .object) return it.throwError(.type_error, "Reflect." ++ name ++ " called on a non-object", .{});
    return v.object;
}

fn apply(it: *Interp, c: *const Call) Err!Value {
    const f = c.arg(0);
    if (!f.isCallable()) return it.throwError(.type_error, "Reflect.apply: not a function", .{});
    if (c.arg(2) != .object) return it.throwError(.type_error, "Reflect.apply: the arguments are not an object", .{});
    return it.call(f, c.arg(1), try it.listOf(c.arg(2)));
}

fn construct(it: *Interp, c: *const Call) Err!Value {
    const f = c.arg(0);
    if (f != .object or !f.object.isCtor()) return it.throwError(.type_error, "Reflect.construct: not a constructor", .{});
    const nt = if (c.args.len > 2) c.args[2] else f;
    if (nt != .object or !nt.object.isCtor()) return it.throwError(.type_error, "Reflect.construct: new.target is not a constructor", .{});
    if (c.arg(1) != .object) return it.throwError(.type_error, "Reflect.construct: the arguments are not an object", .{});
    return it.constructWith(f.object, try it.listOf(c.arg(1)), nt.object);
}

fn defineProperty(it: *Interp, c: *const Call) Err!Value {
    const o = try target(it, c, "defineProperty");
    const key = try it.toKey(c.arg(1));
    const d = try it.toDesc(c.arg(2));
    return Value.bool_(try it.defineOwn(o, key, d, false));
}

fn deleteProperty(it: *Interp, c: *const Call) Err!Value {
    const o = try target(it, c, "deleteProperty");
    return Value.bool_(try it.delete(o, try it.toKey(c.arg(1)), false));
}

fn get(it: *Interp, c: *const Call) Err!Value {
    const o = try target(it, c, "get");
    const key = try it.toKey(c.arg(1));
    return it.getWith(o, key, if (c.args.len > 2) c.args[2] else .{ .object = o });
}

fn getOwnPropertyDescriptor(it: *Interp, c: *const Call) Err!Value {
    const o = try target(it, c, "getOwnPropertyDescriptor");
    const p = (try it.getOwn(o, try it.toKey(c.arg(1)))) orelse return .undefined;
    return it.fromDesc(p);
}

fn getPrototypeOf(it: *Interp, c: *const Call) Err!Value {
    const o = try target(it, c, "getPrototypeOf");
    return if (try it.getProto(o)) |p| .{ .object = p } else .null;
}

fn has(it: *Interp, c: *const Call) Err!Value {
    const o = try target(it, c, "has");
    return Value.bool_(try it.hasProperty(o, try it.toKey(c.arg(1))));
}

fn isExtensible(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_(try it.isExtensible(try target(it, c, "isExtensible")));
}

fn ownKeys(it: *Interp, c: *const Call) Err!Value {
    const o = try target(it, c, "ownKeys");
    return B.keysArray(it, try it.ownPropertyKeys(o));
}

fn preventExtensions(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_(try it.preventExtensions(try target(it, c, "preventExtensions")));
}

fn set(it: *Interp, c: *const Call) Err!Value {
    const o = try target(it, c, "set");
    const key = try it.toKey(c.arg(1));
    return Value.bool_(try it.setWith(o, key, c.arg(2), if (c.args.len > 3) c.args[3] else .{ .object = o }));
}

fn setPrototypeOf(it: *Interp, c: *const Call) Err!Value {
    const o = try target(it, c, "setPrototypeOf");
    const p = c.arg(1);
    if (p != .object and p != .null) return it.throwError(.type_error, "Reflect.setPrototypeOf: the prototype is neither an object nor null", .{});
    return Value.bool_(try it.setProto(o, if (p == .object) p.object else null));
}
