//! Proxy (ES2015 9.5 with the later invariant checks): the constructor,
//! Proxy.revocable, and the internal methods of proxy objects, which
//! interp.zig calls for objects of class .proxy.

const std = @import("std");
const I = @import("interp.zig");
const B = @import("builtins.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Err = I.Err;
const Key = I.Key;
const Own = I.Own;
const Desc = I.Desc;
const Attrs = I.Attrs;

pub const statics = [_]Native{
    B.method("revocable", revocable, 2),
};

/// new Proxy(target, handler).
pub fn ctor(it: *Interp, c: *const Call) Err!Value {
    if (c.new_target == null) return it.throwError(.type_error, "Proxy must be called with new", .{});
    return .{ .object = try create(it, c.arg(0), c.arg(1)) };
}

fn create(it: *Interp, target: Value, handler: Value) Err!*Object {
    if (target != .object or handler != .object) return it.throwError(.type_error, "a proxy's target and handler must be objects", .{});
    const o = try it.newObject(null);
    o.class = .proxy;
    o.data = .{ .proxy = .{ .target = target.object, .handler = handler.object, .call = target.object.callable(), .construct = target.object.isCtor() } };
    return o;
}

fn revocable(it: *Interp, c: *const Call) Err!Value {
    const p = try create(it, c.arg(0), c.arg(1));
    const revoke = try it.newNative(revokeFn, 0, "");
    revoke.data.func.native.data = .{ .object = p };
    const r = try it.newPlain();
    try it.addData(r, "proxy", .{ .object = p });
    try it.addData(r, "revoke", .{ .object = revoke });
    return .{ .object = r };
}

fn revokeFn(_: *Interp, c: *const Call) Err!Value {
    const d = &c.callee.data.func.native.data;
    if (d.* == .object) {
        const p = d.object;
        p.data.proxy.target = null;
        p.data.proxy.handler = null;
        d.* = .null;
    }
    return .undefined;
}

const Parts = struct { target: *Object, handler: *Object };

/// The target and handler, a TypeError once revoked.
fn parts(it: *Interp, o: *Object) Err!Parts {
    try it.budget.checkStack();
    const p = o.data.proxy;
    const h = p.handler orelse return it.throwError(.type_error, "the proxy is revoked", .{});
    return .{ .target = p.target.?, .handler = h };
}

/// The handler's trap, null when it has none.
fn trap(it: *Interp, h: *Object, comptime name: []const u8) Err!?Value {
    const f = try it.get(h, .{ .str = name });
    if (f == .undefined or f == .null) return null;
    if (!f.isCallable()) return it.throwError(.type_error, "the proxy's " ++ name ++ " trap is not a function", .{});
    return f;
}

fn invariant(it: *Interp, comptime what: []const u8) Err {
    return it.throwError(.type_error, "proxy " ++ what, .{});
}

pub fn getProto(it: *Interp, o: *Object) Err!?*Object {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "getPrototypeOf")) orelse return it.getProto(p.target);
    const r = try it.call(t, .{ .object = p.handler }, &.{.{ .object = p.target }});
    if (r != .object and r != .null) return invariant(it, "getPrototypeOf trap returned neither an object nor null");
    const proto: ?*Object = if (r == .object) r.object else null;
    if (try it.isExtensible(p.target)) return proto;
    if (try it.getProto(p.target) != proto) return invariant(it, "getPrototypeOf trap disagrees with a non-extensible target");
    return proto;
}

pub fn setProto(it: *Interp, o: *Object, v: ?*Object) Err!bool {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "setPrototypeOf")) orelse return it.setProto(p.target, v);
    const arg: Value = if (v) |x| .{ .object = x } else .null;
    if (!Interp.toBoolean(try it.call(t, .{ .object = p.handler }, &.{ .{ .object = p.target }, arg }))) return false;
    if (try it.isExtensible(p.target)) return true;
    if (try it.getProto(p.target) != v) return invariant(it, "setPrototypeOf trap disagrees with a non-extensible target");
    return true;
}

pub fn isExtensible(it: *Interp, o: *Object) Err!bool {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "isExtensible")) orelse return it.isExtensible(p.target);
    const r = Interp.toBoolean(try it.call(t, .{ .object = p.handler }, &.{.{ .object = p.target }}));
    if (r != try it.isExtensible(p.target)) return invariant(it, "isExtensible trap disagrees with its target");
    return r;
}

pub fn preventExtensions(it: *Interp, o: *Object) Err!bool {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "preventExtensions")) orelse return it.preventExtensions(p.target);
    const r = Interp.toBoolean(try it.call(t, .{ .object = p.handler }, &.{.{ .object = p.target }}));
    if (r and try it.isExtensible(p.target)) return invariant(it, "preventExtensions trap returned true for an extensible target");
    return r;
}

/// A complete descriptor as an Own.
fn completeOwn(d: Desc) Own {
    var o: Own = .{ .attrs = .{ .enumerable = d.enumerable orelse false, .configurable = d.configurable orelse false } };
    if (d.isAccessor()) {
        o.attrs.accessor = true;
        if (d.get) |g| o.getter = if (g == .object) g.object else null;
        if (d.set) |s| o.setter = if (s == .object) s.object else null;
    } else {
        o.value = d.value orelse .undefined;
        o.attrs.writable = d.writable orelse false;
    }
    return o;
}

fn sameFn(a: ?Value, b: ?*Object) bool {
    const x = a orelse return true;
    if (x == .object) return b != null and x.object == b.?;
    return b == null;
}

/// IsCompatiblePropertyDescriptor (ValidateAndApplyPropertyDescriptor
/// without an object).
fn compatible(it: *Interp, extensible: bool, d: Desc, cur: ?Own) Err!bool {
    const c = cur orelse return extensible;
    if (!c.attrs.configurable) {
        if (d.configurable == true) return false;
        if (d.enumerable) |e| if (e != c.attrs.enumerable) return false;
        if (!d.isData() and !d.isAccessor()) return true;
        if (d.isAccessor() != c.attrs.accessor) return false;
        if (c.attrs.accessor) {
            if (!sameFn(d.get, c.getter) or !sameFn(d.set, c.setter)) return false;
        } else if (!c.attrs.writable) {
            if (d.writable == true) return false;
            if (d.value) |v| if (!try it.same(v, c.value)) return false;
        }
    }
    return true;
}

pub fn getOwn(it: *Interp, o: *Object, key: Key) Err!?Own {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "getOwnPropertyDescriptor")) orelse return it.getOwn(p.target, key);
    const r = try it.call(t, .{ .object = p.handler }, &.{ .{ .object = p.target }, try it.keyValue(key) });
    if (r != .object and r != .undefined) return invariant(it, "getOwnPropertyDescriptor trap returned neither an object nor undefined");
    const target_desc = try it.getOwn(p.target, key);
    if (r == .undefined) {
        const td = target_desc orelse return null;
        if (!td.attrs.configurable) return invariant(it, "getOwnPropertyDescriptor trap hid a non-configurable property");
        if (!try it.isExtensible(p.target)) return invariant(it, "getOwnPropertyDescriptor trap hid a property of a non-extensible target");
        return null;
    }
    const extensible = try it.isExtensible(p.target);
    const d = try it.toDesc(r);
    const result = completeOwn(d);
    var full = d;
    full.configurable = result.attrs.configurable;
    full.enumerable = result.attrs.enumerable;
    if (result.attrs.accessor) {
        full.get = d.get orelse .undefined;
        full.set = d.set orelse .undefined;
    } else {
        full.value = result.value;
        full.writable = result.attrs.writable;
    }
    if (!try compatible(it, extensible, full, target_desc)) return invariant(it, "getOwnPropertyDescriptor trap returned an incompatible descriptor");
    if (!result.attrs.configurable) {
        const td = target_desc orelse return invariant(it, "getOwnPropertyDescriptor trap reported a non-configurable property the target lacks");
        if (td.attrs.configurable) return invariant(it, "getOwnPropertyDescriptor trap reported a configurable property as non-configurable");
        if (!result.attrs.accessor and !result.attrs.writable and !td.attrs.accessor and td.attrs.writable)
            return invariant(it, "getOwnPropertyDescriptor trap reported a writable property as non-writable");
    }
    return result;
}

/// FromPropertyDescriptor of a partial descriptor.
fn descObject(it: *Interp, d: Desc) Err!Value {
    const o = try it.newPlain();
    if (d.value) |v| try it.addData(o, "value", v);
    if (d.writable) |w| try it.addData(o, "writable", Value.bool_(w));
    if (d.get) |g| try it.addData(o, "get", g);
    if (d.set) |s| try it.addData(o, "set", s);
    if (d.enumerable) |e| try it.addData(o, "enumerable", Value.bool_(e));
    if (d.configurable) |c| try it.addData(o, "configurable", Value.bool_(c));
    return .{ .object = o };
}

pub fn defineOwn(it: *Interp, o: *Object, key: Key, d: Desc, throw: bool) Err!bool {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "defineProperty")) orelse return it.defineOwn(p.target, key, d, throw);
    const ok = Interp.toBoolean(try it.call(t, .{ .object = p.handler }, &.{ .{ .object = p.target }, try it.keyValue(key), try descObject(it, d) }));
    if (!ok) return it.reject(throw, key, "define");
    const target_desc = try it.getOwn(p.target, key);
    const extensible = try it.isExtensible(p.target);
    const config_false = d.configurable == false;
    if (target_desc) |td| {
        if (!try compatible(it, extensible, d, td)) return invariant(it, "defineProperty trap accepted an incompatible descriptor");
        if (config_false and td.attrs.configurable) return invariant(it, "defineProperty trap made a configurable property non-configurable");
        if (!td.attrs.accessor and !td.attrs.configurable and td.attrs.writable and d.writable == false)
            return invariant(it, "defineProperty trap made a writable property non-writable");
    } else {
        if (!extensible) return invariant(it, "defineProperty trap added a property to a non-extensible target");
        if (config_false) return invariant(it, "defineProperty trap added a non-configurable property the target lacks");
    }
    return true;
}

pub fn has(it: *Interp, o: *Object, key: Key) Err!bool {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "has")) orelse return it.hasProperty(p.target, key);
    const r = Interp.toBoolean(try it.call(t, .{ .object = p.handler }, &.{ .{ .object = p.target }, try it.keyValue(key) }));
    if (!r) if (try it.getOwn(p.target, key)) |td| {
        if (!td.attrs.configurable) return invariant(it, "has trap hid a non-configurable property");
        if (!try it.isExtensible(p.target)) return invariant(it, "has trap hid a property of a non-extensible target");
    };
    return r;
}

pub fn get(it: *Interp, o: *Object, key: Key, receiver: Value) Err!Value {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "get")) orelse return it.getWith(p.target, key, receiver);
    const r = try it.call(t, .{ .object = p.handler }, &.{ .{ .object = p.target }, try it.keyValue(key), receiver });
    if (try it.getOwn(p.target, key)) |td| if (!td.attrs.configurable) {
        if (!td.attrs.accessor and !td.attrs.writable and !try it.same(r, td.value))
            return invariant(it, "get trap reported another value for a non-writable, non-configurable property");
        if (td.attrs.accessor and td.getter == null and r != .undefined)
            return invariant(it, "get trap reported a value for a property without a getter");
    };
    return r;
}

pub fn set(it: *Interp, o: *Object, key: Key, v: Value, receiver: Value) Err!bool {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "set")) orelse return it.setWith(p.target, key, v, receiver);
    if (!Interp.toBoolean(try it.call(t, .{ .object = p.handler }, &.{ .{ .object = p.target }, try it.keyValue(key), v, receiver }))) return false;
    if (try it.getOwn(p.target, key)) |td| if (!td.attrs.configurable) {
        if (!td.attrs.accessor and !td.attrs.writable and !try it.same(v, td.value))
            return invariant(it, "set trap changed a non-writable, non-configurable property");
        if (td.attrs.accessor and td.setter == null)
            return invariant(it, "set trap set a property without a setter");
    };
    return true;
}

pub fn delete(it: *Interp, o: *Object, key: Key, throw: bool) Err!bool {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "deleteProperty")) orelse return it.delete(p.target, key, throw);
    if (!Interp.toBoolean(try it.call(t, .{ .object = p.handler }, &.{ .{ .object = p.target }, try it.keyValue(key) }))) return it.reject(throw, key, "delete");
    const td = (try it.getOwn(p.target, key)) orelse return true;
    if (!td.attrs.configurable) return invariant(it, "deleteProperty trap deleted a non-configurable property");
    if (!try it.isExtensible(p.target)) return invariant(it, "deleteProperty trap deleted a property of a non-extensible target");
    return true;
}

/// Keys by content (the trap's keys are checked against the target's
/// with a set: a scan for each would take time in proportion to the
/// square of their number).
const KeyCtx = struct {
    pub fn hash(_: KeyCtx, k: Key) u64 {
        return switch (k) {
            .idx => |i| std.hash.Wyhash.hash(1, std.mem.asBytes(&i)),
            .str => |s| std.hash.Wyhash.hash(2, s),
        };
    }
    pub fn eql(_: KeyCtx, a: Key, b: Key) bool {
        return switch (a) {
            .idx => |i| b == .idx and b.idx == i,
            .str => |s| b == .str and std.mem.eql(u8, s, b.str),
        };
    }
};
const KeySet = std.HashMapUnmanaged(Key, void, KeyCtx, std.hash_map.default_max_load_percentage);

/// [[OwnPropertyKeys]]: all keys (strings then symbols as the trap gave
/// them); `only_enumerable` and `symbols` filter them as ownKeysOf does.
pub fn ownKeys(it: *Interp, o: *Object, only_enumerable: bool, symbols: bool) Err![]Key {
    const all = try ownKeysAll(it, o);
    var out: std.ArrayList(Key) = .empty;
    for (all) |k| {
        if (k.isSym() and !symbols) continue;
        if (only_enumerable) {
            const d = (try getOwn(it, o, k)) orelse continue;
            if (!d.attrs.enumerable) continue;
        }
        try out.append(it.a, k);
    }
    return out.items;
}

fn ownKeysAll(it: *Interp, o: *Object) Err![]Key {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "ownKeys")) orelse return it.ownPropertyKeys(p.target);
    const r = try it.call(t, .{ .object = p.handler }, &.{.{ .object = p.target }});
    if (r != .object) return invariant(it, "ownKeys trap returned a non-object");
    const n = try it.lengthOf(r.object);
    if (n > it.budget.limits.max_array) return it.throwError(.range_error, "too many keys", .{});
    var keys: std.ArrayList(Key) = .empty;
    // The keys not yet matched with the target's.
    var unchecked: KeySet = .empty;
    for (0..n) |i| {
        try it.step(1);
        const v = try it.get(r.object, .{ .idx = @intCast(i) });
        if (v != .string and v != .symbol) return invariant(it, "ownKeys trap returned a key that is neither a string nor a symbol");
        const k = try it.toKey(v);
        const gop = try unchecked.getOrPut(it.a, k);
        if (gop.found_existing) return invariant(it, "ownKeys trap returned a key twice");
        try keys.append(it.a, k);
    }
    const extensible = try it.isExtensible(p.target);
    const target_keys = try it.ownPropertyKeys(p.target);
    var config: std.ArrayList(Key) = .empty;
    var nonconfig: std.ArrayList(Key) = .empty;
    for (target_keys) |k| {
        try it.step(1);
        const d = try it.getOwn(p.target, k);
        if (d != null and !d.?.attrs.configurable) try nonconfig.append(it.a, k) else try config.append(it.a, k);
    }
    if (extensible and nonconfig.items.len == 0) return keys.items;
    for (nonconfig.items) |k| {
        try it.chargeKey(k);
        if (!unchecked.remove(k)) return invariant(it, "ownKeys trap left out a non-configurable key");
    }
    if (extensible) return keys.items;
    for (config.items) |k| {
        try it.chargeKey(k);
        if (!unchecked.remove(k)) return invariant(it, "ownKeys trap left out a key of a non-extensible target");
    }
    if (unchecked.count() > 0) return invariant(it, "ownKeys trap added a key to a non-extensible target");
    return keys.items;
}

pub fn call(it: *Interp, o: *Object, this: Value, args: []const Value) Err!Value {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "apply")) orelse return it.call(.{ .object = p.target }, this, args);
    const arr = try it.newArray(args);
    return it.call(t, .{ .object = p.handler }, &.{ .{ .object = p.target }, this, .{ .object = arr } });
}

pub fn construct(it: *Interp, o: *Object, args: []const Value, new_target: *Object) Err!Value {
    const p = try parts(it, o);
    const t = (try trap(it, p.handler, "construct")) orelse return it.constructWith(p.target, args, new_target);
    const arr = try it.newArray(args);
    const r = try it.call(t, .{ .object = p.handler }, &.{ .{ .object = p.target }, .{ .object = arr }, .{ .object = new_target } });
    if (r != .object) return invariant(it, "construct trap returned a non-object");
    return r;
}
