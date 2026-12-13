//! Map, Set, WeakMap and WeakSet (ES2015 23.1-23.4), and the iterators
//! of Map and Set.
//!
//! The entries of a collection are a list in insertion order with a hash
//! index on SameValueZero; a deleted entry stays as a hole, so iterators
//! (which hold a position in the list) see entries added after them and
//! skip deleted ones, as the specification has it. When holes outnumber
//! entries the list is compacted and the open iterators moved to match.
//! The weak collections hold their keys like the others: a run's memory
//! is never collected, so there is nothing to be weak against.

const std = @import("std");
const I = @import("interp.zig");
const B = @import("builtins.zig");
const exec = @import("exec.zig");
const b_array = @import("b_array.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Err = I.Err;
const Key = I.Key;
const WellKnown = I.WellKnown;
const method = B.method;

pub const Kind = enum { map, set, weakmap, weakset };

pub const Entry = struct { key: Value, value: Value = .undefined, live: bool = true };

/// Hashing for SameValueZero (keys are stored with -0 made +0).
const KeyCtx = struct {
    pub fn hash(_: KeyCtx, k: Value) u64 {
        return switch (k) {
            .undefined => 1,
            .null => 2,
            .boolean => |b| if (b) 3 else 4,
            .number => |x| if (std.math.isNan(x)) 5 else std.hash.Wyhash.hash(6, std.mem.asBytes(&x)),
            .string => |s| std.hash.Wyhash.hash(7, s),
            .symbol => |sy| std.hash.Wyhash.hash(8, std.mem.asBytes(&@intFromPtr(sy))),
            .object => |o| std.hash.Wyhash.hash(9, std.mem.asBytes(&@intFromPtr(o))),
        };
    }
    pub fn eql(_: KeyCtx, a: Value, b: Value) bool {
        return I.sameValueZero(a, b);
    }
};

pub const Coll = struct {
    kind: Kind,
    entries: std.ArrayList(Entry) = .empty,
    index: std.HashMapUnmanaged(Value, u32, KeyCtx, std.hash_map.default_max_load_percentage) = .empty,
    /// Live entries.
    size: u32 = 0,
    /// The iterators not done yet, to move when the list is compacted.
    iters: std.ArrayList(*IterState) = .empty,

    /// A string key is hashed and compared: its length counts.
    fn find(c: *const Coll, it: *Interp, k: Value) Err!?u32 {
        if (k == .string) try it.chargeBytes(2 * k.string.len);
        return c.index.get(normalize(k));
    }

    fn add(c: *Coll, it: *Interp, k0: Value, v: Value) Err!void {
        const k = normalize(k0);
        if (try c.find(it, k)) |i| {
            c.entries.items[i].value = v;
            return;
        }
        if (c.size >= it.budget.limits.max_array) return it.throwError(.range_error, "too many entries", .{});
        try it.step(1);
        try c.entries.append(it.a, .{ .key = k, .value = v });
        try c.index.put(it.a, k, @intCast(c.entries.items.len - 1));
        c.size += 1;
    }

    fn remove(c: *Coll, it: *Interp, k: Value) Err!bool {
        const i = (try c.find(it, k)) orelse return false;
        _ = c.index.remove(normalize(k));
        c.entries.items[i] = .{ .key = .undefined, .live = false };
        c.size -= 1;
        const dead = c.entries.items.len - c.size;
        if (dead > 32 and dead > c.size) try c.compact(it);
        return true;
    }

    fn clear(c: *Coll, it: *Interp) Err!void {
        try it.step(c.entries.items.len / 16 + 1);
        for (c.entries.items) |*e| e.* = .{ .key = .undefined, .live = false };
        c.index.clearRetainingCapacity();
        c.size = 0;
    }

    /// Drop the holes; an iterator at position p goes to the number of
    /// live entries before p.
    fn compact(c: *Coll, it: *Interp) Err!void {
        const n = c.entries.items.len;
        try it.step(n / 16 + 1);
        for (c.iters.items) |st| {
            try it.step(n / 64 + 1);
            var live: usize = 0;
            for (c.entries.items[0..@min(st.i, n)]) |e| {
                if (e.live) live += 1;
            }
            st.i = live;
        }
        var w: usize = 0;
        var bytes: usize = 0;
        for (c.entries.items) |e| if (e.live) {
            c.entries.items[w] = e;
            w += 1;
            if (e.key == .string) bytes += e.key.string.len;
        };
        c.entries.items.len = w;
        // The keys are hashed again.
        try it.chargeBytes(bytes);
        c.index.clearRetainingCapacity();
        for (c.entries.items, 0..) |e, i| try c.index.put(it.a, e.key, @intCast(i));
    }

    pub fn register(c: *Coll, it: *Interp, st: *IterState) Err!void {
        try c.iters.append(it.a, st);
    }

    fn unregister(c: *Coll, st: *IterState) void {
        for (c.iters.items, 0..) |x, i| if (x == st) {
            _ = c.iters.swapRemove(i);
            return;
        };
    }
};

fn normalize(k: Value) Value {
    if (k == .number and k.number == 0) return Value.num(0);
    return k;
}

/// An iterator over a Map or Set: its collection, null once done.
pub const IterState = struct {
    coll: ?*Coll,
    i: usize = 0,
    kind: I.IterKind,
    set: bool,
};

// Tables

pub const map_statics = [_]Native{ B.protoRef(.map_proto), B.species };
pub const set_statics = [_]Native{ B.protoRef(.set_proto), B.species };
pub const weakmap_statics = [_]Native{B.protoRef(.weakmap_proto)};
pub const weakset_statics = [_]Native{B.protoRef(.weakset_proto)};

pub const map_proto = [_]Native{
    B.ctorRef(.Map),
    method("clear", mapClear, 0),
    method("delete", mapDelete, 1),
    method("entries", mapEntries, 0),
    method("forEach", mapForEach, 1),
    method("get", mapGet, 1),
    method("has", mapHas, 1),
    method("keys", mapKeys, 0),
    method("set", mapSet, 2),
    .{ .name = "size", .get = mapSize, .attrs = .{ .configurable = true } },
    method("values", mapValues, 0),
    alias(.map_proto, "entries"),
    B.tag("Map"),
};

pub const set_proto = [_]Native{
    B.ctorRef(.Set),
    method("add", setAdd, 1),
    method("clear", setClear, 0),
    method("delete", setDelete, 1),
    method("entries", setEntries, 0),
    method("forEach", setForEach, 1),
    method("has", setHas, 1),
    .{ .name = "size", .get = setSize, .attrs = .{ .configurable = true } },
    method("values", setValues, 0),
    // The same function as values.
    .{ .name = "keys", .value = sameAs(.set_proto, "values") },
    alias(.set_proto, "values"),
    B.tag("Set"),
};

pub const weakmap_proto = [_]Native{
    B.ctorRef(.WeakMap),
    method("delete", weakmapDelete, 1),
    method("get", weakmapGet, 1),
    method("has", weakmapHas, 1),
    method("set", weakmapSet, 2),
    B.tag("WeakMap"),
};

pub const weakset_proto = [_]Native{
    B.ctorRef(.WeakSet),
    method("add", weaksetAdd, 1),
    method("delete", weaksetDelete, 1),
    method("has", weaksetHas, 1),
    B.tag("WeakSet"),
};

pub const map_iterator_proto = [_]Native{
    method("next", mapIterNext, 0),
    B.tag("Map Iterator"),
};

pub const set_iterator_proto = [_]Native{
    method("next", setIterNext, 0),
    B.tag("Set Iterator"),
};

/// @@iterator: the same function object as `name` of the prototype.
fn alias(comptime proto: I.Intrinsic, comptime name: []const u8) Native {
    return .{ .name = WellKnown.iterator.key(), .value = sameAs(proto, name) };
}

fn sameAs(comptime proto: I.Intrinsic, comptime name: []const u8) *const fn (it: *Interp) Err!Value {
    return struct {
        fn f(it: *Interp) Err!Value {
            return it.get(try it.intrinsic(proto), Key.of(name));
        }
    }.f;
}

// Constructors

pub fn constructMap(it: *Interp, c: *const Call) Err!Value {
    return construct(it, c, .map, .map_proto, "set");
}

pub fn constructSet(it: *Interp, c: *const Call) Err!Value {
    return construct(it, c, .set, .set_proto, "add");
}

pub fn constructWeakMap(it: *Interp, c: *const Call) Err!Value {
    return construct(it, c, .weakmap, .weakmap_proto, "set");
}

pub fn constructWeakSet(it: *Interp, c: *const Call) Err!Value {
    return construct(it, c, .weakset, .weakset_proto, "add");
}

/// The constructors (ES2015 23.1.1.1 and the like): a new collection,
/// filled from an iterable through its adder.
fn construct(it: *Interp, c: *const Call, kind: Kind, comptime proto: I.Intrinsic, comptime adder_name: []const u8) Err!Value {
    const nt = c.new_target orelse return it.throwError(.type_error, "constructor {s} requires 'new'", .{@tagName(kind)});
    const o = try it.newObject(try it.protoFromCtor(nt, proto));
    const coll = try it.a.create(Coll);
    coll.* = .{ .kind = kind };
    o.data = .{ .coll = coll };
    const iterable = c.arg(0);
    if (iterable == .undefined or iterable == .null) return .{ .object = o };
    const adder = try it.get(o, Key.of(adder_name));
    if (!adder.isCallable()) return it.throwError(.type_error, "'{s}' is not a function", .{adder_name});
    var iter = try exec.iterate(it, iterable);
    const pairs = kind == .map or kind == .weakmap;
    while (try iter.next(it)) |item| {
        addItem(it, o, adder, item, pairs) catch |e| return iter.closeOn(it, e);
    }
    return .{ .object = o };
}

fn addItem(it: *Interp, o: *Object, adder: Value, item: Value, pairs: bool) Err!void {
    if (!pairs) {
        _ = try it.call(adder, .{ .object = o }, &.{item});
        return;
    }
    if (item != .object) return it.throwError(.type_error, "iterator value {s} is not an entry object", .{Interp.typeOf(item)});
    const k = try it.get(item.object, .{ .idx = 0 });
    const v = try it.get(item.object, .{ .idx = 1 });
    _ = try it.call(adder, .{ .object = o }, &.{ k, v });
}

/// The collection `this` is, of the kind a method needs.
fn thisColl(it: *Interp, c: *const Call, kind: Kind, comptime what: []const u8) Err!*Coll {
    if (c.this == .object and c.this.object.data == .coll) {
        const coll = c.this.object.data.coll;
        if (coll.kind == kind) return coll;
    }
    return it.throwError(.type_error, what ++ " called on an incompatible receiver", .{});
}

// Map

fn mapClear(it: *Interp, c: *const Call) Err!Value {
    try (try thisColl(it, c, .map, "Map.prototype.clear")).clear(it);
    return .undefined;
}

fn mapDelete(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_(try (try thisColl(it, c, .map, "Map.prototype.delete")).remove(it, c.arg(0)));
}

fn mapGet(it: *Interp, c: *const Call) Err!Value {
    const coll = try thisColl(it, c, .map, "Map.prototype.get");
    const i = (try coll.find(it, c.arg(0))) orelse return .undefined;
    return coll.entries.items[i].value;
}

fn mapHas(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_((try (try thisColl(it, c, .map, "Map.prototype.has")).find(it, c.arg(0))) != null);
}

fn mapSet(it: *Interp, c: *const Call) Err!Value {
    try (try thisColl(it, c, .map, "Map.prototype.set")).add(it, c.arg(0), c.arg(1));
    return c.this;
}

fn mapSize(it: *Interp, c: *const Call) Err!Value {
    return Value.num(@floatFromInt((try thisColl(it, c, .map, "get Map.prototype.size")).size));
}

fn mapForEach(it: *Interp, c: *const Call) Err!Value {
    return forEach(it, c, try thisColl(it, c, .map, "Map.prototype.forEach"));
}

fn mapEntries(it: *Interp, c: *const Call) Err!Value {
    return makeIter(it, try thisColl(it, c, .map, "Map.prototype.entries"), .entries, false);
}

fn mapKeys(it: *Interp, c: *const Call) Err!Value {
    return makeIter(it, try thisColl(it, c, .map, "Map.prototype.keys"), .keys, false);
}

fn mapValues(it: *Interp, c: *const Call) Err!Value {
    return makeIter(it, try thisColl(it, c, .map, "Map.prototype.values"), .values, false);
}

// Set

fn setAdd(it: *Interp, c: *const Call) Err!Value {
    const v = c.arg(0);
    try (try thisColl(it, c, .set, "Set.prototype.add")).add(it, v, v);
    return c.this;
}

fn setClear(it: *Interp, c: *const Call) Err!Value {
    try (try thisColl(it, c, .set, "Set.prototype.clear")).clear(it);
    return .undefined;
}

fn setDelete(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_(try (try thisColl(it, c, .set, "Set.prototype.delete")).remove(it, c.arg(0)));
}

fn setHas(it: *Interp, c: *const Call) Err!Value {
    return Value.bool_((try (try thisColl(it, c, .set, "Set.prototype.has")).find(it, c.arg(0))) != null);
}

fn setSize(it: *Interp, c: *const Call) Err!Value {
    return Value.num(@floatFromInt((try thisColl(it, c, .set, "get Set.prototype.size")).size));
}

fn setForEach(it: *Interp, c: *const Call) Err!Value {
    return forEach(it, c, try thisColl(it, c, .set, "Set.prototype.forEach"));
}

fn setEntries(it: *Interp, c: *const Call) Err!Value {
    return makeIter(it, try thisColl(it, c, .set, "Set.prototype.entries"), .entries, true);
}

fn setValues(it: *Interp, c: *const Call) Err!Value {
    return makeIter(it, try thisColl(it, c, .set, "Set.prototype.values"), .values, true);
}

/// forEach over the live entries, those added during the loop too.
fn forEach(it: *Interp, c: *const Call, coll: *Coll) Err!Value {
    const f = c.arg(0);
    if (!f.isCallable()) return it.throwError(.type_error, "forEach callback is not a function", .{});
    // Its position moves with a compaction as an iterator's does; the
    // state is in the run's memory, not on the stack, as the collection
    // keeps a pointer to it until the loop ends.
    const st = try it.a.create(IterState);
    st.* = .{ .coll = coll, .kind = .entries, .set = coll.kind == .set };
    try coll.register(it, st);
    defer coll.unregister(st);
    // The scan of the iterators that unregisters it.
    try it.step(coll.iters.items.len / 64);
    while (st.i < coll.entries.items.len) {
        try it.step(1);
        const e = coll.entries.items[st.i];
        st.i += 1;
        if (!e.live) continue;
        _ = try it.call(f, c.arg(1), &.{ e.value, e.key, c.this });
    }
    return .undefined;
}

// WeakMap and WeakSet

fn weakmapDelete(it: *Interp, c: *const Call) Err!Value {
    const coll = try thisColl(it, c, .weakmap, "WeakMap.prototype.delete");
    if (c.arg(0) != .object) return Value.bool_(false);
    return Value.bool_(try coll.remove(it, c.arg(0)));
}

fn weakmapGet(it: *Interp, c: *const Call) Err!Value {
    const coll = try thisColl(it, c, .weakmap, "WeakMap.prototype.get");
    if (c.arg(0) != .object) return .undefined;
    const i = (try coll.find(it, c.arg(0))) orelse return .undefined;
    return coll.entries.items[i].value;
}

fn weakmapHas(it: *Interp, c: *const Call) Err!Value {
    const coll = try thisColl(it, c, .weakmap, "WeakMap.prototype.has");
    if (c.arg(0) != .object) return Value.bool_(false);
    return Value.bool_((try coll.find(it, c.arg(0))) != null);
}

fn weakmapSet(it: *Interp, c: *const Call) Err!Value {
    const coll = try thisColl(it, c, .weakmap, "WeakMap.prototype.set");
    if (c.arg(0) != .object) return it.throwError(.type_error, "invalid value used as weak map key", .{});
    try coll.add(it, c.arg(0), c.arg(1));
    return c.this;
}

fn weaksetAdd(it: *Interp, c: *const Call) Err!Value {
    const coll = try thisColl(it, c, .weakset, "WeakSet.prototype.add");
    if (c.arg(0) != .object) return it.throwError(.type_error, "invalid value used in weak set", .{});
    try coll.add(it, c.arg(0), c.arg(0));
    return c.this;
}

fn weaksetDelete(it: *Interp, c: *const Call) Err!Value {
    const coll = try thisColl(it, c, .weakset, "WeakSet.prototype.delete");
    if (c.arg(0) != .object) return Value.bool_(false);
    return Value.bool_(try coll.remove(it, c.arg(0)));
}

fn weaksetHas(it: *Interp, c: *const Call) Err!Value {
    const coll = try thisColl(it, c, .weakset, "WeakSet.prototype.has");
    if (c.arg(0) != .object) return Value.bool_(false);
    return Value.bool_((try coll.find(it, c.arg(0))) != null);
}

// Iterators

fn makeIter(it: *Interp, coll: *Coll, kind: I.IterKind, set: bool) Err!Value {
    const o = try it.newObject(try it.intrinsic(if (set) .set_iterator_proto else .map_iterator_proto));
    o.data = .{ .coll_iter = .{ .coll = coll, .kind = kind, .set = set } };
    try coll.register(it, &o.data.coll_iter);
    return .{ .object = o };
}

fn mapIterNext(it: *Interp, c: *const Call) Err!Value {
    return iterNext(it, c, false);
}

fn setIterNext(it: *Interp, c: *const Call) Err!Value {
    return iterNext(it, c, true);
}

fn iterNext(it: *Interp, c: *const Call, set: bool) Err!Value {
    if (c.this != .object or c.this.object.data != .coll_iter or c.this.object.data.coll_iter.set != set)
        return it.throwError(.type_error, "next called on an object that is not a {s} iterator", .{if (set) "Set" else "Map"});
    const st = &c.this.object.data.coll_iter;
    const coll = st.coll orelse return b_array.iterResult(it, .undefined, true);
    while (st.i < coll.entries.items.len) {
        try it.step(1);
        const e = coll.entries.items[st.i];
        st.i += 1;
        if (!e.live) continue;
        const v: Value = switch (st.kind) {
            .keys => e.key,
            .values => e.value,
            .entries => .{ .object = try it.newArray(&.{ e.key, e.value }) },
        };
        return b_array.iterResult(it, v, false);
    }
    try it.step(coll.iters.items.len / 64);
    coll.unregister(st);
    st.coll = null;
    return b_array.iterResult(it, .undefined, true);
}
