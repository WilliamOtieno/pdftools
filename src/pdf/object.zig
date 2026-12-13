//! PDF object model.
//!
//! All objects belonging to a `Document` are allocated from that document's
//! arena, so nothing here frees memory individually. Arrays, dictionaries and
//! streams are heap-allocated and referenced by pointer, which makes in-place
//! mutation simple: every holder of an `Object` sees the change.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Ref = struct {
    num: u32,
    gen: u16 = 0,

    pub fn eql(a: Ref, b: Ref) bool {
        return a.num == b.num and a.gen == b.gen;
    }
};

pub const String = struct {
    bytes: []const u8,
    /// Written as a <hex> string when serialized. Purely cosmetic.
    hex: bool = false,
};

pub const Array = std.ArrayList(Object);

pub const Stream = struct {
    dict: *Dict,
    /// Raw stream bytes exactly as stored (after decryption), still encoded
    /// with whatever /Filter the dictionary declares.
    data: []const u8,

    /// Replace the stream contents with unencoded bytes. Drops /Filter and
    /// /DecodeParms; the writer re-compresses on output when asked to.
    pub fn setDecoded(s: *Stream, alloc: Allocator, bytes: []const u8) !void {
        _ = s.dict.remove("Filter");
        _ = s.dict.remove("DecodeParms");
        _ = s.dict.remove("DL");
        s.data = bytes;
        try s.dict.put(alloc, "Length", .{ .integer = @intCast(bytes.len) });
    }
};

pub const Dict = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// Where each key is, once the dictionary has index_from entries
    /// (`put` keeps it up to date): lookups in large dictionaries need not
    /// compare every key. Not used once it no longer covers every entry
    /// (entries appended directly).
    index: ?*Index = null,

    pub const Entry = struct {
        key: []const u8,
        value: Object,
    };

    const index_from = 32;

    const Index = struct {
        map: std.StringHashMapUnmanaged(u32) = .empty,
        /// The entries it covers, from the first.
        len: usize = 0,
    };

    pub fn create(alloc: Allocator) !*Dict {
        const d = try alloc.create(Dict);
        d.* = .{};
        return d;
    }

    pub fn count(d: *const Dict) usize {
        return d.entries.items.len;
    }

    /// Position of the (first) entry `key`.
    fn find(d: *const Dict, key: []const u8) ?usize {
        if (d.index) |ix| if (ix.len == d.entries.items.len) {
            const i = ix.map.get(key) orelse return null;
            if (i < d.entries.items.len and std.mem.eql(u8, d.entries.items[i].key, key)) return i;
        };
        for (d.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.key, key)) return i;
        }
        return null;
    }

    pub fn get(d: *const Dict, key: []const u8) ?Object {
        const i = d.find(key) orelse return null;
        return d.entries.items[i].value;
    }

    pub fn getPtr(d: *Dict, key: []const u8) ?*Object {
        const i = d.find(key) orelse return null;
        return &d.entries.items[i].value;
    }

    pub fn contains(d: *const Dict, key: []const u8) bool {
        return d.find(key) != null;
    }

    /// Insert or replace. `key` must outlive the dict (use arena memory or literals).
    pub fn put(d: *Dict, alloc: Allocator, key: []const u8, value: Object) !void {
        if (d.find(key)) |i| {
            d.entries.items[i].value = value;
            return;
        }
        const indexed = if (d.index) |ix| ix.len == d.entries.items.len else false;
        try d.entries.append(alloc, .{ .key = key, .value = value });
        const n = d.entries.items.len;
        if (indexed) {
            const ix = d.index.?;
            try ix.map.put(alloc, key, @intCast(n - 1));
            ix.len = n;
        } else if (n >= index_from) {
            const ix = try alloc.create(Index);
            ix.* = .{};
            try ix.map.ensureTotalCapacity(alloc, @intCast(n));
            for (d.entries.items, 0..) |e, i| {
                const gop = ix.map.getOrPutAssumeCapacity(e.key);
                if (!gop.found_existing) gop.value_ptr.* = @intCast(i);
            }
            ix.len = n;
            d.index = ix;
        }
    }

    pub fn remove(d: *Dict, key: []const u8) bool {
        const i = d.find(key) orelse return false;
        const indexed = if (d.index) |ix| ix.len == d.entries.items.len else false;
        _ = d.entries.orderedRemove(i);
        // The entries after it moved down one (as costly as the move).
        d.index = if (indexed) blk: {
            const ix = d.index.?;
            _ = ix.map.remove(key);
            var it = ix.map.valueIterator();
            while (it.next()) |v| if (v.* > i) {
                v.* -= 1;
            };
            ix.len = d.entries.items.len;
            // Another entry with the key (added directly): look again.
            for (d.entries.items[i..]) |e| if (std.mem.eql(u8, e.key, key)) break :blk null;
            break :blk ix;
        } else null;
        return true;
    }

    /// Rename the entries `old` to `new` (which must outlive the dict).
    pub fn renameKey(d: *Dict, old: []const u8, new: []const u8) void {
        for (d.entries.items) |*e| if (std.mem.eql(u8, e.key, old)) {
            e.key = new;
        };
        d.index = null;
    }

    /// Name value for `key`, without resolving references.
    pub fn getName(d: *const Dict, key: []const u8) ?[]const u8 {
        const v = d.get(key) orelse return null;
        return v.asName();
    }

    pub fn getInt(d: *const Dict, key: []const u8) ?i64 {
        const v = d.get(key) orelse return null;
        return v.asInt();
    }

    pub fn getNumber(d: *const Dict, key: []const u8) ?f64 {
        const v = d.get(key) orelse return null;
        return v.asNumber();
    }

    pub fn isType(d: *const Dict, type_name: []const u8) bool {
        const t = d.getName("Type") orelse return false;
        return std.mem.eql(u8, t, type_name);
    }
};

pub const Object = union(enum) {
    null,
    boolean: bool,
    integer: i64,
    real: f64,
    string: String,
    name: []const u8,
    array: *Array,
    dict: *Dict,
    stream: *Stream,
    ref: Ref,

    pub fn isNull(o: Object) bool {
        return o == .null;
    }

    pub fn asInt(o: Object) ?i64 {
        return switch (o) {
            .integer => |i| i,
            // Out-of-range reals (and NaN, inf) have no integer value.
            .real => |r| if (@abs(r) < 9.0e18) @intFromFloat(@round(r)) else null,
            else => null,
        };
    }

    pub fn asNumber(o: Object) ?f64 {
        return switch (o) {
            .integer => |i| @floatFromInt(i),
            .real => |r| r,
            else => null,
        };
    }

    pub fn asBool(o: Object) ?bool {
        return switch (o) {
            .boolean => |b| b,
            else => null,
        };
    }

    pub fn asName(o: Object) ?[]const u8 {
        return switch (o) {
            .name => |n| n,
            else => null,
        };
    }

    pub fn asString(o: Object) ?[]const u8 {
        return switch (o) {
            .string => |s| s.bytes,
            else => null,
        };
    }

    pub fn asArray(o: Object) ?*Array {
        return switch (o) {
            .array => |a| a,
            else => null,
        };
    }

    /// The dictionary of a dict, or the stream dictionary of a stream.
    pub fn asDict(o: Object) ?*Dict {
        return switch (o) {
            .dict => |d| d,
            .stream => |s| s.dict,
            else => null,
        };
    }

    pub fn asStream(o: Object) ?*Stream {
        return switch (o) {
            .stream => |s| s,
            else => null,
        };
    }

    pub fn asRef(o: Object) ?Ref {
        return switch (o) {
            .ref => |r| r,
            else => null,
        };
    }

    pub fn isName(o: Object, n: []const u8) bool {
        const v = o.asName() orelse return false;
        return std.mem.eql(u8, v, n);
    }

    // Constructors

    pub fn int(i: anytype) Object {
        return .{ .integer = @intCast(i) };
    }

    pub fn num(f: f64) Object {
        if (@round(f) == f and @abs(f) < 1e15) return .{ .integer = @intFromFloat(f) };
        return .{ .real = f };
    }

    pub fn nameObj(n: []const u8) Object {
        return .{ .name = n };
    }

    pub fn str(s: []const u8) Object {
        return .{ .string = .{ .bytes = s } };
    }

    pub fn newArray(alloc: Allocator, items: []const Object) !Object {
        const a = try alloc.create(Array);
        a.* = .empty;
        try a.appendSlice(alloc, items);
        return .{ .array = a };
    }

    pub fn newDict(alloc: Allocator) !Object {
        return .{ .dict = try Dict.create(alloc) };
    }

    pub fn newStream(alloc: Allocator, dict: ?*Dict, data: []const u8) !Object {
        const s = try alloc.create(Stream);
        const d = dict orelse try Dict.create(alloc);
        try d.put(alloc, "Length", .{ .integer = @intCast(data.len) });
        s.* = .{ .dict = d, .data = data };
        return .{ .stream = s };
    }

    pub fn rect(alloc: Allocator, r: [4]f64) !Object {
        return newArray(alloc, &.{ num(r[0]), num(r[1]), num(r[2]), num(r[3]) });
    }
};

/// Deep copy of a direct object graph (references are copied as references).
pub fn clone(alloc: Allocator, o: Object) Allocator.Error!Object {
    return switch (o) {
        .array => |a| blk: {
            const na = try alloc.create(Array);
            na.* = .empty;
            try na.ensureTotalCapacity(alloc, a.items.len);
            for (a.items) |item| na.appendAssumeCapacity(try clone(alloc, item));
            break :blk .{ .array = na };
        },
        .dict => |d| .{ .dict = try cloneDict(alloc, d) },
        .stream => |s| blk: {
            const ns = try alloc.create(Stream);
            ns.* = .{ .dict = try cloneDict(alloc, s.dict), .data = s.data };
            break :blk .{ .stream = ns };
        },
        else => o,
    };
}

pub fn cloneDict(alloc: Allocator, d: *const Dict) Allocator.Error!*Dict {
    const nd = try Dict.create(alloc);
    try nd.entries.ensureTotalCapacity(alloc, d.entries.items.len);
    for (d.entries.items) |e| {
        nd.entries.appendAssumeCapacity(.{ .key = e.key, .value = try clone(alloc, e.value) });
    }
    return nd;
}

/// Parse an array of four numbers as a normalized rectangle [llx lly urx ury].
pub fn rectFromArray(a: *const Array) ?[4]f64 {
    if (a.items.len < 4) return null;
    var r: [4]f64 = undefined;
    for (0..4) |i| r[i] = a.items[i].asNumber() orelse return null;
    return .{ @min(r[0], r[2]), @min(r[1], r[3]), @max(r[0], r[2]), @max(r[1], r[3]) };
}

// Serialization

pub fn isRegularChar(c: u8) bool {
    return !isWhitespace(c) and !isDelimiter(c);
}

pub fn isWhitespace(c: u8) bool {
    return switch (c) {
        0, '\t', '\n', 0x0C, '\r', ' ' => true,
        else => false,
    };
}

pub fn isDelimiter(c: u8) bool {
    return switch (c) {
        '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
        else => false,
    };
}

/// Write a real number the way PDF expects: no exponent, trimmed zeros.
pub fn writeReal(w: *Writer, f: f64) Writer.Error!void {
    if (!std.math.isFinite(f)) return w.writeAll("0");
    if (@round(f) == f and @abs(f) < 1e15) {
        return w.print("{d}", .{@as(i64, @intFromFloat(f))});
    }
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d:.6}", .{f}) catch return w.writeAll("0");
    var end = s.len;
    if (std.mem.indexOfScalar(u8, s, '.') != null) {
        while (end > 0 and s[end - 1] == '0') end -= 1;
        if (end > 0 and s[end - 1] == '.') end -= 1;
    }
    const out = s[0..end];
    if (std.mem.eql(u8, out, "-0") or out.len == 0) return w.writeAll("0");
    try w.writeAll(out);
}

/// `v` rounded as iText's ByteBuffer.formatDouble prints it: 5 decimals
/// below 1, 2 decimals up to 32767, integers above.
pub fn itextRound(v: f64) f64 {
    if (!std.math.isFinite(v)) return 0;
    const d = @abs(v);
    if (d < 0.000015) return 0;
    const r = if (d < 1.0)
        @min(@floor((d + 0.000005) * 100000) / 100000, 1.0)
    else if (d <= 32767)
        @floor((d + 0.005) * 100) / 100
    else
        @floor(d + 0.5);
    return if (v < 0) -r else r;
}

test itextRound {
    const t = std.testing;
    try t.expectEqual(@as(f64, 0.97267), itextRound(0.9726732));
    try t.expectEqual(@as(f64, 35.77), itextRound(35.766412));
    try t.expectEqual(@as(f64, -0.5), itextRound(-0.499996));
    try t.expectEqual(@as(f64, 0), itextRound(0.00001));
    try t.expectEqual(@as(f64, 40000), itextRound(39999.6));
}

pub fn writeName(w: *Writer, n: []const u8) Writer.Error!void {
    try w.writeByte('/');
    for (n) |c| {
        if (c < 0x21 or c > 0x7E or c == '#' or isDelimiter(c)) {
            try w.print("#{X:0>2}", .{c});
        } else {
            try w.writeByte(c);
        }
    }
}

pub fn writeString(w: *Writer, s: []const u8, prefer_hex: bool) Writer.Error!void {
    var binary: usize = 0;
    for (s) |c| {
        if (c < 0x20 and c != '\n' and c != '\r' and c != '\t') binary += 1;
        if (c >= 0x80) binary += 1;
    }
    if (prefer_hex or (s.len > 0 and binary * 4 > s.len)) {
        try w.writeByte('<');
        for (s) |c| try w.print("{X:0>2}", .{c});
        try w.writeByte('>');
        return;
    }
    try w.writeByte('(');
    for (s) |c| {
        switch (c) {
            '(', ')', '\\' => {
                try w.writeByte('\\');
                try w.writeByte(c);
            },
            '\r' => try w.writeAll("\\r"),
            '\n' => try w.writeAll("\\n"),
            else => if (c < 0x20 or c >= 0x7F) {
                try w.print("\\{o:0>3}", .{c});
            } else try w.writeByte(c),
        }
    }
    try w.writeByte(')');
}

pub const RefMapper = struct {
    ctx: *anyopaque,
    mapFn: *const fn (ctx: *anyopaque, r: Ref) ?Ref,

    pub fn map(m: RefMapper, r: Ref) ?Ref {
        return m.mapFn(m.ctx, r);
    }
};

pub const SerializeOptions = struct {
    /// Remap references on output (used by the writer to renumber objects).
    /// A reference that maps to null is written as `null`.
    mapper: ?RefMapper = null,
};

/// Serialize a direct object. Streams are written as their dictionary only;
/// the caller is responsible for the `stream ... endstream` body.
pub fn serialize(w: *Writer, o: Object, opts: SerializeOptions) Writer.Error!void {
    switch (o) {
        .null => try w.writeAll("null"),
        .boolean => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .real => |r| try writeReal(w, r),
        .string => |s| try writeString(w, s.bytes, s.hex),
        .name => |n| try writeName(w, n),
        .array => |a| {
            try w.writeByte('[');
            for (a.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(' ');
                try serialize(w, item, opts);
            }
            try w.writeByte(']');
        },
        .dict => |d| try serializeDict(w, d, opts),
        .stream => |s| try serializeDict(w, s.dict, opts),
        .ref => |r| {
            if (opts.mapper) |m| {
                if (m.map(r)) |nr| {
                    try w.print("{d} {d} R", .{ nr.num, nr.gen });
                } else try w.writeAll("null");
            } else try w.print("{d} {d} R", .{ r.num, r.gen });
        },
    }
}

pub fn serializeDict(w: *Writer, d: *const Dict, opts: SerializeOptions) Writer.Error!void {
    try w.writeAll("<<");
    for (d.entries.items) |e| {
        try writeName(w, e.key);
        const v = e.value;
        switch (v) {
            .name, .array, .dict, .string, .stream => {},
            else => try w.writeByte(' '),
        }
        try serialize(w, v, opts);
    }
    try w.writeAll(">>");
}

/// Serialize into an allocated buffer.
pub fn toOwnedString(alloc: Allocator, o: Object) ![]u8 {
    var aw: Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try serialize(&aw.writer, o, .{});
    return aw.toOwnedSlice();
}

test "large dictionaries find keys through an index" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try Dict.create(a);
    const n = 1000;
    for (0..n) |i| try d.put(a, try std.fmt.allocPrint(a, "k{d}", .{i}), .{ .integer = @intCast(i) });
    try std.testing.expect(d.index != null);
    try d.put(a, "k7", .{ .integer = -7 });
    try std.testing.expectEqual(@as(usize, n), d.count());
    try std.testing.expectEqual(@as(?i64, -7), d.getInt("k7"));
    try std.testing.expectEqual(@as(?i64, 999), d.getInt("k999"));
    try std.testing.expect(!d.contains("k1000"));
    // Removing moves the entries after it; the index follows.
    try std.testing.expect(d.remove("k10"));
    try std.testing.expect(!d.contains("k10"));
    try std.testing.expectEqual(@as(?i64, 11), d.getInt("k11"));
    try std.testing.expectEqual(@as(?i64, 999), d.getInt("k999"));
    try std.testing.expect(d.index != null);
    // Entries appended directly: found by reading them all.
    try d.entries.append(a, .{ .key = "direct", .value = .{ .integer = 1 } });
    try std.testing.expectEqual(@as(?i64, 1), d.getInt("direct"));
    try d.put(a, "after", .{ .integer = 2 });
    try std.testing.expectEqual(@as(?i64, 1), d.getInt("direct"));
    try std.testing.expectEqual(@as(?i64, 2), d.getInt("after"));
    d.renameKey("k5", "five");
    try std.testing.expectEqual(@as(?i64, 5), d.getInt("five"));
    try std.testing.expect(!d.contains("k5"));
    try std.testing.expectEqual(@as(?i64, 6), d.getInt("k6"));
}

test "serialize basic objects" {
    const alloc = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var d = try Object.newDict(a);
    try d.dict.put(a, "Type", .{ .name = "Page" });
    try d.dict.put(a, "Count", Object.int(3));
    try d.dict.put(a, "Scale", .{ .real = 0.5 });
    try d.dict.put(a, "Title", Object.str("a(b)c"));
    try d.dict.put(a, "Kids", try Object.newArray(a, &.{ .{ .ref = .{ .num = 4 } }, .null }));
    try d.dict.put(a, "Odd Name", .{ .name = "A B#" });

    const s = try toOwnedString(alloc, d);
    defer alloc.free(s);
    try std.testing.expectEqualStrings(
        "<</Type/Page/Count 3/Scale 0.5/Title(a\\(b\\)c)/Kids[4 0 R null]/Odd#20Name/A#20B#23>>",
        s,
    );
}

test "asInt of out-of-range reals" {
    try std.testing.expectEqual(@as(?i64, 3), (Object{ .real = 2.5 }).asInt());
    try std.testing.expectEqual(@as(?i64, null), (Object{ .real = 1e19 }).asInt());
    try std.testing.expectEqual(@as(?i64, null), (Object{ .real = -1e300 }).asInt());
    try std.testing.expectEqual(@as(?i64, null), (Object{ .real = std.math.nan(f64) }).asInt());
}

test "writeReal" {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeReal(&w, 1.25);
    try w.writeByte(' ');
    try writeReal(&w, -0.0000001);
    try w.writeByte(' ');
    try writeReal(&w, 612);
    try w.writeByte(' ');
    try writeReal(&w, 0.1 + 0.2);
    try std.testing.expectEqualStrings("1.25 0 612 0.3", w.buffered());
}
