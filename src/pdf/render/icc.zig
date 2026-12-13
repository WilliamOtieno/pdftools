//! ICC colour profiles (ICC.1:2010, versions 2 and 4): parsing and the
//! input direction, device colour -> profile connection space (PCS) ->
//! sRGB, for ICCBased colour spaces, Default* spaces and output intents.
//!
//! Profiles come from PDF files and are untrusted. Every offset, size,
//! count and grid dimension is checked; a tag that doesn't fit in the
//! profile is ignored (as Little CMS does), and a profile without a usable
//! transform is refused, so that the caller falls back to the /Alternate
//! space. Tag data is read where it lies (CLUTs and curve tables are not
//! copied), so memory stays bounded by the size of the profile.
//!
//! Supported: matrix/TRC RGB and gray TRC profiles (curv identity, gamma
//! and table; para types 0-4); lut8, lut16 and lutAtoB transforms with 1 to
//! 15 input channels; PCS XYZ and Lab; the four rendering intents with the
//! usual tag fallbacks; black point compensation and absolute colorimetric
//! scaling. The details follow Little CMS, which Ghostscript and poppler
//! use, so that pages look the same in all three: linear, bilinear and
//! tetrahedral interpolation for 1, 2 and 3 inputs and linear interpolation
//! between lower-dimensional ones above that, the lut16 Lab encoding of
//! version 2, the parametric curve edge cases, and the black point
//! detection (including the round trip through the B2A0 table of printer
//! profiles). Not supported: multiProcessElement (D2Bx) tags, which lcms
//! prefers when present (the A2Bx tags are used instead), device links,
//! abstract and named colour profiles.
//!
//! `Transform.eval` converts one colour exactly; `buildTable` precomputes a
//! table for images (per-channel curves and a matrix for matrix/TRC
//! profiles, otherwise a grid: 1024 points for gray, 33^3 for three
//! channels, 17^4 for four); profiles with more channels are converted per
//! pixel.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Intent = enum(u2) {
    perceptual = 0,
    relative = 1,
    saturation = 2,
    absolute = 3,

    /// A PDF rendering intent name (ISO 32000-2 8.6.5.8); unknown names
    /// mean RelativeColorimetric.
    pub fn fromName(n: []const u8) Intent {
        const eql = std.mem.eql;
        if (eql(u8, n, "Perceptual")) return .perceptual;
        if (eql(u8, n, "Saturation")) return .saturation;
        if (eql(u8, n, "AbsoluteColorimetric")) return .absolute;
        return .relative;
    }
};

pub const Error = error{ InvalidProfile, UnsupportedProfile } || Allocator.Error;

pub const max_channels = 15;
/// lcms refuses profiles with more tags than this.
const max_tags = 100;
/// Grid points of the largest CLUT accepted (the data must also fit in its
/// tag): 33^4 CMYK tables are the largest in common use.
const max_clut_points = 1 << 24;

// Colour science constants.

/// The PCS illuminant.
pub const d50: [3]f64 = .{ 0.9642, 1.0, 0.8249 };
/// The black point lcms assigns to version 4 perceptual tables.
const perceptual_black: [3]f64 = .{ 0.00336, 0.0034731, 0.00287 };

const Mat3 = [9]f64;

fn mulMat(a: Mat3, b: Mat3) Mat3 {
    var r: Mat3 = undefined;
    for (0..3) |i| for (0..3) |j| {
        r[3 * i + j] = a[3 * i] * b[j] + a[3 * i + 1] * b[3 + j] + a[3 * i + 2] * b[6 + j];
    };
    return r;
}

fn mulVec(m: Mat3, v: [3]f64) [3]f64 {
    return .{
        m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
        m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
        m[6] * v[0] + m[7] * v[1] + m[8] * v[2],
    };
}

fn invert(m: Mat3) ?Mat3 {
    const det = m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6]);
    if (!(@abs(det) > 1e-12) or !std.math.isFinite(det)) return null;
    return .{
        (m[4] * m[8] - m[5] * m[7]) / det,  -(m[1] * m[8] - m[2] * m[7]) / det, (m[1] * m[5] - m[2] * m[4]) / det,
        -(m[3] * m[8] - m[5] * m[6]) / det, (m[0] * m[8] - m[2] * m[6]) / det,  -(m[0] * m[5] - m[2] * m[3]) / det,
        (m[3] * m[7] - m[4] * m[6]) / det,  -(m[0] * m[7] - m[1] * m[6]) / det, (m[0] * m[4] - m[1] * m[3]) / det,
    };
}

/// Linear RGB -> XYZ for the primaries and white point (chromaticities),
/// adapted to D50 with the Bradford transform, as lcms builds its sRGB
/// profile.
fn rgbToPcs(comptime prim: [3][2]f64, comptime white: [2]f64) Mat3 {
    @setEvalBranchQuota(10000);
    const p: Mat3 = .{
        prim[0][0],                  prim[1][0],                  prim[2][0],
        prim[0][1],                  prim[1][1],                  prim[2][1],
        1 - prim[0][0] - prim[0][1], 1 - prim[1][0] - prim[1][1], 1 - prim[2][0] - prim[2][1],
    };
    const w: [3]f64 = .{ white[0] / white[1], 1, (1 - white[0] - white[1]) / white[1] };
    const coef = mulVec(invert(p).?, w);
    var m = p;
    for (0..3) |i| for (0..3) |j| {
        m[3 * i + j] *= coef[j];
    };
    return mulMat(bradford(w, d50), m);
}

/// Bradford chromatic adaptation from white `src` to white `dst` (XYZ).
pub fn bradford(src: [3]f64, dst: [3]f64) Mat3 {
    @setEvalBranchQuota(10000);
    const b: Mat3 = .{ 0.8951, 0.2664, -0.1614, -0.7502, 1.7135, 0.0367, 0.0389, -0.0685, 1.0296 };
    const s = mulVec(b, src);
    const d = mulVec(b, dst);
    const scale: Mat3 = .{ d[0] / s[0], 0, 0, 0, d[1] / s[1], 0, 0, 0, d[2] / s[2] };
    return mulMat(invert(b).?, mulMat(scale, b));
}

/// D50 XYZ -> linear sRGB.
pub const pcs_to_srgb: Mat3 = blk: {
    @setEvalBranchQuota(20000);
    break :blk invert(srgb_to_pcs).?;
};
/// Linear sRGB -> D50 XYZ (the colorants of lcms's built-in sRGB profile).
pub const srgb_to_pcs: Mat3 = rgbToPcs(.{ .{ 0.64, 0.33 }, .{ 0.30, 0.60 }, .{ 0.15, 0.06 } }, .{ 0.3127, 0.3290 });

/// Linear light -> sRGB encoded, both clamped to 0..1.
pub fn srgbEncode(v: f64) f64 {
    const c = unit(v);
    return if (c <= 0.0031308) 12.92 * c else 1.055 * std.math.pow(f64, c, 1.0 / 2.4) - 0.055;
}

/// sRGB encoded -> linear light.
pub fn srgbDecode(v: f64) f64 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
}

/// Clamp to 0..1; NaN becomes 0.
fn unit(v: f64) f64 {
    if (!(v > 0)) return 0;
    return if (v > 1) 1 else v;
}

pub fn labToXyz(lab: [3]f64) [3]f64 {
    const fy = (lab[0] + 16) / 116;
    const fx = fy + lab[1] / 500;
    const fz = fy - lab[2] / 200;
    return .{ d50[0] * labFinv(fx), d50[1] * labFinv(fy), d50[2] * labFinv(fz) };
}

pub fn xyzToLab(xyz: [3]f64) [3]f64 {
    const fx = labF(xyz[0] / d50[0]);
    const fy = labF(xyz[1] / d50[1]);
    const fz = labF(xyz[2] / d50[2]);
    return .{ 116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz) };
}

fn labF(t: f64) f64 {
    const lim = comptime (6.0 / 29.0) * (6.0 / 29.0) * (6.0 / 29.0);
    if (t > lim) return std.math.cbrt(t);
    return t * (841.0 / 108.0) + 4.0 / 29.0;
}

fn labFinv(t: f64) f64 {
    if (t > 6.0 / 29.0) return t * t * t;
    return (108.0 / 841.0) * (t - 4.0 / 29.0);
}

// Reading

fn be16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

fn be32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}

fn s15(b: []const u8, at: usize) f64 {
    return @as(f64, @floatFromInt(std.mem.readInt(i32, b[at..][0..4], .big))) / 65536.0;
}

/// The bytes of tag data from `off` to the end of the tag, or an error
/// when `off` lies outside it.
fn sub(tag: []const u8, off: usize, len: usize) Error![]const u8 {
    if (off > tag.len or len > tag.len - off) return error.InvalidProfile;
    return tag[off..][0..len];
}

// Curves

const Curve = union(enum) {
    identity,
    gamma: f64,
    /// Big-endian u16 samples, at least 2.
    table16: []const u8,
    /// u8 samples (lut8 input/output tables), 256 of them.
    table8: []const u8,
    para: struct { kind: u3, p: [7]f64 },

    /// The curve at x (clamped to 0..1); results are clamped to 0..1.
    fn eval(c: Curve, x_in: f64) f64 {
        const x = unit(x_in);
        return unit(switch (c) {
            .identity => x,
            .gamma => |g| std.math.pow(f64, x, g),
            .table16 => |t| lerpTable(t, 2, x),
            .table8 => |t| lerpTable(t, 1, x),
            .para => |p| evalPara(p.kind, p.p, x),
        });
    }

    fn isIdentity(c: Curve) bool {
        return switch (c) {
            .identity => true,
            .gamma => |g| g == 1,
            .para => |p| p.kind == 0 and p.p[0] == 1,
            else => false,
        };
    }
};

fn lerpTable(t: []const u8, comptime size: usize, x: f64) f64 {
    const n = t.len / size;
    const max: f64 = if (size == 2) 65535 else 255;
    const pos = x * @as(f64, @floatFromInt(n - 1));
    const i: usize = @min(n - 1, @as(usize, @intFromFloat(pos)));
    const j = @min(n - 1, i + 1);
    const f = pos - @as(f64, @floatFromInt(i));
    const a: f64 = @floatFromInt(if (size == 2) be16(t, 2 * i) else t[i]);
    const b: f64 = @floatFromInt(if (size == 2) be16(t, 2 * j) else t[j]);
    return (a + (b - a) * f) / max;
}

/// ICC parametric curves as lcms evaluates them (including its edge
/// cases, such as 0 rather than c where aX + b reaches 0 in type 2).
fn evalPara(kind: u3, p: [7]f64, x: f64) f64 {
    const pow = std.math.pow;
    const g = p[0];
    switch (kind) {
        0 => return pow(f64, x, g),
        1, 2 => {
            if (@abs(p[1]) < 1e-4) return 0;
            var disc = -p[2] / p[1];
            if (kind == 2 and disc < 0) disc = 0;
            if (x >= disc) {
                const e = p[1] * x + p[2];
                return if (e > 0) pow(f64, e, g) + (if (kind == 2) p[3] else 0) else 0;
            }
            return if (kind == 2) p[3] else 0;
        },
        3 => {
            if (x >= p[4]) {
                const e = p[1] * x + p[2];
                return if (e > 0) pow(f64, e, g) else 0;
            }
            return x * p[3];
        },
        else => {
            if (x >= p[4]) {
                const e = p[1] * x + p[2];
                return if (e > 0) pow(f64, e, g) + p[5] else p[5];
            }
            return x * p[3] + p[6];
        },
    }
}

/// Parse a curv or para element at the start of `b`; returns the curve
/// and the bytes it occupies (before padding).
fn parseCurve(b: []const u8) Error!struct { Curve, usize } {
    if (b.len < 12) return error.InvalidProfile;
    const sig = b[0..4];
    if (std.mem.eql(u8, sig, "curv")) {
        const count = be32(b, 8);
        if (count > (b.len - 12) / 2) return error.InvalidProfile;
        const size = 12 + 2 * @as(usize, count);
        return switch (count) {
            0 => .{ .identity, size },
            1 => .{ .{ .gamma = @as(f64, @floatFromInt(be16(b, 12))) / 256.0 }, size },
            else => .{ .{ .table16 = b[12..size] }, size },
        };
    }
    if (std.mem.eql(u8, sig, "para")) {
        const kind = be16(b, 8);
        const counts = [_]usize{ 1, 3, 4, 5, 7 };
        if (kind >= counts.len) return error.InvalidProfile;
        const size = 12 + 4 * counts[kind];
        if (size > b.len) return error.InvalidProfile;
        var p: [7]f64 = @splat(0);
        for (0..counts[kind]) |i| p[i] = s15(b, 12 + 4 * i);
        return .{ .{ .para = .{ .kind = @intCast(kind), .p = p } }, size };
    }
    return error.UnsupportedProfile;
}

// Colour lookup tables

const Clut = struct {
    n_in: usize,
    n_out: usize,
    grid: [max_channels]u32,
    /// Distance in samples between neighbours along each input.
    stride: [max_channels]usize,
    /// Big-endian u16 (precision 2) or u8 samples, first input slowest.
    data: []const u8,
    precision: u8,

    fn init(n_in: usize, n_out: usize, grid: []const u32, precision: u8, rest: []const u8) Error!Clut {
        var c: Clut = .{ .n_in = n_in, .n_out = n_out, .grid = @splat(0), .stride = @splat(0), .data = "", .precision = precision };
        var points: u64 = 1;
        for (grid[0..n_in], 0..) |g, i| {
            if (g < 2) return error.InvalidProfile;
            c.grid[i] = g;
            points *= g;
            if (points > max_clut_points) return error.UnsupportedProfile;
        }
        var s: usize = n_out;
        var i = n_in;
        while (i > 0) {
            i -= 1;
            c.stride[i] = s;
            s *= grid[i];
        }
        const bytes = points * n_out * precision;
        if (bytes > rest.len) return error.InvalidProfile;
        c.data = rest[0..@intCast(bytes)];
        return c;
    }

    fn sample(c: *const Clut, idx: usize) f64 {
        if (c.precision == 2) return @as(f64, @floatFromInt(be16(c.data, 2 * idx))) / 65535.0;
        return @as(f64, @floatFromInt(c.data[idx])) / 255.0;
    }

    fn eval(c: *const Clut, in: []const f64, out: []f64) void {
        var pos: [max_channels]Axis = undefined;
        for (0..c.n_in) |k| pos[k] = .init(in[k], c.grid[k], c.stride[k]);
        interpolate(c, pos[0..c.n_in], 0, out[0..c.n_out]);
    }
};

/// Where an input falls on its grid axis: the lower node's offset, the
/// offset to the upper node (0 at the top end) and the fraction between.
const Axis = struct {
    base: usize,
    step: usize,
    frac: f64,

    fn init(x_in: f64, grid: u32, stride: usize) Axis {
        const x = unit(x_in);
        const pos = x * @as(f64, @floatFromInt(grid - 1));
        const i: usize = @min(grid - 1, @as(usize, @intFromFloat(pos)));
        return .{ .base = i * stride, .step = if (x >= 1 or i + 1 >= grid) 0 else stride, .frac = pos - @as(f64, @floatFromInt(i)) };
    }
};

/// Interpolate a table: linear, bilinear or tetrahedral for 1, 2 or 3
/// inputs, and above that linear interpolation along the first input
/// between two interpolations of the rest, as lcms does. `T` provides
/// `sample(index) f64`. Beyond 8 inputs that would take 2^(n-3)
/// tetrahedral steps, so simplex interpolation (n + 1 nodes) is used.
fn interpolate(t: anytype, pos: []const Axis, base: usize, out: []f64) void {
    switch (pos.len) {
        0 => for (out, 0..) |*o, k| {
            o.* = t.sample(base + k);
        },
        1 => {
            const a = pos[0];
            for (out, 0..) |*o, k| {
                const v0 = t.sample(base + a.base + k);
                const v1 = t.sample(base + a.base + a.step + k);
                o.* = v0 + (v1 - v0) * a.frac;
            }
        },
        2 => {
            const a = pos[0];
            const b = pos[1];
            const b0 = base + a.base + b.base;
            for (out, 0..) |*o, k| {
                const v00 = t.sample(b0 + k);
                const v01 = t.sample(b0 + b.step + k);
                const v10 = t.sample(b0 + a.step + k);
                const v11 = t.sample(b0 + a.step + b.step + k);
                const l0 = v00 + (v01 - v00) * b.frac;
                const l1 = v10 + (v11 - v10) * b.frac;
                o.* = l0 + (l1 - l0) * a.frac;
            }
        },
        3 => tetrahedral(t, pos[0], pos[1], pos[2], base, out),
        4...8 => {
            var lo: [max_channels]f64 = undefined;
            var hi: [max_channels]f64 = undefined;
            const a = pos[0];
            interpolate(t, pos[1..], base + a.base, lo[0..out.len]);
            if (a.step == 0) {
                @memcpy(out, lo[0..out.len]);
                return;
            }
            interpolate(t, pos[1..], base + a.base + a.step, hi[0..out.len]);
            for (out, 0..) |*o, k| o.* = lo[k] + (hi[k] - lo[k]) * a.frac;
        },
        else => simplex(t, pos, base, out),
    }
}

fn tetrahedral(t: anytype, x: Axis, y: Axis, z: Axis, base: usize, out: []f64) void {
    const rx = x.frac;
    const ry = y.frac;
    const rz = z.frac;
    const x0 = base + x.base + y.base + z.base;
    const X = x.step;
    const Y = y.step;
    const Z = z.step;
    for (out, 0..) |*o, k| {
        const i = x0 + k;
        const c0 = t.sample(i);
        var c1: f64 = 0;
        var c2: f64 = 0;
        var c3: f64 = 0;
        if (rx >= ry and ry >= rz) {
            c1 = t.sample(i + X) - c0;
            c2 = t.sample(i + X + Y) - t.sample(i + X);
            c3 = t.sample(i + X + Y + Z) - t.sample(i + X + Y);
        } else if (rx >= rz and rz >= ry) {
            c1 = t.sample(i + X) - c0;
            c2 = t.sample(i + X + Y + Z) - t.sample(i + X + Z);
            c3 = t.sample(i + X + Z) - t.sample(i + X);
        } else if (rz >= rx and rx >= ry) {
            c1 = t.sample(i + X + Z) - t.sample(i + Z);
            c2 = t.sample(i + X + Y + Z) - t.sample(i + X + Z);
            c3 = t.sample(i + Z) - c0;
        } else if (ry >= rx and rx >= rz) {
            c1 = t.sample(i + X + Y) - t.sample(i + Y);
            c2 = t.sample(i + Y) - c0;
            c3 = t.sample(i + X + Y + Z) - t.sample(i + X + Y);
        } else if (ry >= rz and rz >= rx) {
            c1 = t.sample(i + X + Y + Z) - t.sample(i + Y + Z);
            c2 = t.sample(i + Y) - c0;
            c3 = t.sample(i + Y + Z) - t.sample(i + Y);
        } else if (rz >= ry and ry >= rx) {
            c1 = t.sample(i + X + Y + Z) - t.sample(i + Y + Z);
            c2 = t.sample(i + Y + Z) - t.sample(i + Z);
            c3 = t.sample(i + Z) - c0;
        }
        o.* = c0 + c1 * rx + c2 * ry + c3 * rz;
    }
}

/// Simplex (Kuhn) interpolation: walk from the lower corner towards the
/// upper one along the axes in decreasing order of their fractions.
fn simplex(t: anytype, pos: []const Axis, base: usize, out: []f64) void {
    var order: [max_channels]usize = undefined;
    for (0..pos.len) |i| order[i] = i;
    const Ctx = struct {
        p: []const Axis,
        fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return ctx.p[a].frac > ctx.p[b].frac;
        }
    };
    std.sort.insertion(usize, order[0..pos.len], Ctx{ .p = pos }, Ctx.lessThan);
    var idx = base;
    for (pos) |a| idx += a.base;
    var prev_w: f64 = 1;
    for (out) |*o| o.* = 0;
    var k: usize = 0;
    while (k <= pos.len) : (k += 1) {
        const f = if (k < pos.len) pos[order[k]].frac else 0;
        const w = prev_w - f;
        for (out, 0..) |*o, c| o.* += w * t.sample(idx + c);
        prev_w = f;
        if (k < pos.len) idx += pos[order[k]].step;
    }
}

// Pipelines (lut8, lut16, lutAtoB, lutBtoA)

const Stage = union(enum) {
    curves: []const Curve,
    /// 3x3 row-major and an offset.
    matrix: struct { m: Mat3, off: [3]f64 },
    clut: Clut,
};

const Pipeline = struct {
    n_in: usize,
    n_out: usize,
    stages: [5]Stage = undefined,
    len: usize = 0,
    /// lut16: Lab in the version 2 encoding (0xFF00 = L* 100).
    lab_v2: bool = false,

    fn add(p: *Pipeline, s: Stage) void {
        p.stages[p.len] = s;
        p.len += 1;
    }

    /// Run the stages on normalised values (0..1); `out` gets n_out values.
    fn eval(p: *const Pipeline, in: []const f64, out: []f64) void {
        var buf: [2][max_channels]f64 = undefined;
        var cur: usize = 0;
        var n = p.n_in;
        for (0..n) |k| buf[0][k] = unit(in[k]);
        for (p.stages[0..p.len]) |*s| {
            const src = buf[cur][0..n];
            const dst = &buf[1 - cur];
            switch (s.*) {
                .curves => |cs| for (cs, 0..) |c, k| {
                    dst[k] = c.eval(src[k]);
                },
                .matrix => |m| {
                    const v = mulVec(m.m, src[0..3].*);
                    for (0..3) |k| dst[k] = v[k] + m.off[k];
                    n = 3;
                },
                .clut => |*c| {
                    c.eval(src, dst[0..c.n_out]);
                    n = c.n_out;
                },
            }
            cur = 1 - cur;
        }
        for (out[0..p.n_out], 0..) |*o, k| o.* = buf[cur][k];
    }
};

fn parseCurves(arena: Allocator, tag: []const u8, off: usize, n: usize) Error![]Curve {
    const curves = try arena.alloc(Curve, n);
    var at = off;
    for (curves) |*c| {
        if (at > tag.len) return error.InvalidProfile;
        const r = try parseCurve(tag[at..]);
        c.* = r[0];
        at += r[1];
        at += (4 - at % 4) % 4;
    }
    return curves;
}

fn isIdentityMatrix(m: Mat3) bool {
    const id: Mat3 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    for (m, id) |a, b| if (@abs(a - b) > 1e-6) return false;
    return true;
}

/// Parse a lut8, lut16, lutAtoB or lutBtoA tag. The CLUT (whatever is on
/// either side of it) maps all inputs to all outputs; the matrix side has
/// 3 channels.
fn parseLut(arena: Allocator, tag: []const u8) Error!Pipeline {
    if (tag.len < 12) return error.InvalidProfile;
    const sig = tag[0..4];
    const n_in: usize = tag[8];
    const n_out: usize = tag[9];
    if (n_in < 1 or n_in > max_channels or n_out < 1 or n_out > max_channels) return error.InvalidProfile;
    var p: Pipeline = .{ .n_in = n_in, .n_out = n_out };
    if (std.mem.eql(u8, sig, "mft1") or std.mem.eql(u8, sig, "mft2")) {
        const is16 = sig[3] == '2';
        const grid: u32 = tag[10];
        if (tag.len < 48) return error.InvalidProfile;
        var m: Mat3 = undefined;
        for (0..9) |i| m[i] = s15(tag, 12 + 4 * i);
        var at: usize = 48;
        var in_entries: usize = 256;
        var out_entries: usize = 256;
        if (is16) {
            if (tag.len < 52) return error.InvalidProfile;
            in_entries = be16(tag, 48);
            out_entries = be16(tag, 50);
            if (in_entries < 2 or in_entries > 4096 or out_entries < 2 or out_entries > 4096) return error.InvalidProfile;
            at = 52;
        }
        const size: usize = if (is16) 2 else 1;
        // lcms applies the matrix to any 3-channel input, not only XYZ.
        if (n_in == 3 and !isIdentityMatrix(m)) p.add(.{ .matrix = .{ .m = m, .off = .{ 0, 0, 0 } } });
        const in_curves = try arena.alloc(Curve, n_in);
        for (in_curves) |*c| {
            const t = try sub(tag, at, in_entries * size);
            c.* = if (is16) .{ .table16 = t } else .{ .table8 = t };
            at += in_entries * size;
        }
        p.add(.{ .curves = in_curves });
        var grids: [max_channels]u32 = @splat(grid);
        const clut = try Clut.init(n_in, n_out, grids[0..n_in], @intCast(size), tag[@min(at, tag.len)..]);
        at += clut.data.len;
        p.add(.{ .clut = clut });
        const out_curves = try arena.alloc(Curve, n_out);
        for (out_curves) |*c| {
            const t = try sub(tag, at, out_entries * size);
            c.* = if (is16) .{ .table16 = t } else .{ .table8 = t };
            at += out_entries * size;
        }
        p.add(.{ .curves = out_curves });
        p.lab_v2 = is16;
        return p;
    }
    const a2b = std.mem.eql(u8, sig, "mAB ");
    if (!a2b and !std.mem.eql(u8, sig, "mBA ")) return error.UnsupportedProfile;
    if (tag.len < 32) return error.InvalidProfile;
    const off_b = be32(tag, 12);
    const off_matrix = be32(tag, 16);
    const off_m = be32(tag, 20);
    const off_clut = be32(tag, 24);
    const off_a = be32(tag, 28);
    if (off_b == 0) return error.InvalidProfile;
    // Channels on the matrix side must be 3.
    const mid = if (a2b) n_out else n_in;
    if ((off_matrix != 0 or off_m != 0) and mid != 3) return error.InvalidProfile;
    // Without a CLUT, the A or B side is all there is: channel counts match.
    if (off_clut == 0 and n_in != n_out) return error.InvalidProfile;
    const a_n = if (a2b) n_in else n_out;
    const b_n = if (a2b) n_out else n_in;
    var a_curves: ?[]Curve = null;
    var clut: ?Clut = null;
    var m_curves: ?[]Curve = null;
    var matrix: ?Stage = null;
    if (off_a != 0) a_curves = try parseCurves(arena, tag, off_a, a_n);
    if (off_clut != 0) {
        const c = try sub(tag, off_clut, 20);
        var grid: [max_channels]u32 = undefined;
        for (0..max_channels) |i| grid[i] = c[i];
        const prec = c[16];
        if (prec != 1 and prec != 2) return error.InvalidProfile;
        clut = try Clut.init(n_in, n_out, grid[0..max_channels], prec, tag[off_clut + 20 ..]);
    }
    if (off_m != 0) m_curves = try parseCurves(arena, tag, off_m, 3);
    if (off_matrix != 0) {
        const mb = try sub(tag, off_matrix, 48);
        var m: Mat3 = undefined;
        var off: [3]f64 = undefined;
        for (0..9) |i| m[i] = s15(mb, 4 * i);
        for (0..3) |i| off[i] = s15(mb, 36 + 4 * i);
        matrix = .{ .matrix = .{ .m = m, .off = off } };
    }
    const b_curves = try parseCurves(arena, tag, off_b, b_n);
    if (a2b) {
        // A -> CLUT -> M -> Matrix -> B
        if (a_curves) |c| p.add(.{ .curves = c });
        if (clut) |c| p.add(.{ .clut = c });
        if (m_curves) |c| p.add(.{ .curves = c });
        if (matrix) |m| p.add(m);
        p.add(.{ .curves = b_curves });
    } else {
        // B -> Matrix -> M -> CLUT -> A
        p.add(.{ .curves = b_curves });
        if (matrix) |m| p.add(m);
        if (m_curves) |c| p.add(.{ .curves = c });
        if (clut) |c| p.add(.{ .clut = c });
        if (a_curves) |c| p.add(.{ .curves = c });
    }
    return p;
}

// Profiles

pub const Class = enum { input, display, output, colorspace, other };
pub const Pcs = enum { xyz, lab };

pub const Profile = struct {
    version: u8,
    class: Class,
    /// Data colour space signature ("RGB ", "CMYK", ...).
    space: [4]u8,
    pcs: Pcs,
    /// Device channels.
    n: usize,
    white: [3]f64 = d50,
    /// A2B0, A2B1, A2B2 and B2A0, when present and usable.
    a2b: [3]?Pipeline = .{ null, null, null },
    b2a0: ?Pipeline = null,
    /// Matrix/TRC (RGB) or gray TRC.
    colorants: ?Mat3 = null,
    trc: ?[3]Curve = null,
    gray_trc: ?Curve = null,

    fn isMatrixShaper(p: *const Profile) bool {
        if (p.n == 1) return p.gray_trc != null;
        return p.colorants != null and p.trc != null;
    }

    /// The device -> PCS table for an intent, with the lcms fallbacks
    /// (absolute uses the colorimetric table; a missing table reverts to
    /// the perceptual one, then to matrix/TRC), or null for matrix/TRC.
    /// A profile left with neither (its A2B0 was unusable) uses any table
    /// it has.
    fn a2bFor(p: *const Profile, intent: Intent) ?*const Pipeline {
        const i: usize = switch (intent) {
            .perceptual => 0,
            .relative, .absolute => 1,
            .saturation => 2,
        };
        if (p.a2b[i]) |*l| return l;
        if (p.a2b[0]) |*l| return l;
        if (p.isMatrixShaper()) return null;
        for (&p.a2b) |*l| if (l.*) |*t| return t;
        return null;
    }

    fn supports(p: *const Profile, intent: Intent) bool {
        const i: usize = switch (intent) {
            .perceptual => 0,
            .relative, .absolute => 1,
            .saturation => 2,
        };
        return p.a2b[i] != null or p.isMatrixShaper();
    }

    /// Device values (0..1, Lab spaces already normalised) -> PCS XYZ
    /// (D50, relative), through the table for `intent`.
    fn toPcs(p: *const Profile, intent: Intent, in: []const f64) [3]f64 {
        if (p.a2bFor(intent)) |l| {
            var v: [max_channels]f64 = undefined;
            var buf: [max_channels]f64 = undefined;
            for (0..p.n) |k| buf[k] = in[k];
            if (l.lab_v2 and p.spaceIsLab()) labV4ToV2(buf[0..3]);
            l.eval(buf[0..p.n], &v);
            return p.pcsToXyz(v[0..3].*, l.lab_v2);
        }
        if (p.n == 1) {
            const y = p.gray_trc.?.eval(in[0]);
            if (p.pcs == .lab) return labToXyz(.{ y * 100, 0, 0 });
            return .{ d50[0] * y, d50[1] * y, d50[2] * y };
        }
        const t = p.trc.?;
        const xyz = mulVec(p.colorants.?, .{ t[0].eval(in[0]), t[1].eval(in[1]), t[2].eval(in[2]) });
        return xyz;
    }

    fn spaceIsLab(p: *const Profile) bool {
        return std.mem.eql(u8, &p.space, "Lab ");
    }

    /// Component values as in the PDF -> table inputs (0..1): Lab profiles
    /// take L* 0..100 and a*, b* -128..127, everything else 0..1.
    pub fn normalise(p: *const Profile, in: []const f32, out: []f32) void {
        for (out, 0..) |*o, k| o.* = p.normaliseOne(k, if (k < in.len) in[k] else 0);
    }

    /// `normalise` for component `k` alone (components are independent).
    pub fn normaliseOne(p: *const Profile, k: usize, x: f32) f32 {
        var v = x;
        if (k < 3 and p.spaceIsLab()) v = if (k == 0) v / 100 else (v + 128) / 255;
        return @floatCast(unit(v));
    }

    /// Normalised table outputs -> XYZ.
    fn pcsToXyz(p: *const Profile, v: [3]f64, lab_v2: bool) [3]f64 {
        if (p.pcs == .xyz) {
            const s = 65535.0 / 32768.0;
            return .{ v[0] * s, v[1] * s, v[2] * s };
        }
        return labToXyz(decodeLab(v, lab_v2));
    }

    /// Lab -> device through B2A0 (black point detection, and colours
    /// converted into ICC blending spaces), or false without one.
    pub fn fromLab(p: *const Profile, lab: [3]f64, out: []f64) bool {
        const l = &(p.b2a0 orelse return false);
        var in: [3]f64 = undefined;
        if (p.pcs == .lab) {
            in = encodeLab(lab, l.lab_v2);
        } else {
            const xyz = labToXyz(lab);
            for (0..3) |k| in[k] = xyz[k] * 32768.0 / 65535.0;
        }
        l.eval(&in, out);
        return true;
    }
};

fn decodeLab(v: [3]f64, v2: bool) [3]f64 {
    if (v2) return .{ v[0] * 65535.0 / 65280.0 * 100, v[1] * 65535.0 / 256.0 - 128, v[2] * 65535.0 / 256.0 - 128 };
    return .{ v[0] * 100, v[1] * 255 - 128, v[2] * 255 - 128 };
}

fn encodeLab(lab: [3]f64, v2: bool) [3]f64 {
    if (v2) return .{ unit(lab[0] / 100 * 65280.0 / 65535.0), unit((lab[1] + 128) * 256.0 / 65535.0), unit((lab[2] + 128) * 256.0 / 65535.0) };
    return .{ unit(lab[0] / 100), unit((lab[1] + 128) / 255), unit((lab[2] + 128) / 255) };
}

/// Normalised v4 Lab -> v2 encoding, in place.
fn labV4ToV2(v: []f64) void {
    v[0] = v[0] * 65280.0 / 65535.0;
    v[1] = v[1] * 65280.0 / 65535.0;
    v[2] = v[2] * 65280.0 / 65535.0;
}

/// Channels of an ICC data colour space, or null if not a device space we
/// can use.
fn channels(space: []const u8) ?usize {
    const three = [_][]const u8{ "XYZ ", "Lab ", "Luv ", "YCbr", "Yxy ", "RGB ", "HSV ", "HLS ", "CMY " };
    for (three) |s| if (std.mem.eql(u8, space, s)) return 3;
    if (std.mem.eql(u8, space, "GRAY")) return 1;
    if (std.mem.eql(u8, space, "CMYK")) return 4;
    // nCLR (2CLR..FCLR) and MCHn (MCH1..MCHF).
    const hex = struct {
        fn f(c: u8) ?usize {
            return switch (c) {
                '1'...'9' => c - '0',
                'A'...'F' => c - 'A' + 10,
                else => null,
            };
        }
    }.f;
    if (std.mem.eql(u8, space[1..4], "CLR")) return hex(space[0]);
    if (std.mem.eql(u8, space[0..3], "MCH")) return hex(space[3]);
    return null;
}

/// Parse a profile. Tags are read lazily from `bytes`, which must outlive
/// the profile; `arena` holds the parsed structure (a few hundred bytes).
pub fn parse(arena: Allocator, bytes_in: []const u8) Error!*Profile {
    if (bytes_in.len < 132) return error.InvalidProfile;
    const declared = be32(bytes_in, 0);
    // Like lcms, trust the data over a larger declared size.
    const bytes = if (declared >= 132 and declared < bytes_in.len) bytes_in[0..declared] else bytes_in;
    if (!std.mem.eql(u8, bytes[36..40], "acsp")) return error.InvalidProfile;
    // lcms reads any version below 5 (iccMAX); some writers leave it 0.
    const version = bytes[8];
    if (version > 4) return error.UnsupportedProfile;
    const class: Class = blk: {
        const c = bytes[12..16];
        if (std.mem.eql(u8, c, "scnr")) break :blk .input;
        if (std.mem.eql(u8, c, "mntr")) break :blk .display;
        if (std.mem.eql(u8, c, "prtr")) break :blk .output;
        if (std.mem.eql(u8, c, "spac")) break :blk .colorspace;
        return error.UnsupportedProfile;
    };
    const space = bytes[16..20].*;
    const n = channels(&space) orelse return error.UnsupportedProfile;
    const pcs: Pcs = if (std.mem.eql(u8, bytes[20..24], "XYZ ")) .xyz else if (std.mem.eql(u8, bytes[20..24], "Lab ")) .lab else return error.UnsupportedProfile;
    const count = be32(bytes, 128);
    if (count > max_tags or count > (bytes.len - 132) / 12) return error.InvalidProfile;

    const p = try arena.create(Profile);
    p.* = .{ .version = version, .class = class, .space = space, .pcs = pcs, .n = n };

    // The first usable tag of each signature wins.
    const Tag = struct { sig: [4]u8, data: []const u8 };
    var tags: [max_tags]Tag = undefined;
    var ntags: usize = 0;
    for (0..count) |i| {
        const e = 132 + 12 * i;
        const off = be32(bytes, e + 4);
        const size = be32(bytes, e + 8);
        if (size < 8 or off > bytes.len or size > bytes.len - off) continue;
        tags[ntags] = .{ .sig = bytes[e..][0..4].*, .data = bytes[off..][0..size] };
        ntags += 1;
    }
    const find = struct {
        fn f(ts: []const Tag, sig: []const u8) ?[]const u8 {
            for (ts) |t| if (std.mem.eql(u8, &t.sig, sig)) return t.data;
            return null;
        }
    }.f;
    const ts = tags[0..ntags];

    if (find(ts, "wtpt")) |w| {
        if (w.len >= 20 and std.mem.eql(u8, w[0..4], "XYZ ")) {
            const v: [3]f64 = .{ s15(w, 8), s15(w, 12), s15(w, 16) };
            if (v[1] > 0 and v[0] > 0 and v[2] > 0 and v[1] < 10 and v[0] < 10 and v[2] < 10) p.white = v;
        }
    }
    const a2b_sigs = [_][]const u8{ "A2B0", "A2B1", "A2B2" };
    for (a2b_sigs, 0..) |sig, i| {
        const t = find(ts, sig) orelse continue;
        const l = parseLut(arena, t) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (l.n_in != n or l.n_out != 3) continue;
        p.a2b[i] = l;
    }
    if (find(ts, "B2A0")) |t| {
        if (parseLut(arena, t)) |l| {
            if (l.n_in == 3 and l.n_out == n) p.b2a0 = l;
        } else |err| if (err == error.OutOfMemory) return err;
    }
    if (n == 1) {
        if (find(ts, "kTRC")) |t| {
            if (parseCurve(t)) |r| p.gray_trc = r[0] else |_| {}
        }
    } else if (n == 3 and std.mem.eql(u8, &space, "RGB ")) matrix: {
        var m: Mat3 = undefined;
        const cols = [_][]const u8{ "rXYZ", "gXYZ", "bXYZ" };
        for (cols, 0..) |sig, j| {
            const t = find(ts, sig) orelse break :matrix;
            if (t.len < 20 or !std.mem.eql(u8, t[0..4], "XYZ ")) break :matrix;
            for (0..3) |i| m[3 * i + j] = s15(t, 8 + 4 * i);
        }
        var trc: [3]Curve = undefined;
        const trcs = [_][]const u8{ "rTRC", "gTRC", "bTRC" };
        for (trcs, 0..) |sig, j| {
            const t = find(ts, sig) orelse break :matrix;
            trc[j] = (parseCurve(t) catch break :matrix)[0];
        }
        if (invert(m) == null) break :matrix;
        p.colorants = m;
        p.trc = trc;
    }
    if (p.a2b[0] == null and p.a2b[1] == null and p.a2b[2] == null and !p.isMatrixShaper()) return error.UnsupportedProfile;
    return p;
}

// Transforms

/// Device colour -> sRGB for one profile and rendering intent.
pub const Transform = struct {
    profile: *const Profile,
    intent: Intent,
    /// PCS XYZ -> XYZ before the sRGB matrix: black point compensation or
    /// absolute colorimetric scaling, per component (x * scale + offset).
    scale: [3]f64 = .{ 1, 1, 1 },
    offset: [3]f64 = .{ 0, 0, 0 },
    /// Matrix/TRC: device curves, then linear sRGB = affine * curves + bias.
    affine: ?Mat3 = null,
    bias: [3]f64 = .{ 0, 0, 0 },
    /// The profile describes sRGB itself (within 1/1000): colours pass
    /// through unchanged.
    is_srgb: bool = false,

    pub fn init(p: *const Profile, intent: Intent) Transform {
        var t: Transform = .{ .profile = p, .intent = intent };
        if (intent == .absolute) {
            // lcms reads version 2 display profiles as having a D50 media
            // white; sRGB's is D50.
            const w = if (p.version < 4 and p.class == .display) d50 else p.white;
            for (0..3) |k| t.scale[k] = w[k] / d50[k];
        } else {
            const bp = blackPoint(p, intent);
            if (bp[0] != 0 or bp[1] != 0 or bp[2] != 0) {
                for (0..3) |k| {
                    const den = d50[k] - bp[k];
                    if (@abs(den) < 1e-6) continue;
                    t.scale[k] = d50[k] / den;
                    t.offset[k] = -d50[k] * bp[k] / den;
                }
            }
        }
        if (p.a2bFor(intent) == null and p.n == 3) {
            const s: Mat3 = .{ t.scale[0], 0, 0, 0, t.scale[1], 0, 0, 0, t.scale[2] };
            t.affine = mulMat(pcs_to_srgb, mulMat(s, p.colorants.?));
            t.bias = mulVec(pcs_to_srgb, t.offset);
            t.is_srgb = isSrgb(&t);
        } else if (p.a2bFor(intent) == null and p.n == 1) {
            t.is_srgb = isSrgbGray(&t);
        }
        return t;
    }

    /// Convert device values (component values as in the PDF: 0..1, or
    /// L*a*b* for Lab profiles) to sRGB, 0..1.
    pub fn eval(t: *const Transform, in: []const f32) [3]f32 {
        var v: [max_channels]f32 = undefined;
        t.profile.normalise(in, v[0..t.profile.n]);
        return t.evalNormalised(v[0..t.profile.n]);
    }

    /// Convert normalised device values (see `Profile.normalise`).
    pub fn evalNormalised(t: *const Transform, in: []const f32) [3]f32 {
        const lin = t.evalLinear(in);
        return .{ @floatCast(srgbEncode(lin[0])), @floatCast(srgbEncode(lin[1])), @floatCast(srgbEncode(lin[2])) };
    }

    /// Normalised device values -> linear sRGB, not clipped to the gamut.
    pub fn evalLinear(t: *const Transform, in: []const f32) [3]f64 {
        const p = t.profile;
        var v: [max_channels]f64 = undefined;
        for (0..p.n) |k| v[k] = unit(in[k]);
        if (t.affine) |a| {
            const tr = p.trc.?;
            const lin = mulVec(a, .{ tr[0].eval(v[0]), tr[1].eval(v[1]), tr[2].eval(v[2]) });
            return .{ lin[0] + t.bias[0], lin[1] + t.bias[1], lin[2] + t.bias[2] };
        }
        const xyz = p.toPcs(t.intent, v[0..p.n]);
        var a: [3]f64 = undefined;
        for (0..3) |k| a[k] = xyz[k] * t.scale[k] + t.offset[k];
        return mulVec(pcs_to_srgb, a);
    }
};

fn isSrgb(t: *const Transform) bool {
    const a = t.affine orelse return false;
    const id: Mat3 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    for (a, id) |x, y| if (@abs(x - y) > 0.002) return false;
    for (t.bias) |b| if (@abs(b) > 0.0005) return false;
    const tr = t.profile.trc.?;
    for (tr) |c| if (!curveIsSrgb(c)) return false;
    return true;
}

fn isSrgbGray(t: *const Transform) bool {
    const p = t.profile;
    if (p.pcs != .xyz) return false;
    for (0..3) |k| {
        if (@abs(t.scale[k] - 1) > 0.002 or @abs(t.offset[k]) > 0.0005) return false;
    }
    return curveIsSrgb(p.gray_trc.?);
}

fn curveIsSrgb(c: Curve) bool {
    var i: usize = 0;
    while (i <= 64) : (i += 1) {
        const x = @as(f64, @floatFromInt(i)) / 64;
        if (@abs(c.eval(x) - srgbDecode(x)) > 0.001) return false;
    }
    return true;
}

/// The black point of the profile for an intent (XYZ), as lcms's
/// cmsDetectBlackPoint finds it; zero when it can't tell.
fn blackPoint(p: *const Profile, intent: Intent) [3]f64 {
    if (p.version >= 4 and (intent == .perceptual or intent == .saturation)) {
        if (p.isMatrixShaper()) return darkerColorant(p, .relative);
        return perceptual_black;
    }
    if (intent == .relative and p.class == .output and std.mem.eql(u8, &p.space, "CMYK")) return perceptualRoundTrip(p);
    return darkerColorant(p, intent);
}

/// The colour of the darkest colorant combination, neutralised.
fn darkerColorant(p: *const Profile, intent: Intent) [3]f64 {
    if (!p.supports(intent)) return .{ 0, 0, 0 };
    var black: [max_channels]f64 = @splat(0);
    const s = &p.space;
    if (std.mem.eql(u8, s, "CMYK")) {
        @memset(black[0..4], 1);
    } else if (std.mem.eql(u8, s, "CMY ")) {
        @memset(black[0..3], 1);
    } else if (std.mem.eql(u8, s, "Lab ")) {
        black[1] = 128.0 / 255.0;
        black[2] = 128.0 / 255.0;
    } else if (!std.mem.eql(u8, s, "GRAY") and !std.mem.eql(u8, s, "RGB ")) {
        return .{ 0, 0, 0 };
    }
    var lab = xyzToLab(p.toPcs(intent, black[0..p.n]));
    lab[1] = 0;
    lab[2] = 0;
    if (lab[0] > 50 or lab[0] < 0 or std.math.isNan(lab[0])) lab[0] = 0;
    return labToXyz(lab);
}

/// Printer profiles in relative colorimetric: Lab 0 through the perceptual
/// B2A0 table and back through the colorimetric one (discounting ink
/// limits). Version 4 profiles start from the perceptual black, since lcms
/// applies black point compensation to v4 perceptual links.
fn perceptualRoundTrip(p: *const Profile) [3]f64 {
    if (!p.supports(.perceptual)) return .{ 0, 0, 0 };
    const start: [3]f64 = if (p.version >= 4) xyzToLab(perceptual_black) else .{ 0, 0, 0 };
    var dev: [max_channels]f64 = undefined;
    if (!p.fromLab(start, dev[0..p.n])) return .{ 0, 0, 0 };
    var lab = xyzToLab(p.toPcs(.relative, dev[0..p.n]));
    if (lab[0] > 50) lab[0] = 50;
    if (!(lab[0] >= 0)) lab[0] = 0;
    lab[1] = 0;
    lab[2] = 0;
    return labToXyz(lab);
}

// Image tables

/// A precomputed conversion for images: per-channel curves and a matrix for
/// matrix/TRC profiles, a grid with interpolation otherwise.
pub const Table = struct {
    n: usize,
    kind: union(enum) {
        /// Matrix/TRC: curves sampled at 1024 points, then an affine map
        /// to linear sRGB and the encoding table.
        affine: struct { curves: [3][curve_points]f32, m: [9]f32, bias: [3]f32 },
        /// Grid of sRGB values, not clipped to the gamut, so that
        /// interpolation stays close to the exact conversion near the
        /// gamut boundary (Little CMS interpolates clipped values). Gray and
        /// RGB grids hold linear values (their tables mostly follow tone
        /// curves, which interpolate well in linear light); CMYK grids hold
        /// encoded values (srgbEncodeExt: printer tables are close to
        /// multilinear in perceptual terms).
        grid: struct { points: u32, stride: [4]usize, data: []const f32, linear: bool },
    },
    /// Linear light (0..1, `encode_points` steps) -> sRGB byte.
    encode: *const [encode_points]u8,
    /// The grid's data (for `sample`).
    data: []const f32 = &.{},

    const curve_points = 1024;
    const encode_points = 1 << 14;

    pub fn sample(t: *const Table, i: usize) f64 {
        return t.data[i];
    }

    /// Memory the table holds.
    pub fn bytes(t: *const Table) usize {
        return @sizeOf(Table) + encode_points + t.data.len * @sizeOf(f32);
    }

    /// sRGB bytes for normalised device values (Lab already normalised).
    pub fn lookup(t: *const Table, in: []const f32) [3]u8 {
        switch (t.kind) {
            .affine => |*a| {
                var lin: [3]f32 = undefined;
                for (0..3) |k| lin[k] = lerpCurve(&a.curves[k], in[k]);
                var out: [3]u8 = undefined;
                for (0..3) |k| {
                    const v = a.m[3 * k] * lin[0] + a.m[3 * k + 1] * lin[1] + a.m[3 * k + 2] * lin[2] + a.bias[k];
                    out[k] = t.encode[encodeIndex(v)];
                }
                return out;
            },
            .grid => |*g| {
                var pos: [4]Axis = undefined;
                for (0..t.n) |k| pos[k] = .init(in[k], g.points, g.stride[k]);
                var o: [3]f64 = undefined;
                interpolate(t, pos[0..t.n], 0, &o);
                if (!g.linear) return .{ toByte(o[0]), toByte(o[1]), toByte(o[2]) };
                return .{ t.encode[encodeIndex(@floatCast(o[0]))], t.encode[encodeIndex(@floatCast(o[1]))], t.encode[encodeIndex(@floatCast(o[2]))] };
            },
        }
    }
};

/// The sRGB curve extended beyond 0..1 (odd below 0).
fn srgbEncodeExt(v: f64) f64 {
    if (!std.math.isFinite(v)) return 0;
    if (v < 0) return -srgbEncodeExt(-v);
    if (v <= 0.0031308) return 12.92 * v;
    return 1.055 * std.math.pow(f64, v, 1.0 / 2.4) - 0.055;
}

fn encodeIndex(v: f32) usize {
    if (!(v > 0)) return 0;
    if (v >= 1) return Table.encode_points - 1;
    return @intFromFloat(v * (Table.encode_points - 1) + 0.5);
}

fn lerpCurve(c: *const [Table.curve_points]f32, x_in: f32) f32 {
    const x: f32 = if (!(x_in > 0)) 0 else if (x_in > 1) 1 else x_in;
    const pos = x * (Table.curve_points - 1);
    const i: usize = @min(Table.curve_points - 2, @as(usize, @intFromFloat(pos)));
    const f = pos - @as(f32, @floatFromInt(i));
    return c[i] + (c[i + 1] - c[i]) * f;
}

fn toByte(v: f64) u8 {
    if (!(v > 0)) return 0;
    return @intFromFloat(@min(255, v * 255 + 0.5));
}

/// Build the image table of a transform (profiles with 1 to 4 channels).
pub fn buildTable(arena: Allocator, t: *const Transform) Allocator.Error!?*Table {
    const p = t.profile;
    if (p.n > 4) return null;
    const enc = try arena.create([Table.encode_points]u8);
    for (enc, 0..) |*e, i| e.* = toByte(srgbEncode(@as(f64, @floatFromInt(i)) / (Table.encode_points - 1)));
    const tab = try arena.create(Table);
    tab.* = .{ .n = p.n, .kind = undefined, .encode = enc };
    if (t.affine) |a| {
        var curves: [3][Table.curve_points]f32 = undefined;
        const tr = p.trc.?;
        for (0..3) |k| for (0..Table.curve_points) |i| {
            curves[k][i] = @floatCast(tr[k].eval(@as(f64, @floatFromInt(i)) / (Table.curve_points - 1)));
        };
        var m: [9]f32 = undefined;
        for (0..9) |i| m[i] = @floatCast(a[i]);
        tab.kind = .{ .affine = .{ .curves = curves, .m = m, .bias = .{ @floatCast(t.bias[0]), @floatCast(t.bias[1]), @floatCast(t.bias[2]) } } };
        return tab;
    }
    const points: u32 = switch (p.n) {
        1 => 1024,
        2 => 65,
        3 => 33,
        else => 17,
    };
    var stride: [4]usize = @splat(0);
    var total: usize = 3;
    var k = p.n;
    while (k > 0) {
        k -= 1;
        stride[k] = total;
        total *= points;
    }
    const data = try arena.alloc(f32, total);
    const linear = p.n < 4;
    var idx: [4]u32 = @splat(0);
    var at: usize = 0;
    while (at < total) : (at += 3) {
        var in: [4]f32 = undefined;
        for (0..p.n) |c| in[c] = @as(f32, @floatFromInt(idx[c])) / @as(f32, @floatFromInt(points - 1));
        const lin = t.evalLinear(in[0..p.n]);
        for (0..3) |c| {
            const v = std.math.clamp(lin[c], -1e3, 1e3);
            data[at + c] = @floatCast(if (linear) v else srgbEncodeExt(v));
        }
        // Next grid point, last input fastest.
        var c = p.n;
        while (c > 0) {
            c -= 1;
            idx[c] += 1;
            if (idx[c] < points) break;
            idx[c] = 0;
        }
    }
    tab.kind = .{ .grid = .{ .points = points, .stride = stride, .data = data, .linear = linear } };
    tab.data = data;
    return tab;
}

// Tests

const testing = std.testing;

fn expectNear(want: f64, got: f64, tol: f64) !void {
    if (!(@abs(want - got) <= tol)) {
        std.debug.print("expected {d}, got {d} (tolerance {d})\n", .{ want, got, tol });
        return error.TestExpectedApproxEqAbs;
    }
}

test "parametric curves, including the lcms edge cases" {
    // Type 0: Y = X^g.
    try expectNear(0.2176376, evalPara(0, .{ 2.2, 0, 0, 0, 0, 0, 0 }, 0.5), 1e-6);
    // Type 1: Y = (aX + b)^g for X >= -b/a, else 0.
    const p1: [7]f64 = .{ 2, 2, -0.5, 0, 0, 0, 0 };
    try expectNear(0, evalPara(1, p1, 0.2), 1e-12);
    try expectNear(0.25, evalPara(1, p1, 0.5), 1e-12);
    try expectNear(2.25, evalPara(1, p1, 1), 1e-12); // Curve.eval clamps
    // a = 0: lcms returns 0 whatever b.
    try expectNear(0, evalPara(1, .{ 1, 0, 0.5, 0, 0, 0, 0 }, 0.7), 1e-12);
    // Type 2: Y = (aX + b)^g + c for X >= max(-b/a, 0), else c; where aX + b
    // is not positive above the discontinuity the result is 0, not c.
    const p2: [7]f64 = .{ 2.2, 0.98, 0, 0.04, 0, 0, 0 };
    try expectNear(0.04, evalPara(2, .{ 1, 1, -0.5, 0.04, 0, 0, 0 }, 0.25), 1e-12);
    try expectNear(0.54, evalPara(2, .{ 1, 1, 0.5, 0.04, 0, 0, 0 }, 0), 1e-12);
    try expectNear(0.04 + std.math.pow(f64, 0.49, 2.2), evalPara(2, p2, 0.5), 1e-12);
    try expectNear(0, evalPara(2, p2, 0), 1e-12);
    // Type 3 (the sRGB curve): linear below d.
    const srgb: [7]f64 = .{ 2.4, 1.0 / 1.055, 0.055 / 1.055, 1.0 / 12.92, 0.04045, 0, 0 };
    try expectNear(0.02 / 12.92, evalPara(3, srgb, 0.02), 1e-12);
    for ([_]f64{ 0.1, 0.5, 0.9 }) |x| try expectNear(srgbDecode(x), evalPara(3, srgb, x), 1e-12);
    // Type 4: offsets e and f.
    const p4: [7]f64 = .{ 2, 1, 0, 0.5, 0.25, 0.1, 0.02 };
    try expectNear(0.1 * 0.5 + 0.02, evalPara(4, p4, 0.1), 1e-12);
    try expectNear(0.25 + 0.1, evalPara(4, p4, 0.5), 1e-12);
}

test "curv and para elements" {
    // Identity, gamma (u8Fixed8), table.
    const ident = "curv\x00\x00\x00\x00\x00\x00\x00\x00";
    const r0 = try parseCurve(ident);
    try testing.expect(r0[0] == .identity);
    try testing.expectEqual(@as(usize, 12), r0[1]);
    const gamma = "curv\x00\x00\x00\x00\x00\x00\x00\x01\x02\x33"; // 2.19921875
    const r1 = try parseCurve(gamma);
    try expectNear(std.math.pow(f64, 0.5, 563.0 / 256.0), r1[0].eval(0.5), 1e-12);
    const table = "curv\x00\x00\x00\x00\x00\x00\x00\x03\x00\x00\x40\x00\xff\xff";
    const r2 = try parseCurve(table);
    try expectNear(0.25 * 16384.0 / 65535.0, r2[0].eval(0.125), 1e-9);
    try expectNear((16384.0 / 65535.0 + 1.0) / 2.0, r2[0].eval(0.75), 1e-9);
    try expectNear(1, r2[0].eval(7), 1e-12); // inputs are clamped
    try expectNear(0, r2[0].eval(std.math.nan(f64)), 1e-12);
    // A count beyond the data, an unknown parametric type, truncation.
    try testing.expectError(error.InvalidProfile, parseCurve("curv\x00\x00\x00\x00\x00\x00\x00\x09\x00\x00"));
    try testing.expectError(error.InvalidProfile, parseCurve("curv\x00\x00\x00\x00\xff\xff\xff\xff\x00\x00"));
    try testing.expectError(error.InvalidProfile, parseCurve("para\x00\x00\x00\x00\x00\x05\x00\x00\x00\x01\x00\x00"));
    try testing.expectError(error.InvalidProfile, parseCurve("para\x00\x00\x00\x00\x00\x03\x00\x00\x00\x01\x00\x00"));
    try testing.expectError(error.InvalidProfile, parseCurve("curv"));
    try testing.expectError(error.UnsupportedProfile, parseCurve("sf32\x00\x00\x00\x00\x00\x00\x00\x00"));
}

test "sRGB primaries, Bradford and Lab" {
    // The sRGB colorants map white to the D50 PCS white and invert.
    const w = mulVec(srgb_to_pcs, .{ 1, 1, 1 });
    for (0..3) |k| try expectNear(d50[k], w[k], 1e-4);
    const id = mulMat(pcs_to_srgb, srgb_to_pcs);
    for (0..9) |i| try expectNear(if (i % 4 == 0) 1 else 0, id[i], 1e-9);
    // lcms's sRGB red colorant (D50).
    const red = mulVec(srgb_to_pcs, .{ 1, 0, 0 });
    try expectNear(0.4360747, red[0], 2e-4);
    try expectNear(0.2225045, red[1], 2e-4);
    try expectNear(0.0139322, red[2], 2e-4);
    // Bradford maps the source white onto the destination white.
    const d65: [3]f64 = .{ 0.95047, 1, 1.08883 };
    const b = mulVec(bradford(d65, d50), d65);
    for (0..3) |k| try expectNear(d50[k], b[k], 1e-9);
    // The sRGB curve round trip.
    for ([_]f64{ 0, 0.002, 0.04, 0.2, 0.5, 1 }) |x| try expectNear(x, srgbEncode(srgbDecode(x)), 1e-9);
    // Lab: white, 18% gray, round trips.
    const lw = xyzToLab(d50);
    try expectNear(100, lw[0], 1e-9);
    try expectNear(0, lw[1], 1e-9);
    try expectNear(0, lw[2], 1e-9);
    try expectNear(0.1841865, labToXyz(.{ 50, 0, 0 })[1], 1e-6);
    for ([_][3]f64{ .{ 0.2, 0.3, 0.1 }, .{ 0.001, 0.002, 0.003 }, .{ 0.9, 0.7, 0.5 } }) |v| {
        const back = labToXyz(xyzToLab(v));
        for (0..3) |k| try expectNear(v[k], back[k], 1e-9);
    }
    // Version 2 and 4 Lab encodings.
    const v2 = encodeLab(.{ 100, 0, 0 }, true);
    try expectNear(65280.0 / 65535.0, v2[0], 1e-12);
    try expectNear(128.0 * 256.0 / 65535.0, v2[1], 1e-12);
    const back = decodeLab(encodeLab(.{ 37, -20, 55 }, false), false);
    try expectNear(-20, back[1], 1e-9);
}

/// A sample function for interpolation tests: f_k(x) = sum (k + i + 1) x_i,
/// linear, so every interpolation scheme must reproduce it exactly.
const LinearTable = struct {
    n_in: usize,
    n_out: usize,
    grid: u32,
    stride: [max_channels]usize,

    fn init(n_in: usize, n_out: usize, grid: u32) LinearTable {
        var t: LinearTable = .{ .n_in = n_in, .n_out = n_out, .grid = grid, .stride = undefined };
        var s = n_out;
        var i = n_in;
        while (i > 0) {
            i -= 1;
            t.stride[i] = s;
            s *= grid;
        }
        return t;
    }

    fn sample(t: *const LinearTable, idx: usize) f64 {
        const k = idx % t.n_out;
        var rest = idx / t.n_out;
        var sum: f64 = 0;
        var i = t.n_in;
        while (i > 0) {
            i -= 1;
            const node = rest % t.grid;
            rest /= t.grid;
            sum += @as(f64, @floatFromInt(k + i + 1)) * @as(f64, @floatFromInt(node)) / @as(f64, @floatFromInt(t.grid - 1));
        }
        return sum;
    }
};

test "table interpolation is exact on linear data, 1 to 12 inputs" {
    var prng: std.Random.DefaultPrng = .init(7);
    const rnd = prng.random();
    for (1..13) |n_in| {
        const t: LinearTable = .init(n_in, 3, if (n_in > 6) 3 else 5);
        for (0..50) |_| {
            var x: [max_channels]f64 = undefined;
            var pos: [max_channels]Axis = undefined;
            for (0..n_in) |i| {
                x[i] = rnd.float(f64);
                if (rnd.boolean()) x[i] = @round(x[i] * 4) / 4; // on nodes and the top edge
                pos[i] = .init(x[i], t.grid, t.stride[i]);
            }
            var out: [3]f64 = undefined;
            interpolate(&t, pos[0..n_in], 0, &out);
            for (0..3) |k| {
                var want: f64 = 0;
                for (0..n_in) |i| want += @as(f64, @floatFromInt(k + i + 1)) * x[i];
                try expectNear(want, out[k], 1e-9);
            }
        }
    }
}

test "tetrahedral interpolation of a non-linear cube" {
    // Corner values 0 except (1,1,1) = 1: tetrahedral gives min(x, y, z).
    const Cube = struct {
        fn sample(_: *const @This(), idx: usize) f64 {
            return if (idx == 7) 1 else 0;
        }
    };
    const c: Cube = .{};
    const xs = [_][3]f64{ .{ 0.2, 0.5, 0.9 }, .{ 0.9, 0.1, 0.4 }, .{ 0.3, 0.3, 0.3 }, .{ 1, 1, 0.25 } };
    for (xs) |x| {
        var out: [1]f64 = undefined;
        tetrahedral(&c, Axis.init(x[0], 2, 4), Axis.init(x[1], 2, 2), Axis.init(x[2], 2, 1), 0, &out);
        try expectNear(@min(x[0], @min(x[1], x[2])), out[0], 1e-12);
    }
}

/// A profile from tests/fixtures/icc, or SkipZigTest when not run from the
/// repository.
fn fixture(gpa: Allocator, name: []const u8) ![]u8 {
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/icc", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    return dir.readFileAlloc(io, name, gpa, .unlimited) catch return error.SkipZigTest;
}

test "fixture profiles agree with Little CMS (tests/fixtures/icc/expected.txt)" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const expected = try fixture(a, "expected.txt");
    var profiles: std.StringHashMapUnmanaged(*const Profile) = .empty;
    var lines = std.mem.splitScalar(u8, expected, '\n');
    var checked: usize = 0;
    var worst: f64 = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const arrow = std.mem.indexOf(u8, line, " -> ") orelse return error.BadFixture;
        var left = std.mem.tokenizeScalar(u8, line[0..arrow], ' ');
        const name = left.next().?;
        const intent: Intent = @fromBackingInt(@intCast(try std.fmt.parseInt(u2, left.next().?, 10)));
        var in: [max_channels]f32 = undefined;
        var n: usize = 0;
        while (left.next()) |v| : (n += 1) in[n] = try std.fmt.parseFloat(f32, v);
        var right = std.mem.tokenizeScalar(u8, line[arrow + 4 ..], ' ');
        var want: [3]f64 = undefined;
        for (&want) |*w| w.* = try std.fmt.parseFloat(f64, right.next().?);
        const gop = try profiles.getOrPut(a, name);
        if (!gop.found_existing) {
            const file = try std.fmt.allocPrint(a, "{s}.icc", .{name});
            gop.value_ptr.* = try parse(a, try fixture(a, file));
        }
        const p = gop.value_ptr.*;
        try testing.expectEqual(p.n, n);
        const t: Transform = .init(p, intent);
        const got = t.eval(in[0..n]);
        for (0..3) |k| {
            const d = @abs(want[k] - @as(f64, got[k]) * 255);
            worst = @max(worst, d);
            if (d > 1.0) {
                std.debug.print("{s} intent {d} {any}: lcms {any}, got {d:.3} {d:.3} {d:.3}\n", .{ name, @backingInt(intent), in[0..n], want, got[0] * 255, got[1] * 255, got[2] * 255 });
                return error.TestExpectedApproxEqAbs;
            }
        }
        checked += 1;
    }
    try testing.expect(checked > 300);
}

test "matrix/TRC by hand: sRGB primaries, gamma 1.0 and the sRGB curve" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Linear TRCs: the result is the sRGB encoding of the input.
    const lin = try testProfile(a, .linear);
    const t: Transform = .init(try parse(a, lin), .relative);
    try testing.expect(!t.is_srgb);
    for ([_]f32{ 0, 0.001, 0.2, 0.5, 1 }) |v| {
        const got = t.eval(&.{ v, v, v });
        for (got) |g| try expectNear(srgbEncode(v), g, 2e-4);
    }
    const red = t.eval(&.{ 0.5, 0, 0 });
    try expectNear(srgbEncode(0.5), red[0], 2e-4);
    try expectNear(0, red[1], 2e-4);
    try expectNear(0, red[2], 2e-4);
    // The sRGB curve as well: sRGB itself, passed through.
    const s = try testProfile(a, .srgb);
    const ts: Transform = .init(try parse(a, s), .perceptual);
    try testing.expect(ts.is_srgb);
    const got = ts.eval(&.{ 0.2, 0.4, 0.6 });
    try expectNear(0.2, got[0], 1e-3);
    try expectNear(0.4, got[1], 1e-3);
    try expectNear(0.6, got[2], 1e-3);
}

/// A minimal matrix/TRC profile with the sRGB colorants.
fn testProfile(a: Allocator, trc: enum { linear, srgb }) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    const tags = [_][]const u8{ "rXYZ", "gXYZ", "bXYZ", "rTRC", "gTRC", "bTRC" };
    const header_size = 128 + 4 + 12 * tags.len;
    try buf.appendNTimes(a, 0, header_size);
    var offsets: [tags.len]u32 = undefined;
    var sizes: [tags.len]u32 = undefined;
    for (0..3) |j| {
        offsets[j] = @intCast(buf.items.len);
        try buf.appendSlice(a, "XYZ \x00\x00\x00\x00");
        for (0..3) |i| try buf.print(a, "{s}", .{&std.mem.toBytes(std.mem.nativeToBig(i32, @intFromFloat(@round(srgb_to_pcs[3 * i + j] * 65536))))});
        sizes[j] = 20;
    }
    const curve: []const u8 = switch (trc) {
        .linear => "curv\x00\x00\x00\x00\x00\x00\x00\x00",
        // para type 3: 2.4, 1/1.055, 0.055/1.055, 1/12.92, 0.04045
        .srgb => "para\x00\x00\x00\x00\x00\x03\x00\x00\x00\x02\x66\x66\x00\x00\xf2\xa7\x00\x00\x0d\x59\x00\x00\x13\xd0\x00\x00\x0a\x5b",
    };
    for (3..6) |j| {
        offsets[j] = @intCast(buf.items.len);
        try buf.appendSlice(a, curve);
        sizes[j] = @intCast(curve.len);
        while (buf.items.len % 4 != 0) try buf.append(a, 0);
    }
    const b = buf.items;
    std.mem.writeInt(u32, b[0..4], @intCast(b.len), .big);
    b[8] = 4;
    @memcpy(b[12..24], "mntrRGB XYZ ");
    @memcpy(b[36..40], "acsp");
    std.mem.writeInt(u32, b[128..132], tags.len, .big);
    for (tags, 0..) |sig, i| {
        const e = 132 + 12 * i;
        @memcpy(b[e..][0..4], sig);
        std.mem.writeInt(u32, b[e + 4 ..][0..4], offsets[i], .big);
        std.mem.writeInt(u32, b[e + 8 ..][0..4], sizes[i], .big);
    }
    return b;
}

test "image tables agree with the exact conversion" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{ "rgb-wide", "rgb-p3-v4", "rgb-pro-table", "gray-18", "gray-v4-para", "rgb-lut16-lab", "rgb-lut8-xyz", "rgb-mab-lab-v4", "rgb-mab-xyz-v4", "cmyk-lut16", "cmyk-mab-v4" };
    var prng: std.Random.DefaultPrng = .init(42);
    const rnd = prng.random();
    for (names) |name| {
        const p = try parse(a, try fixture(a, try std.fmt.allocPrint(a, "{s}.icc", .{name})));
        for ([_]Intent{ .perceptual, .relative, .absolute }) |intent| {
            const t: Transform = .init(p, intent);
            const tab = (try buildTable(a, &t)).?;
            var worst: i32 = 0;
            var total: i64 = 0;
            const samples = 2000;
            for (0..samples) |_| {
                var in: [4]f32 = undefined;
                for (0..p.n) |k| in[k] = @as(f32, @floatFromInt(rnd.int(u8))) / 255;
                const exact = t.evalNormalised(in[0..p.n]);
                const got = tab.lookup(in[0..p.n]);
                for (0..3) |k| {
                    const d: i32 = @intCast(@abs(@as(i32, toByte(exact[k])) - got[k]));
                    worst = @max(worst, d);
                    total += d;
                }
            }
            // The matrix/TRC path and gray tables are within 1. Grids are
            // within 3 except next to the gamut boundary of the Lab and XYZ
            // tables, where an output channel crosses 0 inside a cell; on
            // average they are within 0.2.
            const mean = @as(f64, @floatFromInt(total)) / (3 * samples);
            const limit: i32 = if (tab.kind == .affine or p.n == 1) 1 else if (p.n == 4) 4 else 10;
            if (worst > limit or mean > 0.2) {
                std.debug.print("{s} {t}: worst {d} mean {d:.3}\n", .{ name, intent, worst, mean });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "malformed profiles fail safely" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // The damaged fixtures are refused or drop the damaged tag.
    try testing.expectError(error.InvalidProfile, parse(a, try fixture(a, "broken-truncated.icc")));
    try testing.expectError(error.InvalidProfile, parse(a, try fixture(a, "broken-magic.icc")));
    try testing.expectError(error.UnsupportedProfile, parse(a, try fixture(a, "broken-offset.icc")));
    try testing.expectError(error.InvalidProfile, parse(a, try fixture(a, "broken-count.icc")));
    try testing.expectError(error.UnsupportedProfile, parse(a, try fixture(a, "broken-grid.icc")));

    const good = try fixture(a, "cmyk-lut16.icc");
    // Every truncation of a valid profile.
    var len: usize = 0;
    var step: usize = 0;
    while (len < good.len) : ({
        len += if (len < 512) 1 else 97;
        step += 1;
    }) try exercise(good[0..len], step % 64 == 0);

    // Overlapping tags: every tag entry pointing at the same data, and at
    // data that straddles the end.
    var dup = try a.dupe(u8, good);
    const count = be32(dup, 128);
    for (1..count) |i| {
        const e = 132 + 12 * i;
        @memcpy(dup[e + 4 ..][0..8], dup[132 + 4 ..][0..8]);
    }
    try exercise(dup, true);
    dup = try a.dupe(u8, good);
    for (0..count) |i| {
        const e = 132 + 12 * i;
        std.mem.writeInt(u32, dup[e + 4 ..][0..4], @intCast(dup.len - 8), .big);
        std.mem.writeInt(u32, dup[e + 8 ..][0..4], 0xFFFFFFF0, .big);
    }
    try testing.expectError(error.UnsupportedProfile, parse(a, dup));

    // Huge grids and channel counts in a lut16: 15 inputs, 255 points.
    var lut = try a.dupe(u8, good);
    const at = std.mem.indexOf(u8, lut, "mft2").?;
    lut[at + 8] = 15;
    lut[at + 10] = 255;
    try exercise(lut, true);
    lut[at + 8] = 0;
    try exercise(lut, true);
    lut[at + 8] = 4;
    lut[at + 10] = 1;
    try exercise(lut, true);

    // Random byte damage on every fixture.
    var prng: std.Random.DefaultPrng = .init(1);
    const rnd = prng.random();
    const names = [_][]const u8{ "rgb-wide", "rgb-p3-v4", "gray-v4-para", "rgb-lut16-lab", "rgb-lut8-xyz", "rgb-mab-lab-v4", "rgb-mab-xyz-v4", "cmyk-lut16", "cmyk-mab-v4", "5clr-lut16" };
    for (names) |name| {
        const bytes = try fixture(a, try std.fmt.allocPrint(a, "{s}.icc", .{name}));
        const copy = try a.alloc(u8, bytes.len);
        for (0..300) |round| {
            @memcpy(copy, bytes);
            const hits = 1 + rnd.uintLessThan(usize, 8);
            for (0..hits) |_| {
                // Mostly the header, tag table and element headers.
                const pos = if (rnd.boolean()) rnd.uintLessThan(usize, @min(copy.len, 400)) else rnd.uintLessThan(usize, copy.len);
                copy[pos] = switch (rnd.uintLessThan(u8, 4)) {
                    0 => 0,
                    1 => 0xFF,
                    else => rnd.int(u8),
                };
            }
            try exercise(copy, round % 30 == 0);
        }
    }
}

/// Parse a profile and, when it is accepted, convert some colours with
/// every intent (and build an image table when `table`): nothing may crash
/// and the results must be in range.
fn exercise(bytes: []const u8, table: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = parse(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    for ([_]Intent{ .perceptual, .relative, .saturation, .absolute }) |intent| {
        const t: Transform = .init(p, intent);
        const inputs = [_]f32{ 0, 1, 0.5, 0.25, 0.9 };
        for (inputs) |v| {
            var in: [max_channels]f32 = @splat(v);
            in[0] = 1 - v;
            for (t.eval(in[0..p.n])) |c| try testing.expect(c >= 0 and c <= 1);
        }
        if (table and intent == .relative) {
            if (try buildTable(a, &t)) |tab| {
                var in: [4]f32 = .{ 0.3, 0.6, 0.9, 0.1 };
                _ = tab.lookup(in[0..p.n]);
                in = .{ 1, 1, 1, 1 };
                _ = tab.lookup(in[0..p.n]);
            }
        }
    }
}
