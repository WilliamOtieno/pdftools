//! Shadings (ISO 32000-1 §8.7.4.5): function-based (type 1), axial (2),
//! radial (3), and the mesh types 4-7, which are converted to Gouraud
//! triangles (patches are subdivided into a grid first).
//!
//! `colorAt` evaluates types 1-3 at a point in shading space; axial and
//! radial colours come from a lookup table over the parametric variable.
//! Mesh shadings expose `triangles`, painted by the interpreter. For
//! transparency groups that blend in another space than sRGB, `paramAt`,
//! `components` and `background_comps` give the colours in the shading's
//! own colour space.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("../document.zig");
const Document = document.Document;
const object = @import("../object.zig");
const Object = object.Object;
const Dict = object.Dict;
const geom = @import("geom.zig");
const color = @import("color.zig");
const function = @import("function.zig");

pub const Error = error{InvalidShading} || color.Error;

const lut_size = 1024;

pub const Rgb = [3]f32;

pub const Triangle = struct {
    p: [3]geom.Point,
    /// Where the vertices' colour values start in `Shading.comps`: three
    /// vertices of `Shading.vertexComponents()` values (see `vertex`).
    c: u32,
};

pub const Shading = struct {
    kind: enum { function, axial, radial, mesh },
    cs: *const color.ColorSpace,
    /// Rendering intent in effect when the shading was loaded.
    intent: color.Intent = .relative,
    func: ?*const function.Function = null,
    background: ?Rgb = null,
    /// /Background in the shading's colour space.
    background_comps: ?[color.max_components]f32 = null,
    bbox: ?geom.Rect = null,
    /// Axial: x0 y0 x1 y1; radial: x0 y0 r0 x1 y1 r1.
    coords: [6]f64 = @splat(0),
    t0: f64 = 0,
    t1: f64 = 1,
    extend: [2]bool = .{ false, false },
    lut: []Rgb = &.{},
    /// Function-based: domain [x0 x1 y0 y1] and matrix (domain -> shading space).
    domain4: [4]f64 = .{ 0, 1, 0, 1 },
    inv_matrix: geom.Matrix = .identity,
    triangles: []Triangle = &.{},
    /// Colour values of the triangles' vertices.
    comps: []f32 = &.{},

    /// Colour at a point in shading space, or null where the shading
    /// paints nothing.
    pub fn colorAt(sh: *const Shading, x: f64, y: f64) ?Rgb {
        switch (sh.kind) {
            .axial, .radial => return sh.lut[lutIndex(sh.paramAt(x, y) orelse return null)],
            .function => {
                var comps: [color.max_components]f32 = undefined;
                if (!sh.functionAt(x, y, &comps)) return null;
                return sh.cs.toRgbIntent(comps[0..sh.cs.n], sh.intent);
            },
            .mesh => return null,
        }
    }

    /// Axial and radial shadings: the parametric value (0..1 over the
    /// domain) at a point in shading space, or null where nothing is
    /// painted.
    pub fn paramAt(sh: *const Shading, x: f64, y: f64) ?f64 {
        switch (sh.kind) {
            .axial => {
                const c = sh.coords;
                const dx = c[2] - c[0];
                const dy = c[3] - c[1];
                const den = dx * dx + dy * dy;
                var s = if (den == 0) 0 else ((x - c[0]) * dx + (y - c[1]) * dy) / den;
                if (s < 0) {
                    if (!sh.extend[0]) return null;
                    s = 0;
                } else if (s > 1) {
                    if (!sh.extend[1]) return null;
                    s = 1;
                }
                return s;
            },
            .radial => return radialParam(sh.coords, sh.extend, x, y),
            else => return null,
        }
    }

    /// Function-based shadings: the colour components at a point in
    /// shading space; false outside the domain.
    pub fn functionAt(sh: *const Shading, x: f64, y: f64, comps: *[color.max_components]f32) bool {
        const p = sh.inv_matrix.apply(x, y);
        const d = sh.domain4;
        if (p.x < @min(d[0], d[1]) or p.x > @max(d[0], d[1]) or p.y < @min(d[2], d[3]) or p.y > @max(d[2], d[3])) return false;
        const f = sh.func orelse return false;
        var out: [color.max_components]f64 = @splat(0);
        f.eval(&.{ p.x, p.y }, out[0..@max(1, f.n_out)]);
        for (0..sh.cs.n) |k| comps[k] = @floatCast(out[k]);
        return true;
    }

    /// Index into a lookup table of `lut_entries` colours for a parametric
    /// value from `paramAt`.
    pub fn lutIndex(s: f64) usize {
        return @intFromFloat(std.math.clamp(s * (lut_size - 1) + 0.5, 0, lut_size - 1));
    }

    pub const lut_entries = lut_size;

    /// The colour components for parametric input `in` (axial and radial:
    /// t over the domain for the table index `i`; meshes: the vertex
    /// values), applying the function if there is one.
    pub fn components(sh: *const Shading, in: []const f32, out: *[color.max_components]f32) void {
        if (sh.func) |f| {
            var res: [color.max_components]f64 = @splat(0);
            const fin: [2]f64 = .{ in[0], if (in.len > 1) in[1] else 0 };
            f.eval(fin[0..@min(in.len, 2)], res[0..@max(1, f.n_out)]);
            for (0..sh.cs.n) |k| out[k] = @floatCast(res[k]);
            return;
        }
        for (0..sh.cs.n) |k| out[k] = if (k < in.len) in[k] else 0;
    }

    /// The parametric variable t for lookup table entry `i`.
    pub fn lutParam(sh: *const Shading, i: usize) f32 {
        const s = @as(f64, @floatFromInt(i)) / (lut_size - 1);
        return @floatCast(sh.t0 + s * (sh.t1 - sh.t0));
    }

    /// Colour of mesh vertex components (applies the function if any).
    pub fn vertexColor(sh: *const Shading, c: []const f32) Rgb {
        if (sh.func) |f| {
            var out: [color.max_components]f64 = @splat(0);
            f.eval(&.{c[0]}, out[0..@max(1, f.n_out)]);
            var comps: [color.max_components]f32 = undefined;
            for (0..sh.cs.n) |k| comps[k] = @floatCast(out[k]);
            return sh.cs.toRgbIntent(comps[0..sh.cs.n], sh.intent);
        }
        return sh.cs.toRgbIntent(c[0..sh.cs.n], sh.intent);
    }

    /// Number of colour values stored per mesh vertex.
    pub fn vertexComponents(sh: *const Shading) usize {
        return if (sh.func != null) 1 else sh.cs.n;
    }

    /// The colour components of vertex `k` of a mesh triangle (or the
    /// parametric value when the shading has a /Function).
    pub fn vertex(sh: *const Shading, t: *const Triangle, k: usize) []const f32 {
        const n = sh.vertexComponents();
        return sh.comps[t.c + k * n ..][0..n];
    }

    /// Memory one mesh triangle takes.
    pub fn triangleBytes(sh: *const Shading) usize {
        return @sizeOf(Triangle) + 3 * sh.vertexComponents() * @sizeOf(f32);
    }
};

/// Parametric value s in [0, 1] (extended) of the radial shading at (x, y):
/// the largest s whose circle passes through the point with r(s) >= 0.
fn radialParam(c: [6]f64, extend: [2]bool, x: f64, y: f64) ?f64 {
    const cdx = c[3] - c[0];
    const cdy = c[4] - c[1];
    const dr = c[5] - c[2];
    const pdx = x - c[0];
    const pdy = y - c[1];
    const a = cdx * cdx + cdy * cdy - dr * dr;
    const b = pdx * cdx + pdy * cdy + c[2] * dr;
    const cc = pdx * pdx + pdy * pdy - c[2] * c[2];
    var cands: [2]f64 = undefined;
    var n: usize = 0;
    if (@abs(a) < 1e-12) {
        if (b == 0) return null;
        cands[0] = cc / (2 * b);
        n = 1;
    } else {
        const disc = b * b - a * cc;
        if (disc < 0) return null;
        const sq = @sqrt(disc);
        const t1 = (b + sq) / a;
        const t2 = (b - sq) / a;
        cands[0] = @max(t1, t2);
        cands[1] = @min(t1, t2);
        n = 2;
    }
    for (cands[0..n]) |t| {
        if (c[2] + t * dr < 0) continue;
        if (t > 1) {
            if (extend[1]) return 1;
            continue;
        }
        if (t < 0) {
            if (extend[0]) return 0;
            continue;
        }
        return t;
    }
    return null;
}

fn nums(doc: *Document, d: *const Dict, key: []const u8, out: []f64) Error!bool {
    const arr = (try doc.getArray(d, key)) orelse return false;
    if (arr.items.len < out.len) return false;
    for (out, 0..) |*o, i| o.* = (try doc.resolve(arr.items[i])).asNumber() orelse return false;
    return true;
}

/// Load a shading dictionary or stream; colours are converted with the
/// rendering intent `intent`. Mesh triangles take at most `mesh_bytes`
/// bytes (when given), which is reduced by what they take: the rest of the
/// mesh is left out.
pub fn load(ctx: color.Ctx, o: Object, resources: ?*const Dict, intent: color.Intent, mesh_bytes: ?*usize) Error!*Shading {
    const doc = ctx.doc;
    const arena = ctx.arena;
    const v = try doc.resolve(o);
    const d = v.asDict() orelse return error.InvalidShading;
    const stype = (try doc.getInt(d, "ShadingType")) orelse return error.InvalidShading;
    const cs_obj = d.get("ColorSpace") orelse return error.InvalidShading;
    const cs = try color.loadCtx(ctx, cs_obj, resources);
    if (cs.family == .pattern or cs.n == 0) return error.InvalidShading;
    const sh = try arena.create(Shading);
    sh.* = .{ .kind = .axial, .cs = cs, .intent = intent };
    if (d.get("Function")) |fo| {
        sh.func = function.loadCached(doc, arena, fo, ctx.funcs) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidShading,
        };
    }
    var bg: [color.max_components]f64 = undefined;
    if (cs.n <= color.max_components and try nums(doc, d, "Background", bg[0..cs.n])) {
        var comps: [color.max_components]f32 = undefined;
        for (0..cs.n) |k| comps[k] = @floatCast(bg[k]);
        sh.background = cs.toRgbIntent(comps[0..cs.n], intent);
        sh.background_comps = comps;
    }
    var bb: [4]f64 = undefined;
    if (try nums(doc, d, "BBox", &bb)) sh.bbox = .{ .x0 = @min(bb[0], bb[2]), .y0 = @min(bb[1], bb[3]), .x1 = @max(bb[0], bb[2]), .y1 = @max(bb[1], bb[3]) };

    switch (stype) {
        1 => {
            sh.kind = .function;
            if (sh.func == null) return error.InvalidShading;
            _ = try nums(doc, d, "Domain", &sh.domain4);
            var m: [6]f64 = .{ 1, 0, 0, 1, 0, 0 };
            _ = try nums(doc, d, "Matrix", &m);
            sh.inv_matrix = geom.Matrix.fromArray(m).invert() orelse return error.InvalidShading;
        },
        2, 3 => {
            sh.kind = if (stype == 2) .axial else .radial;
            const nc: usize = if (stype == 2) 4 else 6;
            if (!try nums(doc, d, "Coords", sh.coords[0..nc])) return error.InvalidShading;
            var dom: [2]f64 = .{ 0, 1 };
            _ = try nums(doc, d, "Domain", &dom);
            sh.t0 = dom[0];
            sh.t1 = dom[1];
            if (try doc.getArray(d, "Extend")) |ext| {
                if (ext.items.len >= 2) {
                    sh.extend = .{ (try doc.resolve(ext.items[0])).asBool() orelse false, (try doc.resolve(ext.items[1])).asBool() orelse false };
                }
            }
            if (stype == 3 and (sh.coords[2] < 0 or sh.coords[5] < 0)) return error.InvalidShading;
            sh.lut = try arena.alloc(Rgb, lut_size);
            for (sh.lut, 0..) |*c, i| {
                const s = @as(f64, @floatFromInt(i)) / (lut_size - 1);
                const t = sh.t0 + s * (sh.t1 - sh.t0);
                c.* = evalColor(sh, &.{t});
            }
        },
        4, 5, 6, 7 => {
            sh.kind = .mesh;
            const s = v.asStream() orelse return error.InvalidShading;
            const data = doc.decodeStream(s) catch return error.InvalidShading;
            var mesh: Mesh = .{ .gpa = doc.gpa, .sh = sh, .bytes_left = if (mesh_bytes) |b| b.* else std.math.maxInt(usize) };
            defer mesh.deinit();
            try loadMesh(doc, arena, &mesh, d, @intCast(stype), data);
            if (mesh_bytes) |b| b.* = mesh.bytes_left;
            sh.triangles = try arena.dupe(Triangle, mesh.tris.items);
            sh.comps = try arena.dupe(f32, mesh.comps.items);
        },
        else => return error.InvalidShading,
    }
    return sh;
}

fn evalColor(sh: *const Shading, in: []const f64) Rgb {
    var comps: [color.max_components]f32 = @splat(0);
    if (sh.func) |f| {
        var out: [color.max_components]f64 = @splat(0);
        f.eval(in, out[0..@max(1, f.n_out)]);
        for (0..sh.cs.n) |k| comps[k] = @floatCast(out[k]);
    }
    return sh.cs.toRgbIntent(comps[0..sh.cs.n], sh.intent);
}

// Mesh shadings

const BitReader = struct {
    data: []const u8,
    bit: usize = 0,

    fn read(r: *BitReader, n: u32) ?u64 {
        if (n == 0) return 0;
        if (r.bit + n > r.data.len * 8) return null;
        var v: u64 = 0;
        var left = n;
        while (left > 0) {
            const byte = r.data[r.bit / 8];
            const off: u32 = @intCast(r.bit % 8);
            const avail = 8 - off;
            const take = @min(avail, left);
            const bits = (@as(u32, byte) >> @intCast(avail - take)) & ((@as(u32, 1) << @intCast(take)) - 1);
            v = (v << @intCast(take)) | bits;
            left -= take;
            r.bit += take;
        }
        return v;
    }

    fn alignByte(r: *BitReader) void {
        r.bit = (r.bit + 7) / 8 * 8;
    }
};

const MeshParams = struct {
    bpcoord: u32,
    bpcomp: u32,
    bpflag: u32,
    decode: []f64,
    ncomp: usize,

    fn readCoord(m: *const MeshParams, r: *BitReader, axis: usize) ?f64 {
        const raw = r.read(m.bpcoord) orelse return null;
        return scale(raw, m.bpcoord, m.decode[2 * axis], m.decode[2 * axis + 1]);
    }

    fn readColor(m: *const MeshParams, r: *BitReader, out: *[color.max_components]f32) ?void {
        for (0..m.ncomp) |k| {
            const raw = r.read(m.bpcomp) orelse return null;
            const lo = if (4 + 2 * k + 1 < m.decode.len) m.decode[4 + 2 * k] else 0;
            const hi = if (4 + 2 * k + 1 < m.decode.len) m.decode[4 + 2 * k + 1] else 1;
            out[k] = @floatCast(scale(raw, m.bpcomp, lo, hi));
        }
    }

    fn scale(raw: u64, bits: u32, lo: f64, hi: f64) f64 {
        const maxv: f64 = @floatFromInt((@as(u64, 1) << @intCast(@min(bits, 63))) - 1);
        return lo + @as(f64, @floatFromInt(raw)) * (hi - lo) / maxv;
    }
};

const max_triangles = 1 << 20;

const Vertex = struct {
    p: geom.Point,
    c: [color.max_components]f32,
};

/// Triangles being read, and their vertex colours (copied to the arena
/// once complete: growing them there would leave copies behind).
const Mesh = struct {
    gpa: Allocator,
    sh: *const Shading,
    tris: std.ArrayList(Triangle) = .empty,
    comps: std.ArrayList(f32) = .empty,
    bytes_left: usize,

    fn deinit(m: *Mesh) void {
        m.tris.deinit(m.gpa);
        m.comps.deinit(m.gpa);
    }

    /// Add a triangle; false once the mesh is full (max_triangles or the
    /// memory allowed).
    fn add(m: *Mesh, v: [3]Vertex) Allocator.Error!bool {
        const cost = m.sh.triangleBytes();
        if (m.tris.items.len >= max_triangles or m.bytes_left < cost) return false;
        m.bytes_left -= cost;
        const n = m.sh.vertexComponents();
        try m.tris.append(m.gpa, .{ .p = .{ v[0].p, v[1].p, v[2].p }, .c = @intCast(m.comps.items.len) });
        for (v) |vx| try m.comps.appendSlice(m.gpa, vx.c[0..n]);
        return true;
    }

    fn full(m: *const Mesh) bool {
        return m.tris.items.len >= max_triangles or m.bytes_left < m.sh.triangleBytes();
    }
};

fn loadMesh(doc: *Document, arena: Allocator, mesh: *Mesh, d: *const Dict, stype: u32, data: []const u8) Error!void {
    const ncomp = mesh.sh.vertexComponents();
    const bpcoord: u32 = @intCast(std.math.clamp((try doc.getInt(d, "BitsPerCoordinate")) orelse 0, 0, 32));
    const bpcomp: u32 = @intCast(std.math.clamp((try doc.getInt(d, "BitsPerComponent")) orelse 0, 0, 16));
    const bpflag: u32 = @intCast(std.math.clamp((try doc.getInt(d, "BitsPerFlag")) orelse 8, 0, 8));
    if (bpcoord == 0 or bpcomp == 0) return error.InvalidShading;
    const dec_arr = (try doc.getArray(d, "Decode")) orelse return error.InvalidShading;
    const decode = try arena.alloc(f64, dec_arr.items.len);
    for (dec_arr.items, 0..) |it, i| decode[i] = (try doc.resolve(it)).asNumber() orelse 0;
    if (decode.len < 4 + 2 * ncomp) return error.InvalidShading;
    const mp: MeshParams = .{ .bpcoord = bpcoord, .bpcomp = bpcomp, .bpflag = bpflag, .decode = decode, .ncomp = ncomp };
    var r: BitReader = .{ .data = data };
    switch (stype) {
        4 => {
            var verts: [3]Vertex = undefined;
            var have: usize = 0;
            while (!mesh.full()) {
                const flag = r.read(bpflag) orelse break;
                var vx: Vertex = undefined;
                vx.p.x = mp.readCoord(&r, 0) orelse break;
                vx.p.y = mp.readCoord(&r, 1) orelse break;
                mp.readColor(&r, &vx.c) orelse break;
                r.alignByte();
                if (have == 3 and flag != 0) {
                    // Continue a strip (flag 1: vb vc new) or fan (flag 2: va vc new).
                    verts = if (flag == 1) .{ verts[1], verts[2], vx } else .{ verts[0], verts[2], vx };
                    _ = try mesh.add(verts);
                    continue;
                }
                if (have == 3) have = 0;
                verts[have] = vx;
                have += 1;
                if (have == 3) _ = try mesh.add(verts);
            }
        },
        5 => {
            const per_row_i = (try doc.getInt(d, "VerticesPerRow")) orelse return error.InvalidShading;
            if (per_row_i < 2 or per_row_i > 1 << 16) return error.InvalidShading;
            const per_row: usize = @intCast(per_row_i);
            var prev: std.ArrayList(Vertex) = .empty;
            var cur: std.ArrayList(Vertex) = .empty;
            outer: while (!mesh.full()) {
                cur.clearRetainingCapacity();
                for (0..per_row) |_| {
                    var vx: Vertex = undefined;
                    vx.p.x = mp.readCoord(&r, 0) orelse break :outer;
                    vx.p.y = mp.readCoord(&r, 1) orelse break :outer;
                    mp.readColor(&r, &vx.c) orelse break :outer;
                    try cur.append(arena, vx);
                }
                if (prev.items.len == per_row) {
                    for (0..per_row - 1) |i| {
                        if (!try mesh.add(.{ prev.items[i], prev.items[i + 1], cur.items[i] })) break :outer;
                        if (!try mesh.add(.{ prev.items[i + 1], cur.items[i + 1], cur.items[i] })) break :outer;
                    }
                }
                std.mem.swap(std.ArrayList(Vertex), &prev, &cur);
            }
        },
        6, 7 => {
            const npts: usize = if (stype == 6) 12 else 16;
            var prev_pts: [16]geom.Point = undefined;
            var prev_cols: [4][color.max_components]f32 = undefined;
            var have_prev = false;
            while (!mesh.full()) {
                const flag = r.read(bpflag) orelse break;
                var pts: [16]geom.Point = undefined;
                var cols: [4][color.max_components]f32 = undefined;
                const new_pts: usize = if (flag == 0) npts else npts - 4;
                const new_cols: usize = if (flag == 0) 4 else 2;
                var buf: [16]geom.Point = undefined;
                var ok = true;
                for (0..new_pts) |i| {
                    buf[i].x = mp.readCoord(&r, 0) orelse {
                        ok = false;
                        break;
                    };
                    buf[i].y = mp.readCoord(&r, 1) orelse {
                        ok = false;
                        break;
                    };
                }
                if (!ok) break;
                var cbuf: [4][color.max_components]f32 = undefined;
                for (0..new_cols) |i| mp.readColor(&r, &cbuf[i]) orelse {
                    ok = false;
                    break;
                };
                if (!ok) break;
                r.alignByte();
                // Boundary points in order around the patch: p00 p01 p02 p03
                // p13 p23 p33 p32 p31 p30 p20 p10 (12 points); type 7 adds
                // the 4 interior points.
                if (flag == 0) {
                    @memcpy(pts[0..new_pts], buf[0..new_pts]);
                    cols = cbuf;
                } else {
                    if (!have_prev) break;
                    // Shared edge from the previous patch (its side `flag`).
                    const edge: [4]usize = switch (flag) {
                        1 => .{ 3, 4, 5, 6 },
                        2 => .{ 6, 7, 8, 9 },
                        else => .{ 9, 10, 11, 0 },
                    };
                    const cedge: [2]usize = switch (flag) {
                        1 => .{ 1, 2 },
                        2 => .{ 2, 3 },
                        else => .{ 3, 0 },
                    };
                    for (0..4) |i| pts[i] = prev_pts[edge[i]];
                    @memcpy(pts[4 .. 4 + new_pts], buf[0..new_pts]);
                    cols[0] = prev_cols[cedge[0]];
                    cols[1] = prev_cols[cedge[1]];
                    cols[2] = cbuf[0];
                    cols[3] = cbuf[1];
                }
                prev_pts = pts;
                prev_cols = cols;
                have_prev = true;
                try patchTriangles(mesh, pts, cols, stype == 7, ncomp);
            }
        },
        else => {},
    }
}

/// Subdivide a Coons (12 points) or tensor (16 points) patch into a grid
/// of triangles. Colours are bilinear over the corners c00, c03, c33, c30.
fn patchTriangles(mesh: *Mesh, pts: [16]geom.Point, cols: [4][color.max_components]f32, tensor: bool, ncomp: usize) Error!void {
    // Control net P[i][j], i along u (0..3), j along v.
    var p: [4][4]geom.Point = undefined;
    p[0][0] = pts[0];
    p[0][1] = pts[1];
    p[0][2] = pts[2];
    p[0][3] = pts[3];
    p[1][3] = pts[4];
    p[2][3] = pts[5];
    p[3][3] = pts[6];
    p[3][2] = pts[7];
    p[3][1] = pts[8];
    p[3][0] = pts[9];
    p[2][0] = pts[10];
    p[1][0] = pts[11];
    if (tensor) {
        p[1][1] = pts[12];
        p[1][2] = pts[13];
        p[2][2] = pts[14];
        p[2][1] = pts[15];
    } else {
        // Coons: interior points from the boundary (tensor equivalent).
        const f = struct {
            fn inner(a: [4][4]geom.Point, i: usize, j: usize) geom.Point {
                const ii = if (i == 1) @as(usize, 0) else 3;
                const jj = if (j == 1) @as(usize, 0) else 3;
                // -4 P[ii][jj] + 6 (P[i][jj] + P[ii][j]) - 2 (P[i][3-jj] + P[3-ii][j]) + 3 (P[3-ii][jj] + P[ii][3-jj]) - P[3-ii][3-jj], / 9
                const x = (-4 * a[ii][jj].x + 6 * (a[i][jj].x + a[ii][j].x) - 2 * (a[i][3 - jj].x + a[3 - ii][j].x) + 3 * (a[3 - ii][jj].x + a[ii][3 - jj].x) - a[3 - ii][3 - jj].x) / 9;
                const y = (-4 * a[ii][jj].y + 6 * (a[i][jj].y + a[ii][j].y) - 2 * (a[i][3 - jj].y + a[3 - ii][j].y) + 3 * (a[3 - ii][jj].y + a[ii][3 - jj].y) - a[3 - ii][3 - jj].y) / 9;
                return .{ .x = x, .y = y };
            }
        };
        p[1][1] = f.inner(p, 1, 1);
        p[1][2] = f.inner(p, 1, 2);
        p[2][1] = f.inner(p, 2, 1);
        p[2][2] = f.inner(p, 2, 2);
    }
    const n = 12;
    var grid: [n + 1][n + 1]Vertex = undefined;
    for (0..n + 1) |ui| {
        const u = @as(f64, @floatFromInt(ui)) / n;
        const bu = bern(u);
        for (0..n + 1) |vi| {
            const v = @as(f64, @floatFromInt(vi)) / n;
            const bv = bern(v);
            var x: f64 = 0;
            var y: f64 = 0;
            for (0..4) |i| for (0..4) |j| {
                x += bu[i] * bv[j] * p[i][j].x;
                y += bu[i] * bv[j] * p[i][j].y;
            };
            var c: [color.max_components]f32 = undefined;
            const uf: f32 = @floatCast(u);
            const vf: f32 = @floatCast(v);
            // Corners: c00 = cols[0] (p00), c03 = cols[1] (p03), c33 = cols[2], c30 = cols[3].
            for (0..ncomp) |k| {
                c[k] = (1 - uf) * (1 - vf) * cols[0][k] + (1 - uf) * vf * cols[1][k] + uf * vf * cols[2][k] + uf * (1 - vf) * cols[3][k];
            }
            grid[ui][vi] = .{ .p = .{ .x = x, .y = y }, .c = c };
        }
    }
    for (0..n) |ui| for (0..n) |vi| {
        if (!try mesh.add(.{ grid[ui][vi], grid[ui + 1][vi], grid[ui][vi + 1] })) return;
        if (!try mesh.add(.{ grid[ui + 1][vi], grid[ui + 1][vi + 1], grid[ui][vi + 1] })) return;
    };
}

fn bern(t: f64) [4]f64 {
    const mt = 1 - t;
    return .{ mt * mt * mt, 3 * t * mt * mt, 3 * t * t * mt, t * t * t };
}

test "radial parameter" {
    const t = std.testing;
    // Concentric circles r 0 -> 10.
    const c = [6]f64{ 0, 0, 0, 0, 0, 10 };
    try t.expectApproxEqAbs(@as(f64, 0.5), radialParam(c, .{ false, false }, 5, 0).?, 1e-9);
    try t.expect(radialParam(c, .{ false, false }, 20, 0) == null);
    try t.expectEqual(@as(f64, 1), radialParam(c, .{ false, true }, 20, 0).?);
    // Two-circle: from (0,0,r=1) to (10,0,r=1): a cylinder.
    const c2 = [6]f64{ 0, 0, 1, 10, 0, 1 };
    // Circles of radius 1 centred at (10s, 0): the largest s covering the point.
    try t.expectApproxEqAbs(0.5 + @sqrt(0.75) / 10.0, radialParam(c2, .{ false, false }, 5, 0.5).?, 1e-9);
    try t.expect(radialParam(c2, .{ false, false }, 5, 3) == null);
}

test "mesh triangles take the memory they are given at most" {
    const gpa = std.testing.allocator;
    // A free-form mesh: a triangle, then strip vertices (4 bytes each).
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    try data.appendSlice(gpa, &.{ 0, 0, 0, 0, 0, 255, 0, 128, 0, 0, 255, 255 });
    for (0..10_000) |_| try data.appendSlice(gpa, &.{ 1, 255, 255, 0 });
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "%PDF-1.7\n");
    const off1 = buf.items.len;
    try buf.appendSlice(gpa, "1 0 obj\n<</Type/Catalog/Pages 2 0 R>>\nendobj\n");
    const off2 = buf.items.len;
    try buf.appendSlice(gpa, "2 0 obj\n<</Type/Pages/Kids[]/Count 0>>\nendobj\n");
    const off3 = buf.items.len;
    try buf.print(gpa, "3 0 obj\n<</ShadingType 4/ColorSpace/DeviceGray/BitsPerCoordinate 8/BitsPerComponent 8/BitsPerFlag 8/Decode[0 200 0 200 0 1]/Length {d}>>\nstream\n", .{data.items.len});
    try buf.appendSlice(gpa, data.items);
    try buf.appendSlice(gpa, "\nendstream\nendobj\n");
    const xref = buf.items.len;
    try buf.print(gpa, "xref\n0 4\n0000000000 65535 f \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \ntrailer\n<</Size 4/Root 1 0 R>>\nstartxref\n{d}\n%%EOF\n", .{ off1, off2, off3, xref });
    const doc = try Document.open(gpa, buf.items, .{});
    defer doc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ctx: color.Ctx = .{ .doc = doc, .arena = arena.allocator() };
    const all = try load(ctx, .{ .ref = .{ .num = 3 } }, null, .relative, null);
    try std.testing.expectEqual(@as(usize, 10_001), all.triangles.len);
    // One colour value per vertex is kept, not max_components of them.
    try std.testing.expectEqual(@as(usize, 3 * 10_001), all.comps.len);
    try std.testing.expectEqual(@as(f32, 1), all.vertex(&all.triangles[0], 2)[0]);
    var left: usize = 100 * all.triangleBytes() + 5;
    const some = try load(ctx, .{ .ref = .{ .num = 3 } }, null, .relative, &left);
    try std.testing.expectEqual(@as(usize, 100), some.triangles.len);
    try std.testing.expectEqual(@as(usize, 5), left);
}
