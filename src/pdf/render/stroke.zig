//! Stroking: converts a path into the outline of its stroke, to be filled
//! with the non-zero rule.
//!
//! Each subpath is flattened (in the path's own coordinates, so non-uniform
//! transformations give the correct elliptical pen), optionally cut into
//! dashes, and turned into a closed outline: the left offset of the
//! polyline, the end cap, the left offset of the reversed polyline, and the
//! start cap. Outer joins get the requested miter/round/bevel shape; inner
//! joins pass through the vertex itself, which keeps the outline correct
//! under non-zero filling without computing offset intersections.
const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");
const Point = geom.Point;

pub const Cap = enum { butt, round, square };
pub const Join = enum { miter, round, bevel };

pub const Style = struct {
    width: f64 = 1,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f64 = 10,
    dash: []const f64 = &.{},
    dash_phase: f64 = 0,
};

/// Upper bound on dashes per path; patterns finer than this draw solid.
const max_dashes = 200_000;

const Vertex = struct {
    p: Point,
    /// Interior point of a flattened curve: joined smoothly.
    smooth: bool = false,
};

pub const Stroker = struct {
    gpa: Allocator,
    out: *geom.Path,
    style: Style,
    half: f64,
    /// Flattening tolerance in path units.
    tol: f64,
    poly: std.ArrayList(Vertex) = .empty,
    rev: std.ArrayList(Vertex) = .empty,
    dashes_emitted: usize = 0,

    fn deinit(s: *Stroker) void {
        s.poly.deinit(s.gpa);
        s.rev.deinit(s.gpa);
    }

    fn pushPoint(s: *Stroker, q: Point, smooth: bool) Allocator.Error!void {
        const items = s.poly.items;
        if (items.len > 0 and samePoint(items[items.len - 1].p, q)) return;
        try s.poly.append(s.gpa, .{ .p = q, .smooth = smooth });
    }

    fn finishSubpath(s: *Stroker, closed_in: bool, first_dir: ?Point) Allocator.Error!void {
        var pts = s.poly.items;
        if (pts.len == 0) return;
        // A closed path whose last point repeats the first.
        if (closed_in and pts.len > 1 and samePoint(pts[pts.len - 1].p, pts[0].p)) pts = pts[0 .. pts.len - 1];
        if (pts.len < 2) {
            // Zero length: a dot, if the dash pattern is on there.
            if (s.style.dash.len > 0 and !s.dashStart().on) return;
            return s.emitPolyline(pts[0..1], false, first_dir);
        }
        pts[0].smooth = false;
        if (!closed_in) pts[pts.len - 1].smooth = false;
        if (closed_in and pts.len == 2) {
            // Closed there-and-back path: stroke it as open, with a join at
            // the far end.
            if (s.style.dash.len > 0) return s.dashPolyline(pts, true);
            var tmp: [3]Vertex = .{ pts[0], pts[1], pts[0] };
            tmp[1].smooth = false;
            return s.emitPolyline(&tmp, false, first_dir);
        }
        if (s.style.dash.len > 0) return s.dashPolyline(pts, closed_in);
        try s.emitPolyline(pts, closed_in, first_dir);
    }

    fn emitPolyline(s: *Stroker, pts: []const Vertex, closed: bool, dir_hint: ?Point) Allocator.Error!void {
        if (pts.len == 0) return;
        if (pts.len == 1 or (pts.len == 2 and samePoint(pts[0].p, pts[1].p))) {
            try s.dot(pts[0].p, dir_hint orelse .{ .x = 1, .y = 0 });
            return;
        }
        if (closed) {
            try s.side(pts, true);
            try s.reversed(pts);
            try s.side(s.rev.items, true);
            return;
        }
        // Left side forward, end cap, left side of the reversed polyline,
        // start cap.
        const n = pts.len;
        const first_dir = unit(sub(pts[1].p, pts[0].p));
        const last_dir = unit(sub(pts[n - 1].p, pts[n - 2].p));
        try s.side(pts, false);
        try s.cap(pts[n - 1].p, last_dir);
        try s.reversed(pts);
        try s.sideContinue(s.rev.items);
        try s.cap(pts[0].p, neg(first_dir));
        try s.out.close();
    }

    fn reversed(s: *Stroker, pts: []const Vertex) Allocator.Error!void {
        s.rev.clearRetainingCapacity();
        try s.rev.ensureTotalCapacity(s.gpa, pts.len);
        var i = pts.len;
        while (i > 0) {
            i -= 1;
            s.rev.appendAssumeCapacity(pts[i]);
        }
    }

    /// Left offset of an open or closed polyline. Open: starts a new
    /// subpath at the first offset point. Closed: a full closed contour.
    fn side(s: *Stroker, pts: []const Vertex, closed: bool) Allocator.Error!void {
        const n = pts.len;
        if (closed) {
            // Joins at every vertex, including the first.
            const d_last = unit(sub(pts[0].p, pts[n - 1].p));
            const d_first = unit(sub(pts[1].p, pts[0].p));
            const start = add(pts[0].p, s.normal(d_first));
            try s.out.moveTo(start.x, start.y);
            for (1..n) |i| {
                const din = unit(sub(pts[i].p, pts[i - 1].p));
                const dout = unit(sub(pts[(i + 1) % n].p, pts[i].p));
                try s.join(pts[i].p, din, dout, pts[i].smooth);
            }
            try s.join(pts[0].p, d_last, d_first, pts[0].smooth);
            try s.out.close();
            return;
        }
        const d0 = unit(sub(pts[1].p, pts[0].p));
        const start = add(pts[0].p, s.normal(d0));
        try s.out.moveTo(start.x, start.y);
        try s.sideBody(pts);
    }

    /// Like `side` for an open polyline, continuing the current subpath.
    fn sideContinue(s: *Stroker, pts: []const Vertex) Allocator.Error!void {
        const d0 = unit(sub(pts[1].p, pts[0].p));
        const start = add(pts[0].p, s.normal(d0));
        try s.out.lineTo(start.x, start.y);
        try s.sideBody(pts);
    }

    fn sideBody(s: *Stroker, pts: []const Vertex) Allocator.Error!void {
        const n = pts.len;
        for (1..n - 1) |i| {
            const din = unit(sub(pts[i].p, pts[i - 1].p));
            const dout = unit(sub(pts[i + 1].p, pts[i].p));
            try s.join(pts[i].p, din, dout, pts[i].smooth);
        }
        const dl = unit(sub(pts[n - 1].p, pts[n - 2].p));
        const end = add(pts[n - 1].p, s.normal(dl));
        try s.out.lineTo(end.x, end.y);
    }

    fn normal(s: *const Stroker, d: Point) Point {
        return .{ .x = -d.y * s.half, .y = d.x * s.half };
    }

    fn join(s: *Stroker, p: Point, din: Point, dout: Point, smooth: bool) Allocator.Error!void {
        const na = s.normal(din);
        const nb = s.normal(dout);
        const a = add(p, na);
        const b = add(p, nb);
        const cross = din.x * dout.y - din.y * dout.x;
        const dot_ = din.x * dout.x + din.y * dout.y;
        if (@abs(cross) < 1e-9 and dot_ > 0) {
            try s.out.lineTo(a.x, a.y);
            return;
        }
        if (cross > 0) {
            // Turning left: the left side is the inner side.
            try s.out.lineTo(a.x, a.y);
            try s.out.lineTo(p.x, p.y);
            try s.out.lineTo(b.x, b.y);
            return;
        }
        const kind: Join = if (smooth) .round else s.style.join;
        try s.out.lineTo(a.x, a.y);
        switch (kind) {
            .bevel => {},
            .round => try s.arc(p, na, std.math.atan2(cross, dot_)),
            .miter => {
                // Miter length ratio: 1 / sin(theta / 2), theta the angle
                // between the segments.
                const cos_theta = -dot_;
                const sin_half = @sqrt(@max(0, (1 - cos_theta) / 2));
                if (sin_half > 1e-9 and 1 / sin_half <= s.style.miter_limit) {
                    // Miter tip along the bisector of the normals.
                    const bis = unit(add(na, nb));
                    const len = s.half / @max(1e-9, @sqrt(@max(0, (1 + (na.x * nb.x + na.y * nb.y) / (s.half * s.half)) / 2)));
                    const tip = add(p, .{ .x = bis.x * len, .y = bis.y * len });
                    try s.out.lineTo(tip.x, tip.y);
                }
            },
        }
        try s.out.lineTo(b.x, b.y);
    }

    /// Arc around `c` starting at offset `from`, turning by `delta` radians.
    fn arc(s: *Stroker, c: Point, from: Point, delta: f64) Allocator.Error!void {
        const r = s.half;
        const ratio = std.math.clamp(1 - s.tol / @max(r, 1e-12), -1, 1);
        var step = 2 * std.math.acos(ratio);
        if (!(step > 0.01)) step = 0.01;
        const n_f = @ceil(@abs(delta) / step);
        const n: usize = @intFromFloat(std.math.clamp(n_f, 1, 256));
        const a0 = std.math.atan2(from.y, from.x);
        for (1..n) |i| {
            const t = a0 + delta * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
            try s.out.lineTo(c.x + r * @cos(t), c.y + r * @sin(t));
        }
    }

    /// Cap at `p` for a stroke arriving in direction `d`, from the left
    /// offset to the right offset.
    fn cap(s: *Stroker, p: Point, d: Point) Allocator.Error!void {
        const n = s.normal(d);
        switch (s.style.cap) {
            .butt => {
                try s.out.lineTo(p.x - n.x, p.y - n.y);
            },
            .square => {
                const e: Point = .{ .x = d.x * s.half, .y = d.y * s.half };
                try s.out.lineTo(p.x + n.x + e.x, p.y + n.y + e.y);
                try s.out.lineTo(p.x - n.x + e.x, p.y - n.y + e.y);
                try s.out.lineTo(p.x - n.x, p.y - n.y);
            },
            .round => {
                try s.arc(p, n, -std.math.pi);
                try s.out.lineTo(p.x - n.x, p.y - n.y);
            },
        }
    }

    /// A zero-length subpath: a dot for round caps, a square for square caps.
    fn dot(s: *Stroker, p: Point, d_in: Point) Allocator.Error!void {
        const d = unit(d_in);
        switch (s.style.cap) {
            .butt => {},
            .square => {
                const n = s.normal(d);
                const e: Point = .{ .x = d.x * s.half, .y = d.y * s.half };
                try s.out.moveTo(p.x + n.x - e.x, p.y + n.y - e.y);
                try s.out.lineTo(p.x - n.x - e.x, p.y - n.y - e.y);
                try s.out.lineTo(p.x - n.x + e.x, p.y - n.y + e.y);
                try s.out.lineTo(p.x + n.x + e.x, p.y + n.y + e.y);
                try s.out.close();
            },
            .round => {
                try s.out.moveTo(p.x + s.half, p.y);
                try s.arc(p, .{ .x = s.half, .y = 0 }, 2 * std.math.pi);
                try s.out.close();
            },
        }
    }

    // Dashing

    const DashState = struct {
        index: usize,
        remaining: f64,
        on: bool,
    };

    fn dashStart(s: *const Stroker) DashState {
        const d = s.style.dash;
        var total: f64 = 0;
        for (d) |v| total += v;
        var phase = s.style.dash_phase;
        if (total > 0) {
            phase = @mod(phase, if (d.len % 2 == 1) 2 * total else total);
        }
        var st: DashState = .{ .index = 0, .remaining = d[0], .on = true };
        while (phase > 0) {
            if (phase < st.remaining) {
                st.remaining -= phase;
                break;
            }
            phase -= st.remaining;
            st.index = (st.index + 1) % d.len;
            st.remaining = d[st.index];
            st.on = !st.on;
        }
        return st;
    }

    fn dashPolyline(s: *Stroker, pts: []const Vertex, closed: bool) Allocator.Error!void {
        var all: std.ArrayList(Vertex) = .empty;
        defer all.deinit(s.gpa);
        try all.appendSlice(s.gpa, pts);
        if (closed) try all.append(s.gpa, pts[0]);
        const v = all.items;
        var st = s.dashStart();
        var cur: std.ArrayList(Vertex) = .empty;
        defer cur.deinit(s.gpa);
        if (st.on) try cur.append(s.gpa, .{ .p = v[0].p });
        var last_dir: Point = .{ .x = 1, .y = 0 };
        for (1..v.len) |i| {
            const a = v[i - 1].p;
            const b = v[i].p;
            const seg = sub(b, a);
            const len = @sqrt(seg.x * seg.x + seg.y * seg.y);
            if (len == 0) continue;
            last_dir = .{ .x = seg.x / len, .y = seg.y / len };
            var pos: f64 = 0;
            while (len - pos >= st.remaining) {
                pos += st.remaining;
                const q: Point = .{ .x = a.x + last_dir.x * pos, .y = a.y + last_dir.y * pos };
                if (st.on) {
                    try cur.append(s.gpa, .{ .p = q });
                    try s.emitDash(cur.items, last_dir);
                    cur.clearRetainingCapacity();
                } else {
                    try cur.append(s.gpa, .{ .p = q });
                }
                st.on = !st.on;
                st.index = (st.index + 1) % s.style.dash.len;
                st.remaining = s.style.dash[st.index];
                if (s.dashes_emitted > max_dashes) return;
            }
            st.remaining -= len - pos;
            if (st.on) try cur.append(s.gpa, .{ .p = b, .smooth = v[i].smooth });
        }
        if (st.on and cur.items.len > 0) try s.emitDash(cur.items, last_dir);
    }

    fn emitDash(s: *Stroker, pts: []const Vertex, dir: Point) Allocator.Error!void {
        s.dashes_emitted += 1;
        // Drop repeated points so directions are well defined.
        var buf: std.ArrayList(Vertex) = .empty;
        defer buf.deinit(s.gpa);
        for (pts) |p| {
            if (buf.items.len > 0 and samePoint(buf.items[buf.items.len - 1].p, p.p)) continue;
            try buf.append(s.gpa, p);
        }
        if (buf.items.len > 0) buf.items[0].smooth = false;
        try s.emitPolyline(buf.items, false, dir);
    }
};

/// Append the stroke outline of `path` to `out` (fill it with non-zero).
/// `tolerance` is the flattening tolerance in path units.
pub fn stroke(gpa: Allocator, path: *const geom.Path, style_in: Style, tolerance: f64, out: *geom.Path) Allocator.Error!void {
    var style = style_in;
    if (!(style.width > 0) or !std.math.isFinite(style.width)) return;
    if (!(style.miter_limit >= 1)) style.miter_limit = 1;
    // A dash array that is empty, all zero or has negative entries is solid.
    var use_dash = style.dash.len > 0;
    var dash_total: f64 = 0;
    for (style.dash) |d| {
        if (!(d >= 0) or !std.math.isFinite(d)) use_dash = false;
        dash_total += d;
    }
    if (!(dash_total > 0)) use_dash = false;
    if (use_dash and !dashesFit(path, style.dash.len, dash_total, tolerance)) use_dash = false;
    if (!use_dash) style.dash = &.{};
    var s: Stroker = .{ .gpa = gpa, .out = out, .style = style, .half = style.width / 2, .tol = @max(tolerance, 1e-9) };
    defer s.deinit();

    const pts = path.points.items;
    var pi: usize = 0;
    var cur: Point = .{ .x = 0, .y = 0 };
    // Set by a move; cleared once the subpath has been stroked.
    var have = false;
    var first_dir: ?Point = null;
    for (path.verbs.items) |verb| {
        switch (verb) {
            .move => {
                if (have) try s.finishSubpath(false, first_dir);
                s.poly.clearRetainingCapacity();
                cur = pts[pi];
                pi += 1;
                try s.poly.append(gpa, .{ .p = cur });
                have = true;
                first_dir = null;
            },
            .line => {
                const q = pts[pi];
                pi += 1;
                if (first_dir == null and !samePoint(cur, q)) first_dir = sub(q, cur);
                try s.pushPoint(q, false);
                cur = q;
            },
            .quad, .cubic => {
                var c1: Point = undefined;
                var c2: Point = undefined;
                var e: Point = undefined;
                if (verb == .quad) {
                    const c = pts[pi];
                    e = pts[pi + 1];
                    c1 = .{ .x = cur.x + 2.0 / 3.0 * (c.x - cur.x), .y = cur.y + 2.0 / 3.0 * (c.y - cur.y) };
                    c2 = .{ .x = e.x + 2.0 / 3.0 * (c.x - e.x), .y = e.y + 2.0 / 3.0 * (c.y - e.y) };
                    pi += 2;
                } else {
                    c1 = pts[pi];
                    c2 = pts[pi + 1];
                    e = pts[pi + 2];
                    pi += 3;
                }
                if (first_dir == null) {
                    for ([_]Point{ c1, c2, e }) |q| if (!samePoint(cur, q)) {
                        first_dir = sub(q, cur);
                        break;
                    };
                }
                const n = geom.cubicSegments(cur, c1, c2, e, s.tol);
                const nf: f64 = @floatFromInt(n);
                for (1..n + 1) |i| {
                    const q = if (i == n) e else geom.cubicAt(cur, c1, c2, e, @as(f64, @floatFromInt(i)) / nf);
                    try s.pushPoint(q, i < n);
                }
                cur = e;
            },
            .close => {
                if (have) try s.finishSubpath(true, first_dir);
                have = false;
            },
        }
    }
    if (have) try s.finishSubpath(false, first_dir);
}

/// Whether dashing `path` is worth doing: a pattern shorter than half a
/// pixel (`tolerance` is a fifth of one) can't be seen as dashes, and one
/// that would need more than max_dashes along the path costs memory and
/// time out of proportion. Both are stroked solid. Curves are measured
/// along their control points, which is never shorter than the curve.
fn dashesFit(path: *const geom.Path, dash_len: usize, dash_total: f64, tolerance: f64) bool {
    if (dash_total < tolerance * 2.5) return false;
    const pts = path.points.items;
    var length: f64 = 0;
    var pi: usize = 0;
    var cur: Point = .{ .x = 0, .y = 0 };
    for (path.verbs.items) |verb| {
        const n = verb.pointCount();
        if (verb != .move) {
            for (pts[pi..][0..n]) |q| {
                const d = sub(q, cur);
                length += @sqrt(d.x * d.x + d.y * d.y);
                cur = q;
            }
        } else if (n > 0) cur = pts[pi];
        pi += n;
    }
    const dashes = length / dash_total * @as(f64, @floatFromInt(dash_len));
    return dashes <= max_dashes;
}

fn samePoint(a: Point, b: Point) bool {
    return @abs(a.x - b.x) < 1e-12 and @abs(a.y - b.y) < 1e-12;
}

fn sub(a: Point, b: Point) Point {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}

fn add(a: Point, b: Point) Point {
    return .{ .x = a.x + b.x, .y = a.y + b.y };
}

fn neg(a: Point) Point {
    return .{ .x = -a.x, .y = -a.y };
}

fn unit(a: Point) Point {
    const l = @sqrt(a.x * a.x + a.y * a.y);
    if (!(l > 0)) return .{ .x = 1, .y = 0 };
    return .{ .x = a.x / l, .y = a.y / l };
}

const testing = std.testing;
const raster = @import("raster.zig");

fn strokeCoverage(path: *const geom.Path, style: Style, w: usize, h: usize, px: []u8) !void {
    var out = geom.Path.init(testing.allocator);
    defer out.deinit();
    try stroke(testing.allocator, path, style, 0.05, &out);
    var r = raster.Rasterizer.init(testing.allocator);
    defer r.deinit();
    r.reset(.{ .x0 = 0, .y0 = 0, .x1 = @intCast(w), .y1 = @intCast(h) });
    try r.addPath(&out, .identity, 0.05);
    const Sink = struct {
        w: usize,
        px: []u8,
        pub fn row(sk: *@This(), y: i32, x0: i32, cov: []const u8) !void {
            for (cov, 0..) |c, i| {
                const x = x0 + @as(i32, @intCast(i));
                if (x >= 0 and x < sk.w) sk.px[@as(usize, @intCast(y)) * sk.w + @as(usize, @intCast(x))] = c;
            }
        }
    };
    @memset(px, 0);
    var sink: Sink = .{ .w = w, .px = px };
    try r.sweep(.nonzero, &sink);
}

fn totalArea(px: []const u8) f64 {
    var t: f64 = 0;
    for (px) |v| t += @as(f64, @floatFromInt(v)) / 255;
    return t;
}

test "stroke caps change the length" {
    var p = geom.Path.init(testing.allocator);
    defer p.deinit();
    try p.moveTo(10, 10);
    try p.lineTo(30, 10);
    var px: [40 * 20]u8 = undefined;
    try strokeCoverage(&p, .{ .width = 4, .cap = .butt }, 40, 20, &px);
    try testing.expectApproxEqAbs(@as(f64, 80), totalArea(&px), 0.5);
    try strokeCoverage(&p, .{ .width = 4, .cap = .square }, 40, 20, &px);
    try testing.expectApproxEqAbs(@as(f64, 96), totalArea(&px), 0.5);
    try strokeCoverage(&p, .{ .width = 4, .cap = .round }, 40, 20, &px);
    try testing.expectApproxEqAbs(@as(f64, 80 + std.math.pi * 4), totalArea(&px), 0.5);
}

test "stroke joins" {
    var p = geom.Path.init(testing.allocator);
    defer p.deinit();
    // Right angle: miter adds a full corner square, bevel half of it.
    try p.moveTo(10, 10);
    try p.lineTo(30, 10);
    try p.lineTo(30, 30);
    var px: [40 * 40]u8 = undefined;
    try strokeCoverage(&p, .{ .width = 4, .join = .miter }, 40, 40, &px);
    const miter = totalArea(&px);
    // Two 20x4 bars overlapping in a 2x2 square, plus the 2x2 outer corner.
    try testing.expectApproxEqAbs(@as(f64, 80 + 80 - 4 + 4), miter, 0.5);
    try strokeCoverage(&p, .{ .width = 4, .join = .bevel }, 40, 40, &px);
    try testing.expectApproxEqAbs(@as(f64, 156 + 2), totalArea(&px), 0.5);
    try strokeCoverage(&p, .{ .width = 4, .join = .round }, 40, 40, &px);
    try testing.expectApproxEqAbs(@as(f64, 156 + std.math.pi), totalArea(&px), 0.5);
    // Miter limit below sqrt(2) turns the right-angle miter into a bevel.
    try strokeCoverage(&p, .{ .width = 4, .join = .miter, .miter_limit = 1.3 }, 40, 40, &px);
    try testing.expectApproxEqAbs(@as(f64, 158), totalArea(&px), 0.5);
}

test "closed rectangle stroke is a ring" {
    var p = geom.Path.init(testing.allocator);
    defer p.deinit();
    try p.rect(10, 10, 20, 20);
    var px: [40 * 40]u8 = undefined;
    try strokeCoverage(&p, .{ .width = 2 }, 40, 40, &px);
    // Outer 22x22 minus inner 18x18.
    try testing.expectApproxEqAbs(@as(f64, 484 - 324), totalArea(&px), 0.5);
    try testing.expectEqual(@as(u8, 0), px[20 * 40 + 20]);
}

test "dashes and dots" {
    var p = geom.Path.init(testing.allocator);
    defer p.deinit();
    try p.moveTo(0, 10);
    try p.lineTo(40, 10);
    var px: [40 * 20]u8 = undefined;
    // 5 on, 5 off: half the length.
    try strokeCoverage(&p, .{ .width = 2, .dash = &.{ 5, 5 } }, 40, 20, &px);
    try testing.expectApproxEqAbs(@as(f64, 40), totalArea(&px), 0.5);
    // Phase shifts the pattern.
    try strokeCoverage(&p, .{ .width = 2, .dash = &.{ 5, 5 }, .dash_phase = 5 }, 40, 20, &px);
    try testing.expectEqual(@as(u8, 0), px[10 * 40 + 2]);
    try testing.expectEqual(@as(u8, 255), px[10 * 40 + 7]);
    // Zero-length dashes with round caps make dots: at 0 and 40 (half
    // visible), 10, 20 and 30.
    try strokeCoverage(&p, .{ .width = 4, .dash = &.{ 0, 10 }, .cap = .round }, 40, 20, &px);
    try testing.expectApproxEqAbs(@as(f64, 4 * std.math.pi * 4), totalArea(&px), 1.5);
}

test "zero-length subpath and degenerate input" {
    var p = geom.Path.init(testing.allocator);
    defer p.deinit();
    try p.moveTo(10, 10);
    try p.lineTo(10, 10);
    var px: [20 * 20]u8 = undefined;
    try strokeCoverage(&p, .{ .width = 4, .cap = .round }, 20, 20, &px);
    try testing.expectApproxEqAbs(@as(f64, 4 * std.math.pi), totalArea(&px), 0.5);
    try strokeCoverage(&p, .{ .width = 4, .cap = .butt }, 20, 20, &px);
    try testing.expectEqual(@as(f64, 0), totalArea(&px));
    p.clear();
    try p.moveTo(5, 5);
    try p.curveTo(15, 15, 5, 15, 15, 5);
    try p.lineTo(5, 5);
    try p.close();
    try strokeCoverage(&p, .{ .width = 1, .dash = &.{ 1e-9, 1e-9 } }, 20, 20, &px);
    try strokeCoverage(&p, .{ .width = std.math.nan(f64) }, 20, 20, &px);
}
