//! Geometry for the renderer: affine matrices, points and paths.
//!
//! Matrices use the PDF convention [a b c d e f]: a point (x, y) maps to
//! (a·x + c·y + e, b·x + d·y + f), and `mul(m1, m2)` applies m1 first, then
//! m2 (the PDF product m1 × m2).
//!
//! A `Path` is a list of verbs with their points; curves are quadratic
//! (TrueType) or cubic Béziers. It owns its allocator so outline producers
//! (font parsers, the content interpreter) can build paths concisely:
//!
//!   var p: Path = .init(gpa);
//!   defer p.deinit();
//!   try p.moveTo(0, 0);
//!   try p.curveTo(1, 2, 3, 4, 5, 6);
//!   try p.close();
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Point = struct {
    x: f64,
    y: f64,
};

pub const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    pub const identity: Matrix = .{};

    pub fn fromArray(v: [6]f64) Matrix {
        return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
    }

    pub fn translate(tx: f64, ty: f64) Matrix {
        return .{ .e = tx, .f = ty };
    }

    pub fn scale(sx: f64, sy: f64) Matrix {
        return .{ .a = sx, .d = sy };
    }

    /// m1 × m2: apply m1 first, then m2.
    pub fn mul(m1: Matrix, m2: Matrix) Matrix {
        return .{
            .a = m1.a * m2.a + m1.b * m2.c,
            .b = m1.a * m2.b + m1.b * m2.d,
            .c = m1.c * m2.a + m1.d * m2.c,
            .d = m1.c * m2.b + m1.d * m2.d,
            .e = m1.e * m2.a + m1.f * m2.c + m2.e,
            .f = m1.e * m2.b + m1.f * m2.d + m2.f,
        };
    }

    pub fn apply(m: Matrix, x: f64, y: f64) Point {
        return .{ .x = m.a * x + m.c * y + m.e, .y = m.b * x + m.d * y + m.f };
    }

    /// Transform a vector (no translation).
    pub fn applyVec(m: Matrix, x: f64, y: f64) Point {
        return .{ .x = m.a * x + m.c * y, .y = m.b * x + m.d * y };
    }

    pub fn det(m: Matrix) f64 {
        return m.a * m.d - m.b * m.c;
    }

    pub fn invert(m: Matrix) ?Matrix {
        const dt = m.det();
        if (dt == 0 or !std.math.isFinite(dt)) return null;
        const id = 1 / dt;
        return .{
            .a = m.d * id,
            .b = -m.b * id,
            .c = -m.c * id,
            .d = m.a * id,
            .e = (m.c * m.f - m.d * m.e) * id,
            .f = (m.b * m.e - m.a * m.f) * id,
        };
    }

    /// Geometric mean of the axis scale factors: how much a unit length
    /// grows, on average (used for line widths and flattening tolerance).
    pub fn meanScale(m: Matrix) f64 {
        return @sqrt(@abs(m.det()));
    }

    /// Largest scale factor along any direction.
    pub fn maxScale(m: Matrix) f64 {
        // Singular values of the 2x2 part.
        const p = m.a * m.a + m.b * m.b + m.c * m.c + m.d * m.d;
        const q = m.det();
        const disc = @max(0, p * p / 4 - q * q);
        return @sqrt(p / 2 + @sqrt(disc));
    }

    pub fn isFinite(m: Matrix) bool {
        inline for (.{ "a", "b", "c", "d", "e", "f" }) |n| {
            if (!std.math.isFinite(@field(m, n))) return false;
        }
        return true;
    }
};

pub const Rect = struct {
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,

    pub const empty: Rect = .{ .x0 = std.math.inf(f64), .y0 = std.math.inf(f64), .x1 = -std.math.inf(f64), .y1 = -std.math.inf(f64) };

    pub fn isEmpty(r: Rect) bool {
        return !(r.x1 > r.x0 and r.y1 > r.y0);
    }

    pub fn add(r: *Rect, x: f64, y: f64) void {
        r.x0 = @min(r.x0, x);
        r.y0 = @min(r.y0, y);
        r.x1 = @max(r.x1, x);
        r.y1 = @max(r.y1, y);
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }

    /// Bounding box of this rectangle mapped through `m`.
    pub fn transform(r: Rect, m: Matrix) Rect {
        var out: Rect = .empty;
        for ([_][2]f64{ .{ r.x0, r.y0 }, .{ r.x1, r.y0 }, .{ r.x0, r.y1 }, .{ r.x1, r.y1 } }) |c| {
            const p = m.apply(c[0], c[1]);
            out.add(p.x, p.y);
        }
        return out;
    }
};

pub const Verb = enum(u8) {
    /// 1 point
    move,
    /// 1 point
    line,
    /// 2 points: control, end
    quad,
    /// 3 points: control 1, control 2, end
    cubic,
    /// 0 points
    close,

    pub fn pointCount(v: Verb) usize {
        return switch (v) {
            .move, .line => 1,
            .quad => 2,
            .cubic => 3,
            .close => 0,
        };
    }
};

pub const Path = struct {
    gpa: Allocator,
    verbs: std.ArrayList(Verb) = .empty,
    points: std.ArrayList(Point) = .empty,
    /// Start of the current subpath, for `close` and curves after `close`.
    start: Point = .{ .x = 0, .y = 0 },
    /// True once the current subpath has a starting point.
    open: bool = false,

    pub fn init(gpa: Allocator) Path {
        return .{ .gpa = gpa };
    }

    pub fn deinit(p: *Path) void {
        p.verbs.deinit(p.gpa);
        p.points.deinit(p.gpa);
        p.* = undefined;
    }

    pub fn clear(p: *Path) void {
        p.verbs.clearRetainingCapacity();
        p.points.clearRetainingCapacity();
        p.open = false;
    }

    pub fn isEmpty(p: *const Path) bool {
        return p.verbs.items.len == 0;
    }

    /// The current point (end of the last segment), if any.
    pub fn current(p: *const Path) ?Point {
        if (!p.open) return null;
        const v = p.verbs.items;
        if (v.len > 0 and v[v.len - 1] == .close) return p.start;
        if (p.points.items.len == 0) return null;
        return p.points.items[p.points.items.len - 1];
    }

    pub fn moveTo(p: *Path, x: f64, y: f64) Allocator.Error!void {
        // Consecutive moves: only the last one matters.
        const v = p.verbs.items;
        if (v.len > 0 and v[v.len - 1] == .move) {
            p.points.items[p.points.items.len - 1] = .{ .x = x, .y = y };
        } else {
            try p.verbs.append(p.gpa, .move);
            try p.points.append(p.gpa, .{ .x = x, .y = y });
        }
        p.start = .{ .x = x, .y = y };
        p.open = true;
    }

    /// Start a subpath at the current point if a segment follows `close`
    /// (or nothing at all).
    fn ensureStart(p: *Path) Allocator.Error!void {
        const v = p.verbs.items;
        if (!p.open) {
            try p.moveTo(0, 0);
        } else if (v.len > 0 and v[v.len - 1] == .close) {
            try p.moveTo(p.start.x, p.start.y);
        }
    }

    pub fn lineTo(p: *Path, x: f64, y: f64) Allocator.Error!void {
        try p.ensureStart();
        try p.verbs.append(p.gpa, .line);
        try p.points.append(p.gpa, .{ .x = x, .y = y });
    }

    pub fn quadTo(p: *Path, cx: f64, cy: f64, x: f64, y: f64) Allocator.Error!void {
        try p.ensureStart();
        try p.verbs.append(p.gpa, .quad);
        try p.points.appendSlice(p.gpa, &.{ .{ .x = cx, .y = cy }, .{ .x = x, .y = y } });
    }

    pub fn curveTo(p: *Path, c1x: f64, c1y: f64, c2x: f64, c2y: f64, x: f64, y: f64) Allocator.Error!void {
        try p.ensureStart();
        try p.verbs.append(p.gpa, .cubic);
        try p.points.appendSlice(p.gpa, &.{ .{ .x = c1x, .y = c1y }, .{ .x = c2x, .y = c2y }, .{ .x = x, .y = y } });
    }

    pub fn close(p: *Path) Allocator.Error!void {
        const v = p.verbs.items;
        if (!p.open or v.len == 0 or v[v.len - 1] == .close) return;
        try p.verbs.append(p.gpa, .close);
    }

    /// Axis-aligned rectangle as a closed subpath (the `re` operator).
    pub fn rect(p: *Path, x: f64, y: f64, w: f64, h: f64) Allocator.Error!void {
        try p.moveTo(x, y);
        try p.lineTo(x + w, y);
        try p.lineTo(x + w, y + h);
        try p.lineTo(x, y + h);
        try p.close();
    }

    /// Map every point through `m`.
    pub fn transform(p: *Path, m: Matrix) void {
        for (p.points.items) |*pt| pt.* = m.apply(pt.x, pt.y);
        p.start = m.apply(p.start.x, p.start.y);
    }

    /// Append the subpaths of `src`, mapped through `m`.
    pub fn appendPath(p: *Path, src: *const Path, m: Matrix) Allocator.Error!void {
        try p.verbs.appendSlice(p.gpa, src.verbs.items);
        try p.points.ensureUnusedCapacity(p.gpa, src.points.items.len);
        for (src.points.items) |pt| p.points.appendAssumeCapacity(m.apply(pt.x, pt.y));
        if (src.open) {
            p.open = true;
            p.start = m.apply(src.start.x, src.start.y);
        }
    }

    /// Bounding box of all points (control points included).
    pub fn bounds(p: *const Path) Rect {
        var r: Rect = .empty;
        for (p.points.items) |pt| r.add(pt.x, pt.y);
        return r;
    }

    /// If the path is a single axis-aligned rectangle, return it.
    pub fn asRect(p: *const Path) ?Rect {
        const v = p.verbs.items;
        const pts = p.points.items;
        // move + 3 or 4 lines, optionally closed.
        var n_lines: usize = 0;
        for (v, 0..) |verb, i| switch (verb) {
            .move => if (i != 0) return null,
            .line => n_lines += 1,
            .close => if (i != v.len - 1) return null,
            else => return null,
        };
        if (v.len == 0 or v[0] != .move) return null;
        if (n_lines != 3 and n_lines != 4) return null;
        if (v[v.len - 1] != .close and n_lines != 4) return null;
        var corners: [5]Point = undefined;
        @memcpy(corners[0 .. n_lines + 1], pts[0 .. n_lines + 1]);
        if (n_lines == 4) {
            if (corners[4].x != corners[0].x or corners[4].y != corners[0].y) return null;
        }
        // Edges alternate horizontal/vertical.
        const c = corners[0..4];
        const h0 = c[0].y == c[1].y and c[1].x == c[2].x and c[2].y == c[3].y and c[3].x == c[0].x;
        const v0 = c[0].x == c[1].x and c[1].y == c[2].y and c[2].x == c[3].x and c[3].y == c[0].y;
        if (!h0 and !v0) return null;
        var r: Rect = .empty;
        for (c) |pt| r.add(pt.x, pt.y);
        return r;
    }
};

/// Flatten curves into line segments. `tolerance` is the maximum distance
/// (in the path's units) between a curve and its polyline. Calls
/// `sink.line(x0, y0, x1, y1)` for every segment, including the closing
/// segment of every subpath (fills close implicitly).
pub fn flatten(p: *const Path, tolerance: f64, sink: anytype) !void {
    const pts = p.points.items;
    var pi: usize = 0;
    var start: Point = .{ .x = 0, .y = 0 };
    var cur: Point = .{ .x = 0, .y = 0 };
    var have = false;
    for (p.verbs.items) |verb| {
        switch (verb) {
            .move => {
                if (have and (cur.x != start.x or cur.y != start.y)) try sink.line(cur.x, cur.y, start.x, start.y);
                start = pts[pi];
                cur = start;
                have = true;
                pi += 1;
            },
            .line => {
                const q = pts[pi];
                try sink.line(cur.x, cur.y, q.x, q.y);
                cur = q;
                pi += 1;
            },
            .quad => {
                const c = pts[pi];
                const e = pts[pi + 1];
                // Elevate to cubic.
                const c1: Point = .{ .x = cur.x + 2.0 / 3.0 * (c.x - cur.x), .y = cur.y + 2.0 / 3.0 * (c.y - cur.y) };
                const c2: Point = .{ .x = e.x + 2.0 / 3.0 * (c.x - e.x), .y = e.y + 2.0 / 3.0 * (c.y - e.y) };
                try flattenCubic(cur, c1, c2, e, tolerance, sink);
                cur = e;
                pi += 2;
            },
            .cubic => {
                const e = pts[pi + 2];
                try flattenCubic(cur, pts[pi], pts[pi + 1], e, tolerance, sink);
                cur = e;
                pi += 3;
            },
            .close => {
                if (cur.x != start.x or cur.y != start.y) try sink.line(cur.x, cur.y, start.x, start.y);
                cur = start;
            },
        }
    }
    if (have and (cur.x != start.x or cur.y != start.y)) try sink.line(cur.x, cur.y, start.x, start.y);
}

/// Number of line segments needed to approximate a cubic within `tolerance`.
pub fn cubicSegments(p0: Point, p1: Point, p2: Point, p3: Point, tolerance: f64) usize {
    // Bound on the second difference (Wang's formula).
    const ddx = @max(@abs(p0.x - 2 * p1.x + p2.x), @abs(p1.x - 2 * p2.x + p3.x));
    const ddy = @max(@abs(p0.y - 2 * p1.y + p2.y), @abs(p1.y - 2 * p2.y + p3.y));
    const dd = @sqrt(ddx * ddx + ddy * ddy);
    const tol = @max(tolerance, 1e-6);
    const n = @ceil(@sqrt(dd * 0.75 / tol));
    if (!std.math.isFinite(n)) return 1;
    return @intFromFloat(std.math.clamp(n, 1, 500));
}

pub fn flattenCubic(p0: Point, p1: Point, p2: Point, p3: Point, tolerance: f64, sink: anytype) !void {
    const n = cubicSegments(p0, p1, p2, p3, tolerance);
    var prev = p0;
    const nf: f64 = @floatFromInt(n);
    for (1..n + 1) |i| {
        const t = @as(f64, @floatFromInt(i)) / nf;
        const pt = if (i == n) p3 else cubicAt(p0, p1, p2, p3, t);
        try sink.line(prev.x, prev.y, pt.x, pt.y);
        prev = pt;
    }
}

pub fn cubicAt(p0: Point, p1: Point, p2: Point, p3: Point, t: f64) Point {
    const mt = 1 - t;
    const a = mt * mt * mt;
    const b = 3 * mt * mt * t;
    const c = 3 * mt * t * t;
    const d = t * t * t;
    return .{ .x = a * p0.x + b * p1.x + c * p2.x + d * p3.x, .y = a * p0.y + b * p1.y + c * p2.y + d * p3.y };
}

test "matrix multiply and invert" {
    const t = std.testing;
    const m = Matrix.mul(.{ .a = 2, .d = 3 }, Matrix.translate(10, 20));
    const p = m.apply(1, 1);
    try t.expectEqual(@as(f64, 12), p.x);
    try t.expectEqual(@as(f64, 23), p.y);
    const inv = m.invert().?;
    const q = inv.apply(12, 23);
    try t.expectApproxEqAbs(@as(f64, 1), q.x, 1e-12);
    try t.expectApproxEqAbs(@as(f64, 1), q.y, 1e-12);
    try t.expect(Matrix.invert(.{ .a = 0, .d = 0 }) == null);
    try t.expectApproxEqAbs(@as(f64, 3), Matrix.maxScale(.{ .a = 2, .d = 3 }), 1e-12);
}

test "path building and rect detection" {
    const t = std.testing;
    var p: Path = .init(t.allocator);
    defer p.deinit();
    try p.rect(1, 2, 3, 4);
    const r = p.asRect().?;
    try t.expectEqual(@as(f64, 1), r.x0);
    try t.expectEqual(@as(f64, 6), r.y1);
    try p.lineTo(9, 9); // starts a new subpath at the closed start
    try t.expect(p.asRect() == null);
    try t.expectEqual(Verb.move, p.verbs.items[p.verbs.items.len - 2]);
}

test "flatten closes subpaths" {
    const t = std.testing;
    var p: Path = .init(t.allocator);
    defer p.deinit();
    try p.moveTo(0, 0);
    try p.curveTo(0, 10, 10, 10, 10, 0);
    const Sink = struct {
        n: usize = 0,
        last: Point = .{ .x = -1, .y = -1 },
        fn line(s: *@This(), x0: f64, y0: f64, x1: f64, y1: f64) !void {
            _ = x0;
            _ = y0;
            s.n += 1;
            s.last = .{ .x = x1, .y = y1 };
        }
    };
    var s: Sink = .{};
    try flatten(&p, 0.1, &s);
    try t.expect(s.n > 4);
    try t.expectEqual(@as(f64, 0), s.last.x);
}
