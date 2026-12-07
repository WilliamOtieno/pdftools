//! Page range syntax, compatible with pdftk:
//!
//!   [handle][begin[-end[qualifier]]][rotation][~exclusion...]
//!
//!   handle     one or more uppercase letters (A, B, AB); optional
//!   begin/end  a page number, `end`, or `rN` (N-th page from the end)
//!   qualifier  `even` or `odd`
//!   rotation   north|south|east|west (absolute), left|right|down (relative)
//!
//! Examples: `1-5`, `A`, `B3-end`, `1-endodd`, `r1`, `5-1`, `A2east`,
//! `1-end~3-5`, `even`. Comma-separated lists (`1-3,7,9-end`) are also
//! accepted by `parseList` for the friendlier subcommands.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Bound = union(enum) {
    page: u32, // 1-based
    from_end: u32, // r1 == last page; `end` == from_end 1
};

pub const Parity = enum { all, even, odd };

pub const Rotation = enum {
    none,
    north,
    east,
    south,
    west,
    left,
    right,
    down,

    /// Apply to an existing /Rotate value.
    pub fn apply(r: Rotation, current_raw: i64) i64 {
        const current = @mod(current_raw, 360); // a hostile /Rotate must not overflow
        const v: i64 = switch (r) {
            .none => current,
            .north => 0,
            .east => 90,
            .south => 180,
            .west => 270,
            .left => current - 90,
            .right => current + 90,
            .down => current + 180,
        };
        return @mod(v, 360);
    }
};

pub const Range = struct {
    handle: ?[]const u8 = null,
    /// null means "all pages" (a bare handle, `even`, `odd`).
    start: ?Bound = null,
    end: ?Bound = null,
    parity: Parity = .all,
    rotation: Rotation = .none,
    exclude: []const Range = &.{},

    /// Expand to zero-based page indices for a document of `count` pages.
    pub fn resolve(r: Range, alloc: Allocator, count: usize) ![]u32 {
        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(alloc);
        if (count == 0) return out.toOwnedSlice(alloc);
        const s = if (r.start) |b| try boundToIndex(b, count) else 0;
        const e = if (r.end) |b| try boundToIndex(b, count) else if (r.start != null) s else count - 1;
        if (s <= e) {
            var i = s;
            while (i <= e) : (i += 1) try appendIf(alloc, &out, i, r.parity);
        } else {
            var i = s;
            while (true) : (i -= 1) {
                try appendIf(alloc, &out, i, r.parity);
                if (i == e) break;
            }
        }
        if (r.exclude.len > 0) {
            var excluded: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer excluded.deinit(alloc);
            for (r.exclude) |ex| {
                const idx = try ex.resolve(alloc, count);
                defer alloc.free(idx);
                for (idx) |x| try excluded.put(alloc, x, {});
            }
            var k: usize = 0;
            for (out.items) |x| {
                if (!excluded.contains(x)) {
                    out.items[k] = x;
                    k += 1;
                }
            }
            out.shrinkRetainingCapacity(k);
        }
        return out.toOwnedSlice(alloc);
    }
};

fn appendIf(alloc: Allocator, out: *std.ArrayList(u32), idx: usize, parity: Parity) !void {
    const page = idx + 1;
    const keep = switch (parity) {
        .all => true,
        .even => page % 2 == 0,
        .odd => page % 2 == 1,
    };
    if (keep) try out.append(alloc, @intCast(idx));
}

fn boundToIndex(b: Bound, count: usize) !usize {
    return switch (b) {
        .page => |p| if (p >= 1 and p <= count) p - 1 else error.PageOutOfRange,
        .from_end => |n| if (n >= 1 and n <= count) count - n else error.PageOutOfRange,
    };
}

pub const ParseError = error{ InvalidPageRange, OutOfMemory };

/// Parse a single pdftk-style range token.
pub fn parse(alloc: Allocator, text: []const u8) ParseError!Range {
    var parts = std.mem.splitScalar(u8, text, '~');
    const main = parts.first();
    var r = try parseOne(main);
    var ex: std.ArrayList(Range) = .empty;
    while (parts.next()) |p| {
        if (p.len == 0) return error.InvalidPageRange;
        var e = try parseOne(p);
        e.handle = null;
        try ex.append(alloc, e);
    }
    r.exclude = try ex.toOwnedSlice(alloc);
    return r;
}

fn parseOne(text: []const u8) ParseError!Range {
    var r: Range = .{};
    var i: usize = 0;
    while (i < text.len and std.ascii.isUpper(text[i])) i += 1;
    if (i > 0) r.handle = text[0..i];
    var rest = text[i..];

    // Trailing rotation keyword.
    const rots = [_]struct { []const u8, Rotation }{
        .{ "north", .north }, .{ "south", .south }, .{ "east", .east }, .{ "west", .west },
        .{ "left", .left },   .{ "right", .right }, .{ "down", .down },
    };
    for (rots) |rk| {
        if (std.mem.endsWith(u8, rest, rk[0])) {
            r.rotation = rk[1];
            rest = rest[0 .. rest.len - rk[0].len];
            break;
        }
    }
    // Trailing parity qualifier.
    if (std.mem.endsWith(u8, rest, "even")) {
        r.parity = .even;
        rest = rest[0 .. rest.len - 4];
    } else if (std.mem.endsWith(u8, rest, "odd")) {
        r.parity = .odd;
        rest = rest[0 .. rest.len - 3];
    }
    if (rest.len == 0) return r; // whole document

    if (std.mem.indexOfScalar(u8, rest, '-')) |dash| {
        r.start = try parseBound(rest[0..dash]);
        r.end = try parseBound(rest[dash + 1 ..]);
    } else {
        r.start = try parseBound(rest);
        r.end = r.start;
    }
    return r;
}

fn parseBound(t: []const u8) ParseError!Bound {
    if (std.mem.eql(u8, t, "end")) return .{ .from_end = 1 };
    if (t.len > 1 and t[0] == 'r') {
        const n = std.fmt.parseInt(u32, t[1..], 10) catch return error.InvalidPageRange;
        if (n == 0) return error.InvalidPageRange;
        return .{ .from_end = n };
    }
    const n = std.fmt.parseInt(u32, t, 10) catch return error.InvalidPageRange;
    if (n == 0) return error.InvalidPageRange;
    return .{ .page = n };
}

/// Parse a comma/space separated list of ranges ("1-3,7,9-end").
pub fn parseList(alloc: Allocator, text: []const u8) ParseError![]Range {
    var out: std.ArrayList(Range) = .empty;
    var it = std.mem.tokenizeAny(u8, text, ", ");
    while (it.next()) |tok| try out.append(alloc, try parse(alloc, tok));
    return out.toOwnedSlice(alloc);
}

/// Resolve a list of handle-less ranges to page indices.
pub fn resolveList(alloc: Allocator, ranges: []const Range, count: usize) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(alloc);
    for (ranges) |r| {
        const idx = try r.resolve(alloc, count);
        defer alloc.free(idx);
        try out.appendSlice(alloc, idx);
    }
    return out.toOwnedSlice(alloc);
}

test "rotation of extreme /Rotate values" {
    try std.testing.expectEqual(@as(i64, 146), Rotation.right.apply(std.math.minInt(i64) + 64));
    try std.testing.expectEqual(@as(i64, 0), Rotation.right.apply(-90));
    try std.testing.expectEqual(@as(i64, 187), Rotation.down.apply(std.math.maxInt(i64)));
}

test "parse pdftk ranges" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r1 = try parse(a, "A1-5");
    try std.testing.expectEqualStrings("A", r1.handle.?);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4 }, try r1.resolve(a, 10));

    const r2 = try parse(a, "1-endodd");
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 4 }, try r2.resolve(a, 6));

    const r3 = try parse(a, "r1");
    try std.testing.expectEqualSlices(u32, &.{5}, try r3.resolve(a, 6));

    const r4 = try parse(a, "B5-3east");
    try std.testing.expectEqual(Rotation.east, r4.rotation);
    try std.testing.expectEqualSlices(u32, &.{ 4, 3, 2 }, try r4.resolve(a, 6));

    const r5 = try parse(a, "1-end~3-4");
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 4, 5 }, try r5.resolve(a, 6));

    const r6 = try parse(a, "Aeven");
    try std.testing.expectEqualSlices(u32, &.{ 1, 3, 5 }, try r6.resolve(a, 6));

    const r7 = try parse(a, "A");
    try std.testing.expectEqual(@as(usize, 6), (try r7.resolve(a, 6)).len);

    try std.testing.expectError(error.PageOutOfRange, (try parse(a, "7")).resolve(a, 6));
    try std.testing.expectEqual(@as(i64, 270), Rotation.left.apply(0));
}
