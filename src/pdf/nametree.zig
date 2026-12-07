//! Name trees and number trees (ISO 32000 7.9.6, 7.9.7): flatten to a
//! list and rebuild as a single sorted leaf node.

const std = @import("std");
const Allocator = std.mem.Allocator;
const obj = @import("object.zig");
const document = @import("document.zig");
const Document = document.Document;
const Object = obj.Object;
const Dict = obj.Dict;

pub const NameEntry = struct { key: []const u8, value: Object };

/// Nodes already walked: a hostile tree can list the same kid many times
/// at every level, which without this takes exponential time.
const Seen = std.AutoHashMapUnmanaged(*const Dict, void);

fn firstVisit(doc: *Document, seen: *Seen, node: *const Dict) document.Error!bool {
    return !(try seen.getOrPut(doc.gpa, node)).found_existing;
}
pub const NumberEntry = struct { key: i64, value: Object };

/// All (key, value) pairs of a name tree, in tree order. Values are
/// returned unresolved (often references).
pub fn flattenNames(doc: *Document, alloc: Allocator, root: *const Dict) document.Error![]NameEntry {
    var out: std.ArrayList(NameEntry) = .empty;
    var seen: Seen = .empty;
    defer seen.deinit(doc.gpa);
    try walkNames(doc, alloc, root, &out, 0, &seen);
    return out.toOwnedSlice(alloc);
}

fn walkNames(doc: *Document, alloc: Allocator, node: *const Dict, out: *std.ArrayList(NameEntry), depth: usize, seen: *Seen) document.Error!void {
    if (depth > 32 or !try firstVisit(doc, seen, node)) return;
    if (try doc.getArray(node, "Names")) |names| {
        var i: usize = 0;
        while (i + 1 < names.items.len) : (i += 2) {
            const k = (try doc.resolve(names.items[i])).asString() orelse continue;
            try out.append(alloc, .{ .key = k, .value = names.items[i + 1] });
        }
    }
    if (try doc.getArray(node, "Kids")) |kids| {
        for (kids.items) |kid| {
            const kd = (try doc.resolveDict(kid)) orelse continue;
            try walkNames(doc, alloc, kd, out, depth + 1, seen);
        }
    }
}

/// Look up a single name.
pub fn lookupName(doc: *Document, root: *const Dict, key: []const u8) document.Error!?Object {
    var seen: Seen = .empty;
    defer seen.deinit(doc.gpa);
    return lookupNameDepth(doc, root, key, 0, &seen);
}

fn lookupNameDepth(doc: *Document, node: *const Dict, key: []const u8, depth: usize, seen: *Seen) document.Error!?Object {
    if (depth > 32 or !try firstVisit(doc, seen, node)) return null;
    if (try doc.getArray(node, "Names")) |names| {
        var i: usize = 0;
        while (i + 1 < names.items.len) : (i += 2) {
            const k = (try doc.resolve(names.items[i])).asString() orelse continue;
            if (std.mem.eql(u8, k, key)) return names.items[i + 1];
        }
    }
    if (try doc.getArray(node, "Kids")) |kids| {
        for (kids.items) |kid| {
            const kd = (try doc.resolveDict(kid)) orelse continue;
            if (try doc.getArray(kd, "Limits")) |lim| {
                if (lim.items.len >= 2) {
                    const lo = (try doc.resolve(lim.items[0])).asString() orelse "";
                    const hi = (try doc.resolve(lim.items[1])).asString() orelse "";
                    if (std.mem.order(u8, key, lo) == .lt or std.mem.order(u8, key, hi) == .gt) continue;
                }
            }
            if (try lookupNameDepth(doc, kd, key, depth + 1, seen)) |v| return v;
        }
    }
    return null;
}

fn lessName(_: void, a: NameEntry, b: NameEntry) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

/// Build a name tree (single node) from entries; keys must live in the
/// document arena. Duplicate keys keep the first occurrence.
pub fn buildNames(doc: *Document, entries: []NameEntry) document.Error!*Dict {
    const a = doc.allocator();
    std.mem.sort(NameEntry, entries, {}, lessName);
    const arr = try a.create(obj.Array);
    arr.* = .empty;
    var prev: ?[]const u8 = null;
    for (entries) |e| {
        if (prev) |p| if (std.mem.eql(u8, p, e.key)) continue;
        prev = e.key;
        try arr.append(a, .{ .string = .{ .bytes = e.key } });
        try arr.append(a, e.value);
    }
    const d = try Dict.create(a);
    try d.put(a, "Names", .{ .array = arr });
    return d;
}

pub fn flattenNumbers(doc: *Document, alloc: Allocator, root: *const Dict) document.Error![]NumberEntry {
    var out: std.ArrayList(NumberEntry) = .empty;
    var seen: Seen = .empty;
    defer seen.deinit(doc.gpa);
    try walkNumbers(doc, alloc, root, &out, 0, &seen);
    std.mem.sort(NumberEntry, out.items, {}, struct {
        fn lt(_: void, x: NumberEntry, y: NumberEntry) bool {
            return x.key < y.key;
        }
    }.lt);
    return out.toOwnedSlice(alloc);
}

fn walkNumbers(doc: *Document, alloc: Allocator, node: *const Dict, out: *std.ArrayList(NumberEntry), depth: usize, seen: *Seen) document.Error!void {
    if (depth > 32 or !try firstVisit(doc, seen, node)) return;
    if (try doc.getArray(node, "Nums")) |nums| {
        var i: usize = 0;
        while (i + 1 < nums.items.len) : (i += 2) {
            const k = (try doc.resolve(nums.items[i])).asInt() orelse continue;
            try out.append(alloc, .{ .key = k, .value = nums.items[i + 1] });
        }
    }
    if (try doc.getArray(node, "Kids")) |kids| {
        for (kids.items) |kid| {
            const kd = (try doc.resolveDict(kid)) orelse continue;
            try walkNumbers(doc, alloc, kd, out, depth + 1, seen);
        }
    }
}

pub fn buildNumbers(doc: *Document, entries: []const NumberEntry) document.Error!*Dict {
    const a = doc.allocator();
    const arr = try a.create(obj.Array);
    arr.* = .empty;
    for (entries) |e| {
        try arr.append(a, Object.int(e.key));
        try arr.append(a, e.value);
    }
    const d = try Dict.create(a);
    try d.put(a, "Nums", .{ .array = arr });
    return d;
}

test "shared kids are walked once" {
    const gpa = std.testing.allocator;
    const doc = try Document.create(gpa);
    defer doc.deinit();
    const a = doc.allocator();
    // 30 levels, each listing the level below 8 times: 8^30 paths.
    const leaf = try Dict.create(a);
    try leaf.put(a, "Names", try Object.newArray(a, &.{ Object.str("a"), Object.int(1) }));
    try leaf.put(a, "Nums", try Object.newArray(a, &.{ Object.int(0), Object.int(1) }));
    var below = try doc.add(.{ .dict = leaf });
    for (0..30) |_| {
        const node = try Dict.create(a);
        const kids: [8]Object = @splat(.{ .ref = below });
        try node.put(a, "Kids", try Object.newArray(a, &kids));
        below = try doc.add(.{ .dict = node });
    }
    const root = (try doc.resolveDict(.{ .ref = below })).?;
    const names = try flattenNames(doc, gpa, root);
    defer gpa.free(names);
    try std.testing.expectEqual(@as(usize, 1), names.len);
    const nums = try flattenNumbers(doc, gpa, root);
    defer gpa.free(nums);
    try std.testing.expectEqual(@as(usize, 1), nums.len);
    try std.testing.expect(try lookupName(doc, root, "b") == null);
}
