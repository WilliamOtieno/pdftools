//! Lookup tables for integer ranges that may overlap, as CMaps (code
//! ranges) and CID font width arrays (/W, /W2) define them. The ranges are
//! resolved once into disjoint, sorted segments, each naming the range
//! that applies there (the first or the last one defined), so a lookup is
//! a binary search rather than a scan of every range: a font with many
//! thousands of ranges took seconds per page that way.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Codes `lo..hi` (inclusive) belong to range `index`.
pub const Seg = struct { lo: u64, hi: u64, index: u32 };

/// Which range applies where several contain a code.
pub const Wins = enum { first, last };

/// Disjoint segments, sorted by `lo`, for `n` ranges whose inclusive
/// bounds are `bounds(ctx, i)` (ranges with hi < lo are empty). Allocated
/// in `a`; temporaries are freed newest first, so an arena gets them back.
pub fn build(a: Allocator, n: usize, ctx: anytype, comptime bounds: fn (@TypeOf(ctx), usize) [2]u64, wins: Wins) Allocator.Error![]const Seg {
    if (n == 0) return &.{};
    std.debug.assert(n <= std.math.maxInt(u32));
    // Every boundary starts at most one segment.
    var out: std.ArrayList(Seg) = try .initCapacity(a, 2 * n);
    errdefer out.deinit(a);
    try sweep(a, n, ctx, bounds, wins, &out);
    return out.toOwnedSlice(a);
}

/// `build` with the bounds in a slice.
pub fn buildSlice(a: Allocator, ranges: []const [2]u64, wins: Wins) Allocator.Error![]const Seg {
    return build(a, ranges.len, ranges, struct {
        fn f(rs: []const [2]u64, i: usize) [2]u64 {
            return rs[i];
        }
    }.f, wins);
}

fn sweep(a: Allocator, n_all: usize, ctx: anytype, comptime bounds: fn (@TypeOf(ctx), usize) [2]u64, wins: Wins, out: *std.ArrayList(Seg)) Allocator.Error!void {
    const Ranges = struct {
        ctx: @TypeOf(ctx),
        fn lo(r: @This(), i: u32) u64 {
            return bounds(r.ctx, i)[0];
        }
        fn hi(r: @This(), i: u32) u64 {
            return bounds(r.ctx, i)[1];
        }
    };
    const rs: Ranges = .{ .ctx = ctx };
    const order_buf = try a.alloc(u32, n_all);
    defer a.free(order_buf);
    var n: usize = 0;
    for (0..n_all) |i| if (rs.lo(@intCast(i)) <= rs.hi(@intCast(i))) {
        order_buf[n] = @intCast(i);
        n += 1;
    };
    const order = order_buf[0..n];
    std.mem.sort(u32, order, rs, struct {
        fn lt(r: Ranges, x: u32, y: u32) bool {
            return r.lo(x) < r.lo(y);
        }
    }.lt);

    // Where the set of ranges containing a code can change: every start,
    // and the code after every end.
    const bounds_buf = try a.alloc(u64, 2 * n);
    defer a.free(bounds_buf);
    var nb: usize = 0;
    for (order) |i| {
        bounds_buf[nb] = rs.lo(i);
        nb += 1;
        if (rs.hi(i) < std.math.maxInt(u64)) {
            bounds_buf[nb] = rs.hi(i) + 1;
            nb += 1;
        }
    }
    std.mem.sort(u64, bounds_buf[0..nb], {}, std.sort.asc(u64));
    var nu: usize = 0;
    for (bounds_buf[0..nb]) |b| {
        if (nu > 0 and bounds_buf[nu - 1] == b) continue;
        bounds_buf[nu] = b;
        nu += 1;
    }
    const bs = bounds_buf[0..nu];

    // Sweep the boundaries with a heap of the ranges started so far, best
    // on top; ranges that ended are dropped when they reach the top.
    var heap: Heap = .{ .wins = wins, .items = try a.alloc(u32, n) };
    defer a.free(heap.items);
    var next: usize = 0;
    for (bs, 0..) |b, k| {
        while (next < n and rs.lo(order[next]) == b) : (next += 1) heap.push(order[next]);
        while (heap.len > 0 and rs.hi(heap.items[0]) < b) heap.pop();
        if (heap.len == 0) continue;
        const top = heap.items[0];
        // No range starts or ends between two boundaries; past the last
        // one only ranges reaching the end of the key space are left.
        const hi = if (k + 1 < bs.len) bs[k + 1] - 1 else rs.hi(top);
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (last.index == top and last.hi +% 1 == b) {
                last.hi = hi;
                continue;
            }
        }
        out.appendAssumeCapacity(.{ .lo = b, .hi = hi, .index = top });
    }
}

/// The range that applies to `key`, if any.
pub fn find(segs: []const Seg, key: u64) ?u32 {
    // The last segment starting at or before the key.
    var lo: usize = 0;
    var hi: usize = segs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (segs[mid].lo <= key) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const s = segs[lo - 1];
    return if (key <= s.hi) s.index else null;
}

/// A binary heap of range indexes, the range that wins on top.
const Heap = struct {
    wins: Wins,
    items: []u32,
    len: usize = 0,

    fn better(h: *const Heap, x: u32, y: u32) bool {
        return if (h.wins == .first) x < y else x > y;
    }

    fn push(h: *Heap, v: u32) void {
        var i = h.len;
        h.items[i] = v;
        h.len += 1;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (!h.better(h.items[i], h.items[parent])) break;
            std.mem.swap(u32, &h.items[i], &h.items[parent]);
            i = parent;
        }
    }

    fn pop(h: *Heap) void {
        h.len -= 1;
        h.items[0] = h.items[h.len];
        var i: usize = 0;
        while (true) {
            const l = 2 * i + 1;
            if (l >= h.len) break;
            var c = l;
            if (l + 1 < h.len and h.better(h.items[l + 1], h.items[l])) c = l + 1;
            if (!h.better(h.items[c], h.items[i])) break;
            std.mem.swap(u32, &h.items[i], &h.items[c]);
            i = c;
        }
    }
};

/// The range a linear scan picks: the reference `build` must agree with.
fn scan(ranges: []const [2]u64, wins: Wins, key: u64) ?u32 {
    var found: ?u32 = null;
    for (ranges, 0..) |r, i| {
        if (key < r[0] or key > r[1]) continue;
        found = @intCast(i);
        if (wins == .first) break;
    }
    return found;
}

test "overlapping ranges: first or last definition wins" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ranges = [_][2]u64{
        .{ 10, 20 }, .{ 15, 30 },  .{ 0, 100 }, .{ 40, 40 },                    .{ 50, 45 }, // empty
        .{ 25, 26 }, .{ 99, 200 }, .{ 7, 7 },   .{ 300, std.math.maxInt(u64) },
    };
    for ([_]Wins{ .first, .last }) |w| {
        const segs = try buildSlice(a, &ranges, w);
        for (segs[1..], 0..) |s, i| try std.testing.expect(s.lo > segs[i].hi);
        var key: u64 = 0;
        while (key < 320) : (key += 1) try std.testing.expectEqual(scan(&ranges, w, key), find(segs, key));
        try std.testing.expectEqual(scan(&ranges, w, std.math.maxInt(u64)), find(segs, std.math.maxInt(u64)));
    }
    try std.testing.expectEqual(@as(usize, 0), (try buildSlice(a, &.{}, .first)).len);
}

test "random ranges agree with a linear scan" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(7);
    const rnd = prng.random();
    for (0..50) |_| {
        var ranges: [40][2]u64 = undefined;
        for (&ranges) |*r| {
            const lo = rnd.uintLessThan(u64, 200);
            r.* = .{ lo, lo + rnd.uintLessThan(u64, 30) -% 3 };
        }
        for ([_]Wins{ .first, .last }) |w| {
            const segs = try buildSlice(a, &ranges, w);
            var key: u64 = 0;
            while (key < 240) : (key += 1) try std.testing.expectEqual(scan(&ranges, w, key), find(segs, key));
        }
    }
}
