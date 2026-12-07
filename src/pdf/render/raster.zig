//! Anti-aliased scanline rasterizer with exact-area coverage.
//!
//! Paths are flattened to line segments in device space. Each segment adds
//! signed coverage to the pixel cells it crosses (`cover`: the vertical
//! extent inside the cell; `area`: cover weighted by the horizontal position
//! of the edge inside the cell). Sweeping a row from left to right while
//! accumulating `cover` gives the winding number of every pixel, with
//! fractional values on edge pixels; the fill rule turns that into coverage.
//! This is the method of FreeType's "smooth" rasterizer and libart.
//!
//! Output is delivered row by row as 8-bit coverage to a sink:
//!   sink.row(y, x0, coverage)   // coverage[i] is the pixel (x0 + i, y)
//! Rows arrive top to bottom; pixels outside the reported range have zero
//! coverage.
const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");

pub const FillRule = enum { nonzero, evenodd };

/// Integer pixel rectangle, half-open: [x0, x1) x [y0, y1).
pub const IRect = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    pub const empty: IRect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };

    pub fn isEmpty(r: IRect) bool {
        return r.x1 <= r.x0 or r.y1 <= r.y0;
    }

    pub fn intersect(a: IRect, b: IRect) IRect {
        const r: IRect = .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
        return if (r.isEmpty()) empty else r;
    }

    pub fn width(r: IRect) usize {
        return if (r.isEmpty()) 0 else @intCast(r.x1 - r.x0);
    }

    pub fn height(r: IRect) usize {
        return if (r.isEmpty()) 0 else @intCast(r.y1 - r.y0);
    }

    /// Smallest pixel rectangle containing `r` (clamped to a sane range).
    pub fn fromRect(r: geom.Rect) IRect {
        if (r.isEmpty() or !std.math.isFinite(r.x0 + r.x1 + r.y0 + r.y1)) return empty;
        return .{ .x0 = clampI(@floor(r.x0)), .y0 = clampI(@floor(r.y0)), .x1 = clampI(@ceil(r.x1)), .y1 = clampI(@ceil(r.y1)) };
    }

    /// Pixel rectangle with edges rounded to the nearest pixel boundary.
    pub fn fromRectRounded(r: geom.Rect) IRect {
        if (r.isEmpty() or !std.math.isFinite(r.x0 + r.x1 + r.y0 + r.y1)) return empty;
        return .{ .x0 = clampI(@round(r.x0)), .y0 = clampI(@round(r.y0)), .x1 = clampI(@round(r.x1)), .y1 = clampI(@round(r.y1)) };
    }
};

const coord_limit: f64 = 1 << 24;

fn clampI(v: f64) i32 {
    return @intFromFloat(std.math.clamp(v, -coord_limit, coord_limit));
}

const Cell = struct {
    x: i32,
    y: i32,
    cover: f32,
    area: f32,
};

/// Reusable rasterizer state. Not thread-safe; keep one per renderer.
pub const Rasterizer = struct {
    gpa: Allocator,
    cells: std.ArrayList(Cell) = .empty,
    sorted: std.ArrayList(Cell) = .empty,
    row_counts: std.ArrayList(u32) = .empty,
    coverage: std.ArrayList(u8) = .empty,
    /// Clip box for the current path (pixels).
    clip: IRect = .empty,
    /// Float bounds of the clip box.
    fx0: f64 = 0,
    fx1: f64 = 0,
    fy0: f64 = 0,
    fy1: f64 = 0,
    /// Rows actually touched by cells.
    min_y: i32 = 0,
    max_y: i32 = 0,
    /// Hard limit on cells per path, to bound memory on hostile input.
    max_cells: usize = 1 << 24,
    overflow: bool = false,

    pub fn init(gpa: Allocator) Rasterizer {
        return .{ .gpa = gpa };
    }

    pub fn deinit(r: *Rasterizer) void {
        r.cells.deinit(r.gpa);
        r.sorted.deinit(r.gpa);
        r.row_counts.deinit(r.gpa);
        r.coverage.deinit(r.gpa);
    }

    /// Start a new path clipped to `clip`.
    pub fn reset(r: *Rasterizer, clip: IRect) void {
        r.cells.clearRetainingCapacity();
        r.clip = clip;
        r.fx0 = @floatFromInt(clip.x0);
        r.fx1 = @floatFromInt(clip.x1);
        r.fy0 = @floatFromInt(clip.y0);
        r.fy1 = @floatFromInt(clip.y1);
        r.min_y = std.math.maxInt(i32);
        r.max_y = std.math.minInt(i32);
        r.overflow = false;
    }

    /// Add a path (any coordinates; flattened with `tolerance` pixels).
    pub fn addPath(r: *Rasterizer, path: *const geom.Path, m: geom.Matrix, tolerance: f64) Allocator.Error!void {
        if (r.clip.isEmpty()) return;
        // Flatten in device space: transform the path points first so the
        // tolerance is measured in pixels.
        if (isIdentity(m)) {
            var sink: DirectSink = .{ .r = r };
            try geom.flatten(path, tolerance, &sink);
        } else {
            var tmp = geom.Path.init(r.gpa);
            defer tmp.deinit();
            try tmp.appendPath(path, m);
            var sink: DirectSink = .{ .r = r };
            try geom.flatten(&tmp, tolerance, &sink);
        }
    }

    const DirectSink = struct {
        r: *Rasterizer,
        pub fn line(s: *@This(), x0: f64, y0: f64, x1: f64, y1: f64) Allocator.Error!void {
            try s.r.addLine(x0, y0, x1, y1);
        }
    };

    fn isIdentity(m: geom.Matrix) bool {
        return m.a == 1 and m.b == 0 and m.c == 0 and m.d == 1 and m.e == 0 and m.f == 0;
    }

    /// Add one edge in device coordinates.
    pub fn addLine(r: *Rasterizer, x0_in: f64, y0_in: f64, x1_in: f64, y1_in: f64) Allocator.Error!void {
        if (r.overflow) return;
        if (!(std.math.isFinite(x0_in) and std.math.isFinite(y0_in) and std.math.isFinite(x1_in) and std.math.isFinite(y1_in))) return;
        var x0 = x0_in;
        var y0 = y0_in;
        var x1 = x1_in;
        var y1 = y1_in;
        if (y0 == y1) return;
        // Vertical clipping: drop or cut the parts above and below.
        const top = r.fy0;
        const bot = r.fy1;
        if ((y0 <= top and y1 <= top) or (y0 >= bot and y1 >= bot)) return;
        if (y0 < top or y1 < top) {
            const t = (top - y0) / (y1 - y0);
            const xt = x0 + t * (x1 - x0);
            if (y0 < top) {
                x0 = xt;
                y0 = top;
            } else {
                x1 = xt;
                y1 = top;
            }
        }
        if (y0 > bot or y1 > bot) {
            const t = (bot - y0) / (y1 - y0);
            const xt = x0 + t * (x1 - x0);
            if (y0 > bot) {
                x0 = xt;
                y0 = bot;
            } else {
                x1 = xt;
                y1 = bot;
            }
        }
        if (y0 == y1) return;
        // Horizontal clipping: the part left of the clip box still
        // contributes winding, so it is moved onto the left edge; the part
        // right of it contributes nothing visible.
        const left = r.fx0;
        const right = r.fx1;
        if (x0 >= right and x1 >= right) return;
        if (x0 <= left and x1 <= left) {
            try r.lineInRange(left, y0, left, y1);
            return;
        }
        if ((x0 < left) != (x1 < left)) {
            const t = (left - x0) / (x1 - x0);
            const ym = y0 + t * (y1 - y0);
            if (x0 < left) {
                try r.lineInRange(left, y0, left, ym);
                try r.clipRight(left, ym, x1, y1);
            } else {
                try r.clipRight(x0, y0, left, ym);
                try r.lineInRange(left, ym, left, y1);
            }
            return;
        }
        try r.clipRight(x0, y0, x1, y1);
    }

    fn clipRight(r: *Rasterizer, x0: f64, y0: f64, x1: f64, y1: f64) Allocator.Error!void {
        const right = r.fx1;
        if (x0 <= right and x1 <= right) return r.lineInRange(x0, y0, x1, y1);
        if (x0 >= right and x1 >= right) return;
        const t = (right - x0) / (x1 - x0);
        const ym = y0 + t * (y1 - y0);
        if (x0 < right) {
            try r.lineInRange(x0, y0, right, ym);
        } else {
            try r.lineInRange(right, ym, x1, y1);
        }
    }

    /// Edge known to lie inside the clip box.
    fn lineInRange(r: *Rasterizer, x0: f64, y0: f64, x1: f64, y1: f64) Allocator.Error!void {
        if (y0 == y1) return;
        const dir: f64 = if (y1 > y0) 1 else -1;
        // Walk rows from the upper end to the lower end.
        const ya = @min(y0, y1);
        const yb = @max(y0, y1);
        const xa = if (y0 < y1) x0 else x1;
        const xb = if (y0 < y1) x1 else x0;
        const dxdy = (xb - xa) / (yb - ya);
        var row_f = @floor(ya);
        var y_top = ya;
        var x_top = xa;
        // Clamp the row range so x exactly on the right edge stays inside.
        const max_x = r.fx1 - 1e-9;
        while (y_top < yb) {
            const row_end = @min(row_f + 1, yb);
            const x_bot = if (row_end == yb) xb else xa + (row_end - ya) * dxdy;
            const row: i32 = @intFromFloat(row_f);
            try r.rowSegment(row, @min(x_top, max_x), y_top - row_f, @min(x_bot, max_x), row_end - row_f, dir);
            if (r.overflow) return;
            y_top = row_end;
            x_top = x_bot;
            row_f += 1;
        }
    }

    /// One edge piece within a single row; ys are relative to the row top.
    fn rowSegment(r: *Rasterizer, row: i32, xa: f64, ya: f64, xb: f64, yb: f64, dir: f64) Allocator.Error!void {
        if (row < r.min_y) r.min_y = row;
        if (row > r.max_y) r.max_y = row;
        const ca = @floor(xa);
        const cb = @floor(xb);
        if (ca == cb) {
            const dy = (yb - ya) * dir;
            const fx = (xa - ca + xb - ca) * 0.5;
            return r.addCell(@intFromFloat(ca), row, dy, dy * fx);
        }
        // Crosses cell boundaries: split at every integer x.
        const dydx = (yb - ya) / (xb - xa);
        var x = xa;
        var y = ya;
        if (xb > xa) {
            var cx = ca;
            while (cx < cb) : (cx += 1) {
                const nx = cx + 1;
                const ny = ya + (nx - xa) * dydx;
                const dy = (ny - y) * dir;
                try r.addCell(@intFromFloat(cx), row, dy, dy * ((x - cx) + 1) * 0.5);
                x = nx;
                y = ny;
            }
            const dy = (yb - y) * dir;
            try r.addCell(@intFromFloat(cb), row, dy, dy * ((xb - cb) * 0.5));
        } else {
            var cx = ca;
            while (cx > cb) : (cx -= 1) {
                const nx = cx;
                const ny = ya + (nx - xa) * dydx;
                const dy = (ny - y) * dir;
                try r.addCell(@intFromFloat(cx), row, dy, dy * ((x - cx) * 0.5));
                x = nx;
                y = ny;
            }
            const dy = (yb - y) * dir;
            try r.addCell(@intFromFloat(cb), row, dy, dy * ((xb - cb) + 1) * 0.5);
        }
    }

    fn addCell(r: *Rasterizer, x: i32, y: i32, cover: f64, area: f64) Allocator.Error!void {
        const items = r.cells.items;
        if (items.len > 0) {
            const last = &items[items.len - 1];
            if (last.x == x and last.y == y) {
                last.cover += @floatCast(cover);
                last.area += @floatCast(area);
                return;
            }
        }
        if (items.len >= r.max_cells) {
            r.overflow = true;
            return;
        }
        try r.cells.append(r.gpa, .{ .x = x, .y = y, .cover = @floatCast(cover), .area = @floatCast(area) });
    }

    /// Bounding box of the coverage produced so far (pixels).
    pub fn bounds(r: *const Rasterizer) IRect {
        if (r.cells.items.len == 0) return .empty;
        var x0: i32 = std.math.maxInt(i32);
        var x1: i32 = std.math.minInt(i32);
        for (r.cells.items) |c| {
            x0 = @min(x0, c.x);
            x1 = @max(x1, c.x);
        }
        return .{ .x0 = x0, .y0 = r.min_y, .x1 = x1 + 1, .y1 = r.max_y + 1 };
    }

    /// Sweep the cells and emit coverage rows to `sink`.
    pub fn sweep(r: *Rasterizer, rule: FillRule, sink: anytype) !void {
        const cells = r.cells.items;
        if (cells.len == 0) return;
        const y0 = r.min_y;
        const nrows: usize = @intCast(r.max_y - r.min_y + 1);
        // Counting sort by row.
        try r.row_counts.resize(r.gpa, nrows + 1);
        const counts = r.row_counts.items;
        @memset(counts, 0);
        for (cells) |c| counts[@intCast(c.y - y0 + 1)] += 1;
        for (1..nrows + 1) |i| counts[i] += counts[i - 1];
        try r.sorted.resize(r.gpa, cells.len);
        const sorted = r.sorted.items;
        {
            // counts[i] is now the start of row i; use a running cursor.
            for (cells) |c| {
                const ri: usize = @intCast(c.y - y0);
                sorted[counts[ri]] = c;
                counts[ri] += 1;
            }
            // Restore the starts (shift right by one row).
            var i: usize = nrows;
            while (i > 0) : (i -= 1) counts[i] = counts[i - 1];
            counts[0] = 0;
        }
        const clip_x1 = r.clip.x1;
        for (0..nrows) |ri| {
            const row_cells = sorted[counts[ri]..counts[ri + 1]];
            if (row_cells.len == 0) continue;
            std.sort.pdq(Cell, row_cells, {}, cellLess);
            const rx0 = row_cells[0].x;
            var rx1 = row_cells[row_cells.len - 1].x + 1;
            // Winding left over after the last cell (open paths) extends to
            // the clip edge.
            var total: f32 = 0;
            for (row_cells) |c| total += c.cover;
            if (@abs(total) > 0.001) rx1 = clip_x1;
            if (rx1 <= rx0) continue;
            const width: usize = @intCast(rx1 - rx0);
            try r.coverage.resize(r.gpa, width);
            const cov = r.coverage.items;
            var acc: f32 = 0;
            var x = rx0;
            var i: usize = 0;
            while (i < row_cells.len) {
                const cx = row_cells[i].x;
                // Span between cells: constant winding.
                if (cx > x) {
                    const v = coverageOf(acc, rule);
                    @memset(cov[@intCast(x - rx0)..@intCast(cx - rx0)], v);
                }
                var cover: f32 = 0;
                var area: f32 = 0;
                while (i < row_cells.len and row_cells[i].x == cx) : (i += 1) {
                    cover += row_cells[i].cover;
                    area += row_cells[i].area;
                }
                cov[@intCast(cx - rx0)] = coverageOf(acc + cover - area, rule);
                acc += cover;
                x = cx + 1;
            }
            if (rx1 > x) @memset(cov[@intCast(x - rx0)..], coverageOf(acc, rule));
            try sink.row(@as(i32, @intCast(ri)) + y0, rx0, cov);
        }
    }

    fn cellLess(_: void, a: Cell, b: Cell) bool {
        return a.x < b.x;
    }
};

/// Winding value -> 0..255 coverage.
pub fn coverageOf(w: f32, rule: FillRule) u8 {
    var v = @abs(w);
    switch (rule) {
        .nonzero => if (v > 1) {
            v = 1;
        },
        .evenodd => {
            v = @mod(v, 2);
            if (v > 1) v = 2 - v;
        },
    }
    return @intFromFloat(@min(255, v * 255 + 0.5));
}

/// An 8-bit coverage mask over a pixel rectangle; zero outside it.
pub const Mask = struct {
    rect: IRect,
    data: []u8,

    pub fn init(gpa: Allocator, rect: IRect) Allocator.Error!Mask {
        const data = try gpa.alloc(u8, rect.width() * rect.height());
        @memset(data, 0);
        return .{ .rect = rect, .data = data };
    }

    pub fn deinit(m: *Mask, gpa: Allocator) void {
        gpa.free(m.data);
        m.* = undefined;
    }

    pub fn at(m: *const Mask, x: i32, y: i32) u8 {
        if (x < m.rect.x0 or x >= m.rect.x1 or y < m.rect.y0 or y >= m.rect.y1) return 0;
        const w = m.rect.width();
        return m.data[@as(usize, @intCast(y - m.rect.y0)) * w + @as(usize, @intCast(x - m.rect.x0))];
    }

    /// The mask values for row `y` from `x0` for `len` pixels (zeros outside).
    pub fn rowSlice(m: *const Mask, y: i32, x0: i32, out: []u8) void {
        @memset(out, 0);
        if (y < m.rect.y0 or y >= m.rect.y1) return;
        const lo = @max(x0, m.rect.x0);
        const hi = @min(x0 + @as(i32, @intCast(out.len)), m.rect.x1);
        if (hi <= lo) return;
        const w = m.rect.width();
        const src_off = @as(usize, @intCast(y - m.rect.y0)) * w + @as(usize, @intCast(lo - m.rect.x0));
        const n: usize = @intCast(hi - lo);
        @memcpy(out[@intCast(lo - x0)..][0..n], m.data[src_off..][0..n]);
    }
};

/// Sink that writes coverage rows into a mask (multiplying with `base`
/// when given, so masks can be intersected).
pub const MaskSink = struct {
    mask: *Mask,
    base: ?*const Mask = null,

    pub fn row(s: *MaskSink, y: i32, x0: i32, cov: []const u8) !void {
        const m = s.mask;
        if (y < m.rect.y0 or y >= m.rect.y1) return;
        const w = m.rect.width();
        const lo = @max(x0, m.rect.x0);
        const hi = @min(x0 + @as(i32, @intCast(cov.len)), m.rect.x1);
        var x = lo;
        while (x < hi) : (x += 1) {
            var v: u32 = cov[@intCast(x - x0)];
            if (s.base) |b| v = mul255(v, b.at(x, y));
            m.data[@as(usize, @intCast(y - m.rect.y0)) * w + @as(usize, @intCast(x - m.rect.x0))] = @intCast(v);
        }
    }
};

/// (a * b) / 255, rounded.
pub inline fn mul255(a: u32, b: u32) u32 {
    const t = a * b + 128;
    return (t + (t >> 8)) >> 8;
}

const testing = std.testing;

const CollectSink = struct {
    w: usize,
    h: usize,
    px: []u8,
    pub fn row(s: *CollectSink, y: i32, x0: i32, cov: []const u8) !void {
        for (cov, 0..) |c, i| {
            const x = x0 + @as(i32, @intCast(i));
            if (x < 0 or y < 0 or x >= s.w or y >= s.h) continue;
            s.px[@as(usize, @intCast(y)) * s.w + @as(usize, @intCast(x))] = c;
        }
    }
};

fn rasterTest(path: *const geom.Path, rule: FillRule, w: usize, h: usize, px: []u8) !void {
    var r = Rasterizer.init(testing.allocator);
    defer r.deinit();
    r.reset(.{ .x0 = 0, .y0 = 0, .x1 = @intCast(w), .y1 = @intCast(h) });
    try r.addPath(path, .identity, 0.1);
    var sink: CollectSink = .{ .w = w, .h = h, .px = px };
    @memset(px, 0);
    try r.sweep(rule, &sink);
}

test "rectangle coverage is exact" {
    var p = geom.Path.init(testing.allocator);
    defer p.deinit();
    try p.rect(1.5, 1.25, 2, 2);
    var px: [6 * 6]u8 = undefined;
    try rasterTest(&p, .nonzero, 6, 6, &px);
    // Row 1: y 1.25..2 covers 75% vertically; x 1.5..3.5.
    try testing.expectEqual(@as(u8, 96), px[1 * 6 + 1]); // 0.5 * 0.75
    try testing.expectEqual(@as(u8, 191), px[1 * 6 + 2]); // 1 * 0.75
    try testing.expectEqual(@as(u8, 128), px[2 * 6 + 1]); // 0.5
    try testing.expectEqual(@as(u8, 255), px[2 * 6 + 2]);
    try testing.expectEqual(@as(u8, 128), px[2 * 6 + 3]);
    try testing.expectEqual(@as(u8, 0), px[2 * 6 + 4]);
    try testing.expectEqual(@as(u8, 64), px[3 * 6 + 2]); // y 3..3.25
    var total: u32 = 0;
    for (px) |v| total += v;
    // Area 4 pixels.
    try testing.expectApproxEqAbs(@as(f64, 4 * 255), @as(f64, @floatFromInt(total)), 4);
}

test "fill rules on overlapping squares" {
    var p = geom.Path.init(testing.allocator);
    defer p.deinit();
    try p.rect(0, 0, 4, 4);
    try p.rect(2, 2, 4, 4);
    var px: [8 * 8]u8 = undefined;
    try rasterTest(&p, .nonzero, 8, 8, &px);
    try testing.expectEqual(@as(u8, 255), px[3 * 8 + 3]);
    try rasterTest(&p, .evenodd, 8, 8, &px);
    try testing.expectEqual(@as(u8, 0), px[3 * 8 + 3]);
    try testing.expectEqual(@as(u8, 255), px[1 * 8 + 1]);
    try testing.expectEqual(@as(u8, 255), px[5 * 8 + 5]);
    // Opposite orientation (a hole) under non-zero.
    var q = geom.Path.init(testing.allocator);
    defer q.deinit();
    try q.rect(0, 0, 6, 6);
    try q.moveTo(2, 2);
    try q.lineTo(2, 4);
    try q.lineTo(4, 4);
    try q.lineTo(4, 2);
    try q.close();
    try rasterTest(&q, .nonzero, 8, 8, &px);
    try testing.expectEqual(@as(u8, 0), px[3 * 8 + 3]);
    try testing.expectEqual(@as(u8, 255), px[1 * 8 + 1]);
}

test "circle area and clipping" {
    var p = geom.Path.init(testing.allocator);
    defer p.deinit();
    // Circle of radius 20 centred at (16, 16), half outside a 32x32 box.
    const k = 0.5522847498 * 20.0;
    const cx = 16.0;
    const cy = 16.0;
    try p.moveTo(cx + 20, cy);
    try p.curveTo(cx + 20, cy + k, cx + k, cy + 20, cx, cy + 20);
    try p.curveTo(cx - k, cy + 20, cx - 20, cy + k, cx - 20, cy);
    try p.curveTo(cx - 20, cy - k, cx - k, cy - 20, cx, cy - 20);
    try p.curveTo(cx + k, cy - 20, cx + 20, cy - k, cx + 20, cy);
    try p.close();
    var px: [64 * 64]u8 = undefined;
    try rasterTest(&p, .nonzero, 64, 64, &px);
    var total: f64 = 0;
    for (px) |v| total += @floatFromInt(v);
    // Quarter of the disc is clipped at x<0 and y<0... the circle spans
    // -4..36, so only the part inside 0..64 counts.
    var expect: f64 = 0;
    for (0..64) |yi| for (0..64) |xi| {
        // 4x4 supersampled reference.
        var n: f64 = 0;
        for (0..4) |sy| for (0..4) |sx| {
            const x = @as(f64, @floatFromInt(xi)) + (@as(f64, @floatFromInt(sx)) + 0.5) / 4 - cx;
            const y = @as(f64, @floatFromInt(yi)) + (@as(f64, @floatFromInt(sy)) + 0.5) / 4 - cy;
            if (x * x + y * y <= 400) n += 1;
        };
        expect += n / 16 * 255;
    };
    try testing.expectApproxEqRel(expect, total, 0.01);
}

test "mask sink intersects" {
    const gpa = testing.allocator;
    var p = geom.Path.init(gpa);
    defer p.deinit();
    try p.rect(0, 0, 4, 2);
    var r = Rasterizer.init(gpa);
    defer r.deinit();
    const box: IRect = .{ .x0 = 0, .y0 = 0, .x1 = 4, .y1 = 4 };
    r.reset(box);
    try r.addPath(&p, .identity, 0.1);
    var m1 = try Mask.init(gpa, box);
    defer m1.deinit(gpa);
    var s1: MaskSink = .{ .mask = &m1 };
    try r.sweep(.nonzero, &s1);
    try testing.expectEqual(@as(u8, 255), m1.at(1, 1));
    try testing.expectEqual(@as(u8, 0), m1.at(1, 3));
    p.clear();
    try p.rect(2, 0, 2, 4);
    r.reset(box);
    try r.addPath(&p, .identity, 0.1);
    var m2 = try Mask.init(gpa, box);
    defer m2.deinit(gpa);
    var s2: MaskSink = .{ .mask = &m2, .base = &m1 };
    try r.sweep(.nonzero, &s2);
    try testing.expectEqual(@as(u8, 0), m2.at(1, 1));
    try testing.expectEqual(@as(u8, 255), m2.at(3, 1));
    try testing.expectEqual(@as(u8, 0), m2.at(3, 3));
}

test "hostile coordinates" {
    var p = geom.Path.init(testing.allocator);
    defer p.deinit();
    try p.moveTo(-1e30, 5);
    try p.lineTo(1e30, 7);
    try p.lineTo(std.math.nan(f64), 1);
    try p.lineTo(3, std.math.inf(f64));
    try p.close();
    var px: [8 * 8]u8 = undefined;
    try rasterTest(&p, .nonzero, 8, 8, &px);
}
