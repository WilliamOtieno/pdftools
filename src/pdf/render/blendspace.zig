//! Blending colour spaces of transparency groups (ISO 32000-2 11.3.4,
//! 11.4.7, 11.6.6, 11.7.2).
//!
//! A group blends in its /CS: DeviceGray, DeviceRGB, DeviceCMYK (subject to
//! the Default* spaces and the output intent), CalGray, CalRGB, or an
//! ICCBased space with 1, 3 or 4 components. DeviceRGB is sRGB here, the
//! space of the page, so groups in it need no conversions. Colours painted
//! into a group are converted into its space: unchanged when they are
//! already in it (also through Indexed lookups and the alternate spaces of
//! Separation and DeviceN), DeviceGray into DeviceCMYK as black only (the
//! device conversion of ISO 32000-1 10.3.3, which Ghostscript also uses),
//! everything else through sRGB and the inverse conversions of color.zig. A
//! group's result is converted to its parent's space the same way.
//!
//! Per-pixel conversions from sRGB (images, shadings and patterns that
//! can't produce the group's colours directly) use a 17x17x17 grid with
//! trilinear interpolation, built on first use; solid colours are converted
//! exactly.
const std = @import("std");
const Allocator = std.mem.Allocator;
const color = @import("color.zig");
const ColorSpace = color.ColorSpace;
const icc = color.icc;

const grid_points = 17;

pub const Space = struct {
    /// The colour space (DeviceRGB for sRGB).
    cs: *const ColorSpace,
    /// Colour components: 1, 3 or 4.
    n: u8,
    /// CMYK-like: separable blend modes work on complements, and white is
    /// all zeros.
    subtractive: bool,
    /// DeviceRGB: the page's own space; nothing to convert.
    srgb: bool,
    /// sRGB -> this space for per-pixel conversions (see `ensureGrid`).
    grid: ?[]const [4]f32 = null,
    /// ICC spaces: the image table for converting back to sRGB.
    table: ?*const icc.Table = null,

    pub const srgb_space: Space = .{ .cs = &ColorSpace.rgb, .n = 3, .subtractive = false, .srgb = true };

    /// The blending space of a colour space, or null for spaces that can't
    /// be one (Lab, Indexed, Pattern, Separation, DeviceN, ICC profiles
    /// of Lab data or with 2 or more than 4 components).
    pub fn init(cs: *const ColorSpace) ?Space {
        return switch (cs.family) {
            .gray, .cal_gray => .{ .cs = cs, .n = 1, .subtractive = false, .srgb = false },
            .rgb => .{ .cs = cs, .n = 3, .subtractive = false, .srgb = true },
            .cal_rgb => .{ .cs = cs, .n = 3, .subtractive = false, .srgb = false },
            .cmyk => .{ .cs = cs, .n = 4, .subtractive = true, .srgb = false },
            .icc => blk: {
                const s = cs.icc orelse break :blk null;
                const sp = &s.profile.space;
                if (std.mem.eql(u8, sp, "Lab ") or std.mem.eql(u8, sp, "Luv ") or std.mem.eql(u8, sp, "HSV ") or
                    std.mem.eql(u8, sp, "HLS ") or std.mem.eql(u8, sp, "Yxy ") or std.mem.eql(u8, sp, "YCbr") or
                    std.mem.eql(u8, sp, "XYZ ")) break :blk null;
                break :blk switch (cs.n) {
                    1, 3, 4 => .{ .cs = cs, .n = @intCast(cs.n), .subtractive = cs.n == 4 or std.mem.eql(u8, sp, "CMY "), .srgb = false },
                    else => null,
                };
            },
            else => null,
        };
    }

    pub fn same(a: *const Space, b: *const Space) bool {
        if (a.srgb and b.srgb) return true;
        return a.cs.sameAs(b.cs);
    }

    /// White (the medium): all ones, or all zeros in subtractive spaces.
    pub fn white(s: *const Space) [4]f32 {
        return if (s.subtractive) .{ 0, 0, 0, 0 } else .{ 1, 1, 1, 1 };
    }

    /// Black: the default backdrop of a luminosity soft mask.
    pub fn black(s: *const Space) [4]f32 {
        return if (s.subtractive) (if (s.n == 4) .{ 0, 0, 0, 1 } else .{ 1, 1, 1, 0 }) else .{ 0, 0, 0, 0 };
    }

    /// The colour `comps` of `src` in this space, converted exactly.
    pub fn fromColor(s: *const Space, src: *const ColorSpace, comps: []const f32, intent: color.Intent) [4]f32 {
        return s.convert(src, comps, intent, false);
    }

    /// `fromColor` for per-pixel use: conversions through sRGB use the
    /// grid when `ensureGrid` has built one.
    pub fn fromColorFast(s: *const Space, src: *const ColorSpace, comps: []const f32, intent: color.Intent) [4]f32 {
        return s.convert(src, comps, intent, true);
    }

    fn convert(s: *const Space, src_in: *const ColorSpace, comps_in: []const f32, intent: color.Intent, fast: bool) [4]f32 {
        var buf: [2][color.max_components]f32 = undefined;
        var src = src_in;
        var comps = comps_in;
        var which: usize = 0;
        for (0..8) |_| {
            if (src.sameAs(s.cs)) {
                var out: [4]f32 = .{ 0, 0, 0, 0 };
                for (0..s.n) |k| out[k] = if (k < comps.len) unit(comps[k]) else 0;
                return out;
            }
            const base = src.underlying(comps, &buf[which]) orelse break;
            comps = buf[which][0..base.n];
            which ^= 1;
            src = base;
        }
        // DeviceGray into DeviceCMYK: black only.
        const dst_dev = s.cs.device orelse s.cs.family;
        const src_dev = src.device orelse src.family;
        if (dst_dev == .cmyk and s.n == 4 and src_dev == .gray and src.n == 1) {
            return .{ 0, 0, 0, 1 - unit(if (comps.len > 0) comps[0] else 0) };
        }
        const rgb = src.toRgbIntent(comps, intent);
        return if (fast) s.fromSrgbFast(rgb) else s.fromSrgb(rgb);
    }

    /// sRGB -> this space, exactly.
    pub fn fromSrgb(s: *const Space, rgb: [3]f32) [4]f32 {
        if (s.srgb) return .{ unit(rgb[0]), unit(rgb[1]), unit(rgb[2]), 0 };
        return s.cs.fromSrgb(rgb, .relative);
    }

    /// sRGB -> this space through the grid (or exactly without one).
    pub fn fromSrgbFast(s: *const Space, rgb: [3]f32) [4]f32 {
        const g = s.grid orelse return s.fromSrgb(rgb);
        var pos: [3]f32 = undefined;
        var idx: [3]usize = undefined;
        var frac: [3]f32 = undefined;
        for (0..3) |k| {
            pos[k] = unit(rgb[k]) * (grid_points - 1);
            idx[k] = @min(grid_points - 2, @as(usize, @intFromFloat(pos[k])));
            frac[k] = pos[k] - @as(f32, @floatFromInt(idx[k]));
        }
        var out: [4]f32 = .{ 0, 0, 0, 0 };
        inline for (0..8) |corner| {
            const dr = corner >> 2 & 1;
            const dg = corner >> 1 & 1;
            const db = corner & 1;
            const w = (if (dr == 1) frac[0] else 1 - frac[0]) * (if (dg == 1) frac[1] else 1 - frac[1]) * (if (db == 1) frac[2] else 1 - frac[2]);
            const e = g[((idx[0] + dr) * grid_points + idx[1] + dg) * grid_points + idx[2] + db];
            for (0..4) |k| out[k] += w * e[k];
        }
        return out;
    }

    /// Build the sRGB -> space grid in `arena` (spaces other than sRGB and
    /// DeviceGray, whose conversion is a formula).
    pub fn ensureGrid(s: *Space, arena: Allocator) Allocator.Error!void {
        if (s.grid != null or s.srgb or s.cs.family == .gray) return;
        const g = try arena.alloc([4]f32, grid_points * grid_points * grid_points);
        for (0..grid_points) |r| for (0..grid_points) |gi| for (0..grid_points) |b| {
            const rgb: [3]f32 = .{
                @as(f32, @floatFromInt(r)) / (grid_points - 1),
                @as(f32, @floatFromInt(gi)) / (grid_points - 1),
                @as(f32, @floatFromInt(b)) / (grid_points - 1),
            };
            g[(r * grid_points + gi) * grid_points + b] = s.fromSrgb(rgb);
        };
        s.grid = g;
    }

    /// Components of this space -> sRGB.
    pub fn toSrgb(s: *const Space, comps: []const f32) [3]f32 {
        if (s.srgb) return .{ unit(comps[0]), unit(comps[1]), unit(comps[2]) };
        if (s.table) |t| {
            var v: [4]f32 = undefined;
            const sp = s.cs.icc.?;
            for (0..s.n) |k| v[k] = sp.normaliseOne(k, comps[k]);
            const b = t.lookup(v[0..s.n]);
            return .{ @as(f32, @floatFromInt(b[0])) / 255, @as(f32, @floatFromInt(b[1])) / 255, @as(f32, @floatFromInt(b[2])) / 255 };
        }
        return s.cs.toRgbIntent(comps[0..s.n], .relative);
    }

    /// The colour `comps` of `src` (another blending space) in this one.
    pub fn fromSpace(s: *const Space, src: *const Space, comps: []const f32) [4]f32 {
        if (s.same(src)) {
            var out: [4]f32 = .{ 0, 0, 0, 0 };
            for (0..s.n) |k| out[k] = comps[k];
            return out;
        }
        const dst_dev = s.cs.device orelse s.cs.family;
        const src_dev = src.cs.device orelse src.cs.family;
        if (dst_dev == .cmyk and s.n == 4 and src_dev == .gray and src.n == 1) return .{ 0, 0, 0, 1 - unit(comps[0]) };
        return s.fromSrgbFast(src.toSrgb(comps));
    }

    /// Soft mask luminosity of a colour of this space.
    pub fn luminosity(s: *const Space, comps: []const f32) f32 {
        return s.cs.luminosity(comps[0..s.n]);
    }
};

fn unit(v: f32) f32 {
    if (!(v > 0)) return 0;
    return if (v > 1) 1 else v;
}

const testing = std.testing;

test "round trips through the blending spaces" {
    const greys = [_]f32{ 0, 0.25, 0.5, 0.75, 1 };
    const cmyk = Space.init(&ColorSpace.cmyk).?;
    const gray = Space.init(&ColorSpace.gray).?;
    try testing.expect(cmyk.subtractive and cmyk.n == 4 and !cmyk.srgb);
    for (greys) |v| {
        const rgb: [3]f32 = .{ v, v, v };
        // sRGB -> DeviceCMYK -> sRGB keeps the colour.
        const c = cmyk.fromSrgb(rgb);
        const back = cmyk.toSrgb(&c);
        if (v > 0.02) for (0..3) |k| try testing.expectApproxEqAbs(v, back[k], 0.01);
        // Greys keep their value in DeviceGray.
        try testing.expectApproxEqAbs(v, gray.fromSrgb(rgb)[0], 0.002);
    }
    // Black generation: none for light colours, most of it for black.
    try testing.expectEqual(@as(f32, 0), cmyk.fromSrgb(.{ 0.8, 0.8, 0.8 })[3]);
    try testing.expect(cmyk.fromSrgb(.{ 0, 0, 0 })[3] > 0.85);
    // Red is magenta and yellow.
    const red = cmyk.fromSrgb(.{ 1, 0, 0 });
    try testing.expect(red[0] < 0.02 and red[1] > 0.98 and red[2] > 0.98 and red[3] == 0);
    // DeviceGray paints black only into DeviceCMYK; CMYK stays CMYK.
    const k = cmyk.fromColor(&ColorSpace.gray, &.{0.25}, .relative);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0, 0.75 }, &k);
    try testing.expectEqualSlices(f32, &.{ 0.1, 0.2, 0.3, 0.4 }, &cmyk.fromColor(&ColorSpace.cmyk, &.{ 0.1, 0.2, 0.3, 0.4 }, .relative));
    // Through an Indexed lookup.
    const idx: ColorSpace = .{ .family = .indexed, .n = 1, .base = &ColorSpace.cmyk, .hival = 0, .lookup = "\x00\x33\x66\xff" };
    const via = cmyk.fromColor(&idx, &.{0}, .relative);
    try testing.expectApproxEqAbs(@as(f32, 0.2), via[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), via[3], 1e-6);
    // The grid stays close to the exact conversion.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var gc = cmyk;
    try gc.ensureGrid(arena.allocator());
    const p: [3]f32 = .{ 0.3, 0.6, 0.45 };
    const exact = gc.toSrgb(&gc.fromSrgb(p));
    const fast = gc.toSrgb(&gc.fromSrgbFast(p));
    for (0..3) |i| try testing.expectApproxEqAbs(exact[i], fast[i], 0.02);
}

test "CIE-based blending spaces" {
    const cg: ColorSpace = .{ .family = .cal_gray, .n = 1, .gamma = .{ 2.2, 2.2, 2.2 } };
    const s = Space.init(&cg).?;
    const g = s.fromSrgb(.{ 0.5, 0.5, 0.5 });
    try testing.expectApproxEqAbs(@as(f32, 0.5), s.toSrgb(&g)[0], 0.01);
    // Luminosity is Y: 0.5 in a gamma 2.2 space is about 0.22.
    try testing.expectApproxEqAbs(@as(f32, 0.2176), s.luminosity(&.{0.5}), 0.001);
    const cr: ColorSpace = .{ .family = .cal_rgb, .n = 3, .gamma = .{ 1.8, 1.8, 1.8 }, .matrix = .{ 0.4497, 0.2446, 0.0252, 0.3163, 0.6720, 0.1412, 0.1845, 0.0833, 0.9227 }, .white = .{ 0.9505, 1, 1.089 } };
    const r = Space.init(&cr).?;
    const c = r.fromSrgb(.{ 0.8, 0.3, 0.1 });
    const back = r.toSrgb(&c);
    try testing.expectApproxEqAbs(@as(f32, 0.8), back[0], 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.3), back[1], 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.1), back[2], 0.01);
    // Device luminosity formulas.
    const cmyk = Space.init(&ColorSpace.cmyk).?;
    try testing.expectApproxEqAbs(@as(f32, 0.5), cmyk.luminosity(&.{ 0, 0, 0, 0.5 }), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.7), cmyk.luminosity(&.{ 1, 0, 0, 0 }), 1e-6);
    const rgb = Space.srgb_space;
    try testing.expectApproxEqAbs(@as(f32, 0.59), rgb.luminosity(&.{ 0, 1, 0 }), 1e-6);
    // Lab can't be a blending space.
    const lab: ColorSpace = .{ .family = .lab, .n = 3 };
    try testing.expect(Space.init(&lab) == null);
}
