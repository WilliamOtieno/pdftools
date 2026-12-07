//! Colour spaces (ISO 32000-1 §8.6) and conversion to sRGB.
//!
//! Device spaces convert directly; DeviceCMYK uses multilinear
//! interpolation between the sixteen ink combinations of a typical press
//! profile (measured from Ghostscript's default CMYK conversion), which is
//! much closer to what other renderers show than 1 − c. CalGray, CalRGB and
//! Lab go through CIE XYZ with Bradford adaptation to D65. ICCBased spaces
//! use their /Alternate (or the device space with /N components); the
//! profiles themselves are not interpreted. Indexed, Separation and DeviceN
//! map to their base or alternate spaces through the lookup table or tint
//! transform.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("../document.zig");
const Document = document.Document;
const object = @import("../object.zig");
const Object = object.Object;
const Dict = object.Dict;
const function = @import("function.zig");
const Function = function.Function;

pub const max_components = 32;

pub const Error = error{InvalidColorSpace} || function.Error;

pub const Family = enum { gray, rgb, cmyk, cal_gray, cal_rgb, lab, indexed, separation, devicen, pattern };

pub const ColorSpace = struct {
    family: Family,
    /// Number of colour components (1 for Indexed and Separation; 0 for
    /// an uncoloured-pattern-less Pattern space).
    n: usize,
    white: [3]f64 = d65_white,
    gamma: [3]f64 = .{ 1, 1, 1 },
    /// CalRGB matrix, column-major as in the PDF (XA YA ZA XB ...).
    matrix: [9]f64 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 },
    /// Lab /Range [amin amax bmin bmax].
    lab_range: [4]f64 = .{ -100, 100, -100, 100 },
    /// Indexed base, Separation/DeviceN alternate, Pattern underlying space.
    base: ?*const ColorSpace = null,
    hival: u32 = 0,
    lookup: []const u8 = "",
    tint: ?*const Function = null,
    /// Separation /None (or DeviceN with only /None colorants): paints nothing.
    none: bool = false,

    pub const gray: ColorSpace = .{ .family = .gray, .n = 1 };
    pub const rgb: ColorSpace = .{ .family = .rgb, .n = 3 };
    pub const cmyk: ColorSpace = .{ .family = .cmyk, .n = 4 };
    pub const pattern: ColorSpace = .{ .family = .pattern, .n = 0 };

    /// The initial colour (ISO 32000-1 Table 74): black, or index 0, or
    /// tint 1.
    pub fn initialColor(cs: *const ColorSpace, out: []f32) void {
        @memset(out, 0);
        switch (cs.family) {
            .cmyk => if (out.len >= 4) {
                out[3] = 1;
            },
            .separation, .devicen => @memset(out[0..@min(out.len, cs.n)], 1),
            .lab => {},
            else => {},
        }
    }

    /// Convert to sRGB, components in 0..1.
    pub fn toRgb(cs: *const ColorSpace, c: []const f32) [3]f32 {
        return cs.toRgbDepth(c, 0);
    }

    fn toRgbDepth(cs: *const ColorSpace, c: []const f32, depth: usize) [3]f32 {
        const at = struct {
            fn f(v: []const f32, i: usize) f32 {
                return if (i < v.len) (if (std.math.isNan(v[i])) 0 else v[i]) else 0;
            }
        }.f;
        if (depth > 8) return .{ 0, 0, 0 };
        switch (cs.family) {
            .gray => {
                const g = clamp01(at(c, 0));
                return .{ g, g, g };
            },
            .rgb => return .{ clamp01(at(c, 0)), clamp01(at(c, 1)), clamp01(at(c, 2)) },
            .cmyk => return cmykToRgb(clamp01(at(c, 0)), clamp01(at(c, 1)), clamp01(at(c, 2)), clamp01(at(c, 3))),
            .cal_gray => {
                const a = clamp01(at(c, 0));
                const y = std.math.pow(f64, a, cs.gamma[0]);
                const xyz: [3]f64 = .{ cs.white[0] * y, cs.white[1] * y, cs.white[2] * y };
                return xyzToSrgb(xyz, cs.white);
            },
            .cal_rgb => {
                const a = std.math.pow(f64, clamp01(at(c, 0)), cs.gamma[0]);
                const b = std.math.pow(f64, clamp01(at(c, 1)), cs.gamma[1]);
                const cc = std.math.pow(f64, clamp01(at(c, 2)), cs.gamma[2]);
                const m = cs.matrix;
                const xyz: [3]f64 = .{
                    m[0] * a + m[3] * b + m[6] * cc,
                    m[1] * a + m[4] * b + m[7] * cc,
                    m[2] * a + m[5] * b + m[8] * cc,
                };
                return xyzToSrgb(xyz, cs.white);
            },
            .lab => {
                const l: f64 = std.math.clamp(at(c, 0), 0, 100);
                const a: f64 = std.math.clamp(at(c, 1), cs.lab_range[0], cs.lab_range[1]);
                const b: f64 = std.math.clamp(at(c, 2), cs.lab_range[2], cs.lab_range[3]);
                return xyzToSrgb(labToXyz(l, a, b, cs.white), cs.white);
            },
            .indexed => {
                const base = cs.base orelse return .{ 0, 0, 0 };
                const idx: u32 = @intFromFloat(std.math.clamp(@round(at(c, 0)), 0, @as(f32, @floatFromInt(cs.hival))));
                var comps: [max_components]f32 = undefined;
                const n = base.n;
                for (0..n) |k| {
                    const off = @as(usize, idx) * n + k;
                    const byte: f32 = if (off < cs.lookup.len) @floatFromInt(cs.lookup[off]) else 0;
                    comps[k] = if (base.family == .lab) labLookup(base, k, byte) else byte / 255;
                }
                return base.toRgbDepth(comps[0..n], depth + 1);
            },
            .separation, .devicen => {
                const alt = cs.base orelse return .{ 0, 0, 0 };
                const f = cs.tint orelse return .{ 0, 0, 0 };
                var in: [max_components]f64 = undefined;
                for (0..cs.n) |k| in[k] = at(c, k);
                var out: [max_components]f64 = @splat(0);
                f.eval(in[0..cs.n], out[0..@max(alt.n, 1)]);
                var comps: [max_components]f32 = undefined;
                for (0..alt.n) |k| comps[k] = @floatCast(out[k]);
                return alt.toRgbDepth(comps[0..alt.n], depth + 1);
            },
            .pattern => {
                if (cs.base) |b| return b.toRgbDepth(c, depth + 1);
                return .{ 0, 0, 0 };
            },
        }
    }

    /// Default /Decode range for component `k` of an image with `bpc` bits.
    pub fn decodeRange(cs: *const ColorSpace, k: usize, bpc: u32) [2]f32 {
        return switch (cs.family) {
            .indexed => .{ 0, @floatFromInt((@as(u32, 1) << @intCast(@min(bpc, 16))) - 1) },
            .lab => switch (k) {
                0 => .{ 0, 100 },
                1 => .{ @floatCast(cs.lab_range[0]), @floatCast(cs.lab_range[1]) },
                else => .{ @floatCast(cs.lab_range[2]), @floatCast(cs.lab_range[3]) },
            },
            else => .{ 0, 1 },
        };
    }
};

fn labLookup(base: *const ColorSpace, k: usize, byte: f32) f32 {
    const r = base.decodeRange(k, 8);
    return r[0] + byte / 255 * (r[1] - r[0]);
}

fn clamp01(v: anytype) @TypeOf(v) {
    return std.math.clamp(v, 0, 1);
}

// CMYK: sRGB of the 16 ink combinations, index c*8 + m*4 + y*2 + k.
const cmyk_corners = [16][3]f32{
    .{ 255, 255, 255 }, .{ 35, 31, 32 }, .{ 255, 242, 0 }, .{ 27, 26, 0 },
    .{ 236, 0, 140 },   .{ 35, 0, 0 },   .{ 237, 28, 36 }, .{ 34, 0, 0 },
    .{ 0, 174, 239 },   .{ 0, 14, 35 },  .{ 0, 166, 80 },  .{ 0, 18, 0 },
    .{ 46, 48, 146 },   .{ 0, 0, 1 },    .{ 54, 54, 57 },  .{ 0, 0, 0 },
};

pub fn cmykToRgb(c: f32, m: f32, y: f32, k: f32) [3]f32 {
    var out: [3]f32 = .{ 0, 0, 0 };
    const v = [4]f32{ c, m, y, k };
    for (cmyk_corners, 0..) |col, idx| {
        var w: f32 = 1;
        inline for (0..4) |bit| {
            const on = (idx >> (3 - bit)) & 1 == 1;
            w *= if (on) v[bit] else 1 - v[bit];
        }
        if (w == 0) continue;
        out[0] += w * col[0];
        out[1] += w * col[1];
        out[2] += w * col[2];
    }
    return .{ clamp01(out[0] / 255), clamp01(out[1] / 255), clamp01(out[2] / 255) };
}

const d65_white: [3]f64 = .{ 0.9505, 1.0, 1.089 };

fn labToXyz(l: f64, a: f64, b: f64, white: [3]f64) [3]f64 {
    const fy = (l + 16) / 116;
    const fx = fy + a / 500;
    const fz = fy - b / 200;
    const g = struct {
        fn f(x: f64) f64 {
            return if (x >= 6.0 / 29.0) x * x * x else 108.0 / 841.0 * (x - 4.0 / 29.0);
        }
    }.f;
    return .{ white[0] * g(fx), white[1] * g(fy), white[2] * g(fz) };
}

/// XYZ relative to `white` -> sRGB (Bradford adaptation to D65).
fn xyzToSrgb(xyz_in: [3]f64, white: [3]f64) [3]f32 {
    var xyz = xyz_in;
    // Normalize so the white point has Y = 1.
    if (white[1] > 0 and white[1] != 1) {
        for (&xyz) |*v| v.* /= white[1];
    }
    const wn: [3]f64 = if (white[1] > 0) .{ white[0] / white[1], 1, white[2] / white[1] } else d65_white;
    xyz = bradford(xyz, wn, d65_white);
    const r = 3.2406 * xyz[0] - 1.5372 * xyz[1] - 0.4986 * xyz[2];
    const g = -0.9689 * xyz[0] + 1.8758 * xyz[1] + 0.0415 * xyz[2];
    const b = 0.0557 * xyz[0] - 0.2040 * xyz[1] + 1.0570 * xyz[2];
    return .{ srgbGamma(r), srgbGamma(g), srgbGamma(b) };
}

fn srgbGamma(v: f64) f32 {
    const c = std.math.clamp(v, 0, 1);
    const e = if (c <= 0.0031308) 12.92 * c else 1.055 * std.math.pow(f64, c, 1.0 / 2.4) - 0.055;
    return @floatCast(std.math.clamp(e, 0, 1));
}

fn bradford(xyz: [3]f64, src: [3]f64, dst: [3]f64) [3]f64 {
    if (@abs(src[0] - dst[0]) < 1e-4 and @abs(src[2] - dst[2]) < 1e-4) return xyz;
    const m = [9]f64{ 0.8951, 0.2664, -0.1614, -0.7502, 1.7135, 0.0367, 0.0389, -0.0685, 1.0296 };
    const mi = [9]f64{ 0.9869929, -0.1470543, 0.1599627, 0.4323053, 0.5183603, 0.0492912, -0.0085287, 0.0400428, 0.9684867 };
    const mv = struct {
        fn f(mat: [9]f64, v: [3]f64) [3]f64 {
            return .{
                mat[0] * v[0] + mat[1] * v[1] + mat[2] * v[2],
                mat[3] * v[0] + mat[4] * v[1] + mat[5] * v[2],
                mat[6] * v[0] + mat[7] * v[1] + mat[8] * v[2],
            };
        }
    }.f;
    const s = mv(m, src);
    const d = mv(m, dst);
    var cone = mv(m, xyz);
    for (0..3) |i| cone[i] *= if (s[i] != 0) d[i] / s[i] else 1;
    return mv(mi, cone);
}

// Loading

/// Resolve a colour space operand (a name or an array) against the
/// /ColorSpace resources. Results are allocated from `arena`.
pub fn load(doc: *Document, arena: Allocator, o: Object, resources: ?*const Dict) Error!*const ColorSpace {
    return loadDepth(doc, arena, o, resources, 0);
}

fn loadDepth(doc: *Document, arena: Allocator, o_in: Object, resources: ?*const Dict, depth: usize) Error!*const ColorSpace {
    if (depth > 8) return error.InvalidColorSpace;
    const o = try doc.resolve(o_in);
    switch (o) {
        .name => |n| {
            if (deviceByName(n)) |cs| return cs;
            if (std.mem.eql(u8, n, "Pattern")) return &ColorSpace.pattern;
            // Named resource.
            if (resources) |res| {
                if (try doc.getDict(res, "ColorSpace")) |csd| {
                    if (csd.get(n)) |v| return loadDepth(doc, arena, v, null, depth + 1);
                }
            }
            return error.InvalidColorSpace;
        },
        .array => |arr| {
            if (arr.items.len == 0) return error.InvalidColorSpace;
            const fam = (try doc.resolve(arr.items[0])).asName() orelse return error.InvalidColorSpace;
            const arg = struct {
                fn f(d: *Document, a: *object.Array, i: usize) Error!?Object {
                    if (i >= a.items.len) return null;
                    return try d.resolve(a.items[i]);
                }
            }.f;
            if (arr.items.len == 1) {
                if (deviceByName(fam)) |cs| return cs;
                if (std.mem.eql(u8, fam, "Pattern")) return &ColorSpace.pattern;
            }
            const cs = try arena.create(ColorSpace);
            if (std.mem.eql(u8, fam, "CalGray") or std.mem.eql(u8, fam, "CalRGB") or std.mem.eql(u8, fam, "Lab")) {
                const d = ((try arg(doc, arr, 1)) orelse return error.InvalidColorSpace).asDict() orelse return error.InvalidColorSpace;
                const is_gray = std.mem.eql(u8, fam, "CalGray");
                const is_lab = std.mem.eql(u8, fam, "Lab");
                cs.* = .{ .family = if (is_gray) .cal_gray else if (is_lab) .lab else .cal_rgb, .n = if (is_gray) 1 else 3 };
                if (try numbers(doc, d, "WhitePoint", 3)) |w| {
                    if (w[1] > 0) cs.white = w[0..3].*;
                }
                if (is_gray) {
                    if (try doc.getNumber(d, "Gamma")) |g| {
                        if (g > 0) cs.gamma = .{ g, g, g };
                    }
                } else if (!is_lab) {
                    if (try numbers(doc, d, "Gamma", 3)) |g| cs.gamma = g[0..3].*;
                    if (try numbers(doc, d, "Matrix", 9)) |m| cs.matrix = m[0..9].*;
                } else {
                    if (try numbers(doc, d, "Range", 4)) |r| cs.lab_range = r[0..4].*;
                }
                return cs;
            }
            if (std.mem.eql(u8, fam, "ICCBased")) {
                const s = ((try arg(doc, arr, 1)) orelse return error.InvalidColorSpace).asDict() orelse return error.InvalidColorSpace;
                if (s.get("Alternate")) |alt| {
                    if (loadDepth(doc, arena, alt, resources, depth + 1)) |a| return a else |_| {}
                }
                const n = (try doc.getInt(s, "N")) orelse 3;
                return switch (n) {
                    1 => &ColorSpace.gray,
                    4 => &ColorSpace.cmyk,
                    else => &ColorSpace.rgb,
                };
            }
            if (std.mem.eql(u8, fam, "Indexed") or std.mem.eql(u8, fam, "I")) {
                const base = try loadDepth(doc, arena, (try arg(doc, arr, 1)) orelse return error.InvalidColorSpace, resources, depth + 1);
                if (base.family == .indexed or base.family == .pattern or base.n == 0) return error.InvalidColorSpace;
                const hival_i = ((try arg(doc, arr, 2)) orelse return error.InvalidColorSpace).asInt() orelse return error.InvalidColorSpace;
                const hival: u32 = @intCast(std.math.clamp(hival_i, 0, 255));
                const lk = (try arg(doc, arr, 3)) orelse return error.InvalidColorSpace;
                const lookup: []const u8 = switch (lk) {
                    .string => |s| s.bytes,
                    .stream => |s| doc.decodeStream(s) catch return error.InvalidColorSpace,
                    else => return error.InvalidColorSpace,
                };
                cs.* = .{ .family = .indexed, .n = 1, .base = base, .hival = hival, .lookup = lookup };
                return cs;
            }
            if (std.mem.eql(u8, fam, "Separation") or std.mem.eql(u8, fam, "DeviceN")) {
                const is_sep = std.mem.eql(u8, fam, "Separation");
                const names = (try arg(doc, arr, 1)) orelse return error.InvalidColorSpace;
                var n: usize = 1;
                var none = false;
                if (is_sep) {
                    none = names.isName("None");
                } else {
                    const na = names.asArray() orelse return error.InvalidColorSpace;
                    n = na.items.len;
                    if (n == 0 or n > max_components) return error.InvalidColorSpace;
                    none = true;
                    for (na.items) |it| {
                        if (!(try doc.resolve(it)).isName("None")) none = false;
                    }
                }
                const alt = try loadDepth(doc, arena, (try arg(doc, arr, 2)) orelse return error.InvalidColorSpace, resources, depth + 1);
                if (alt.family == .pattern or alt.n == 0) return error.InvalidColorSpace;
                const tint = function.load(doc, arena, (try arg(doc, arr, 3)) orelse return error.InvalidColorSpace) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidColorSpace,
                };
                cs.* = .{ .family = if (is_sep) .separation else .devicen, .n = n, .base = alt, .tint = tint, .none = none };
                return cs;
            }
            if (std.mem.eql(u8, fam, "Pattern")) {
                const base = try loadDepth(doc, arena, (try arg(doc, arr, 1)) orelse return error.InvalidColorSpace, resources, depth + 1);
                cs.* = .{ .family = .pattern, .n = base.n, .base = base };
                return cs;
            }
            if (deviceByName(fam)) |d| return d;
            return error.InvalidColorSpace;
        },
        else => return error.InvalidColorSpace,
    }
}

fn deviceByName(n: []const u8) ?*const ColorSpace {
    const eql = std.mem.eql;
    if (eql(u8, n, "DeviceGray") or eql(u8, n, "G") or eql(u8, n, "CalGray")) return &ColorSpace.gray;
    if (eql(u8, n, "DeviceRGB") or eql(u8, n, "RGB") or eql(u8, n, "CalRGB")) return &ColorSpace.rgb;
    if (eql(u8, n, "DeviceCMYK") or eql(u8, n, "CMYK") or eql(u8, n, "CalCMYK")) return &ColorSpace.cmyk;
    return null;
}

fn numbers(doc: *Document, d: *const Dict, key: []const u8, comptime n: usize) Error!?[n]f64 {
    const arr = (try doc.getArray(d, key)) orelse return null;
    if (arr.items.len < n) return null;
    var out: [n]f64 = undefined;
    for (0..n) |i| out[i] = (try doc.resolve(arr.items[i])).asNumber() orelse return null;
    return out;
}

const testing = std.testing;

test "device and CIE conversions" {
    const white = ColorSpace.cmyk.toRgb(&.{ 0, 0, 0, 0 });
    try testing.expectEqual([3]f32{ 1, 1, 1 }, white);
    const black = ColorSpace.cmyk.toRgb(&.{ 0, 0, 0, 1 });
    try testing.expect(black[0] < 0.2);
    const cyan = ColorSpace.cmyk.toRgb(&.{ 1, 0, 0, 0 });
    try testing.expect(cyan[0] < 0.01 and cyan[2] > 0.9);
    // Lab white and mid gray.
    const lab: ColorSpace = .{ .family = .lab, .n = 3, .white = .{ 0.9505, 1, 1.089 } };
    const lw = lab.toRgb(&.{ 100, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 1), lw[0], 0.01);
    const lg = lab.toRgb(&.{ 50, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 0.466), lg[1], 0.01);
    // CalGray with gamma 2.2 at 0.5 is close to sRGB 0.5.
    const cg: ColorSpace = .{ .family = .cal_gray, .n = 1, .gamma = .{ 2.2, 2.2, 2.2 } };
    try testing.expectApproxEqAbs(@as(f32, 0.5), cg.toRgb(&.{0.5})[0], 0.03);
}

test "indexed and separation" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const idx: ColorSpace = .{ .family = .indexed, .n = 1, .base = &ColorSpace.rgb, .hival = 1, .lookup = "\xff\x00\x00\x00\x00\xff" };
    try testing.expectEqual([3]f32{ 0, 0, 1 }, idx.toRgb(&.{1}));
    try testing.expectEqual([3]f32{ 0, 0, 1 }, idx.toRgb(&.{7})); // clamped to hival
    const a = arena.allocator();
    const f = try a.create(Function);
    const dom = try a.alloc([2]f64, 1);
    dom[0] = .{ 0, 1 };
    const c0 = try a.dupe(f64, &.{ 0, 0, 0, 0 });
    const c1 = try a.dupe(f64, &.{ 0, 1, 1, 0 });
    f.* = .{ .n_in = 1, .n_out = 4, .domain = dom, .kind = .{ .exponential = .{ .c0 = c0, .c1 = c1, .n = 1 } } };
    const sep: ColorSpace = .{ .family = .separation, .n = 1, .base = &ColorSpace.cmyk, .tint = f };
    const red = sep.toRgb(&.{1});
    try testing.expect(red[0] > 0.9 and red[1] < 0.15);
}
