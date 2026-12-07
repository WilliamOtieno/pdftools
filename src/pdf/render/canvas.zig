//! Pixel buffers and compositing.
//!
//! A `Bitmap` holds premultiplied RGBA8 pixels for a rectangle of device
//! space (the page, or the bounds of a transparency group). Painting goes
//! row by row: the rasterizer delivers coverage, a `Source` supplies colour
//! (a solid colour, or a shader for images, shadings and patterns), and
//! `paintRow` combines coverage, clip mask, soft mask and constant alpha
//! and blends into the bitmap with one of the PDF blend modes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const raster = @import("raster.zig");
const IRect = raster.IRect;
const Mask = raster.Mask;
const mul255 = raster.mul255;

/// Non-premultiplied RGBA colour.
pub const Rgba = [4]u8;

pub const BlendMode = enum {
    normal,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    color_dodge,
    color_burn,
    hard_light,
    soft_light,
    difference,
    exclusion,
    hue,
    saturation,
    color,
    luminosity,

    pub fn fromName(n: []const u8) ?BlendMode {
        const map = .{
            .{ "Normal", .normal },        .{ "Compatible", .normal },      .{ "Multiply", .multiply },
            .{ "Screen", .screen },        .{ "Overlay", .overlay },        .{ "Darken", .darken },
            .{ "Lighten", .lighten },      .{ "ColorDodge", .color_dodge }, .{ "ColorBurn", .color_burn },
            .{ "HardLight", .hard_light }, .{ "SoftLight", .soft_light },   .{ "Difference", .difference },
            .{ "Exclusion", .exclusion },  .{ "Hue", .hue },                .{ "Saturation", .saturation },
            .{ "Color", .color },          .{ "Luminosity", .luminosity },
        };
        inline for (map) |m| if (std.mem.eql(u8, n, m[0])) return m[1];
        return null;
    }

    pub fn isSeparable(b: BlendMode) bool {
        return switch (b) {
            .hue, .saturation, .color, .luminosity => false,
            else => true,
        };
    }
};

pub const Bitmap = struct {
    /// Device rectangle covered by the pixels.
    rect: IRect,
    /// Premultiplied RGBA, rows top to bottom.
    data: []u8,

    pub fn init(gpa: Allocator, rect: IRect) Allocator.Error!Bitmap {
        const data = try gpa.alloc(u8, rect.width() * rect.height() * 4);
        @memset(data, 0);
        return .{ .rect = rect, .data = data };
    }

    pub fn deinit(b: *Bitmap, gpa: Allocator) void {
        gpa.free(b.data);
        b.* = undefined;
    }

    pub fn fill(b: *Bitmap, c: Rgba) void {
        const p = premul(c);
        var i: usize = 0;
        while (i < b.data.len) : (i += 4) @memcpy(b.data[i..][0..4], &p);
    }

    pub fn width(b: *const Bitmap) usize {
        return b.rect.width();
    }

    pub fn height(b: *const Bitmap) usize {
        return b.rect.height();
    }

    /// Pixel slice of device row `y` from device x `x0` for `n` pixels;
    /// the caller guarantees the range is inside `rect`.
    pub fn rowPtr(b: *Bitmap, y: i32, x0: i32, n: usize) []u8 {
        const w = b.rect.width();
        const off = (@as(usize, @intCast(y - b.rect.y0)) * w + @as(usize, @intCast(x0 - b.rect.x0))) * 4;
        return b.data[off..][0 .. n * 4];
    }
};

pub fn premul(c: Rgba) [4]u8 {
    const a: u32 = c[3];
    return .{ @intCast(mul255(c[0], a)), @intCast(mul255(c[1], a)), @intCast(mul255(c[2], a)), c[3] };
}

/// Fills `out` with the colour of pixels (x0 + i, y), non-premultiplied.
pub const Shader = struct {
    ctx: *const anyopaque,
    shadeFn: *const fn (ctx: *const anyopaque, y: i32, x0: i32, out: []Rgba) void,

    pub fn shade(s: Shader, y: i32, x0: i32, out: []Rgba) void {
        s.shadeFn(s.ctx, y, x0, out);
    }
};

pub const Source = union(enum) {
    solid: Rgba,
    shader: Shader,
};

/// Everything that modulates a paint operation besides coverage.
pub const PaintState = struct {
    /// Constant alpha (CA / ca), 0..255.
    alpha: u8 = 255,
    blend: BlendMode = .normal,
    clip: ?*const Mask = null,
    soft_mask: ?*const SoftMask = null,
};

/// A soft mask in device space: values inside `mask.rect`, `outside`
/// elsewhere (the backdrop luminosity of a luminosity mask).
pub const SoftMask = struct {
    mask: Mask,
    outside: u8 = 0,

    pub fn at(s: *const SoftMask, x: i32, y: i32) u8 {
        const r = s.mask.rect;
        if (x < r.x0 or x >= r.x1 or y < r.y0 or y >= r.y1) return s.outside;
        return s.mask.data[@as(usize, @intCast(y - r.y0)) * r.width() + @as(usize, @intCast(x - r.x0))];
    }
};

/// Scratch buffers for painting rows.
pub const Painter = struct {
    gpa: Allocator,
    colors: std.ArrayList(Rgba) = .empty,
    alpha: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator) Painter {
        return .{ .gpa = gpa };
    }

    pub fn deinit(p: *Painter) void {
        p.colors.deinit(p.gpa);
        p.alpha.deinit(p.gpa);
    }

    /// Paint one row of coverage `cov` starting at device (x0, y).
    pub fn paintRow(p: *Painter, dst: *Bitmap, y: i32, x0_in: i32, cov_in: []const u8, src: Source, st: PaintState) Allocator.Error!void {
        if (y < dst.rect.y0 or y >= dst.rect.y1) return;
        var x0 = x0_in;
        var cov = cov_in;
        // Clip to the bitmap.
        if (x0 < dst.rect.x0) {
            const skip: usize = @intCast(dst.rect.x0 - x0);
            if (skip >= cov.len) return;
            cov = cov[skip..];
            x0 = dst.rect.x0;
        }
        const max_len: i64 = @as(i64, dst.rect.x1) - x0;
        if (max_len <= 0) return;
        if (cov.len > max_len) cov = cov[0..@intCast(max_len)];
        const n = cov.len;
        if (n == 0) return;

        // Effective alpha per pixel: coverage x clip x soft mask x constant.
        try p.alpha.resize(p.gpa, n);
        const a = p.alpha.items;
        @memcpy(a, cov);
        if (st.clip) |m| {
            const mrow = try p.gpa.alloc(u8, n);
            defer p.gpa.free(mrow);
            m.rowSlice(y, x0, mrow);
            for (a, mrow) |*v, mv| v.* = @intCast(mul255(v.*, mv));
        }
        if (st.soft_mask) |sm| {
            for (a, 0..) |*v, i| v.* = @intCast(mul255(v.*, sm.at(x0 + @as(i32, @intCast(i)), y)));
        }
        if (st.alpha != 255) {
            for (a) |*v| v.* = @intCast(mul255(v.*, st.alpha));
        }
        const row = dst.rowPtr(y, x0, n);
        switch (src) {
            .solid => |c| {
                if (st.blend == .normal) {
                    solidNormal(row, a, c);
                } else {
                    for (0..n) |i| blendPixel(row[i * 4 ..][0..4], c, a[i], st.blend);
                }
            },
            .shader => |sh| {
                try p.colors.resize(p.gpa, n);
                const cols = p.colors.items;
                sh.shade(y, x0, cols);
                if (st.blend == .normal) {
                    for (0..n) |i| {
                        if (a[i] == 0) continue;
                        normalPixel(row[i * 4 ..][0..4], cols[i], a[i]);
                    }
                } else {
                    for (0..n) |i| blendPixel(row[i * 4 ..][0..4], cols[i], a[i], st.blend);
                }
            },
        }
    }
};

fn solidNormal(row: []u8, a: []const u8, c: Rgba) void {
    if (c[3] == 255) {
        const full: [4]u8 = c;
        for (a, 0..) |av, i| {
            if (av == 0) continue;
            const px = row[i * 4 ..][0..4];
            if (av == 255) {
                px.* = full;
            } else {
                normalPixel(px, c, av);
            }
        }
    } else {
        for (a, 0..) |av, i| {
            if (av == 0) continue;
            normalPixel(row[i * 4 ..][0..4], c, av);
        }
    }
}

/// Source-over with source colour `c` (non-premultiplied, its own alpha)
/// at extra opacity `a`.
inline fn normalPixel(px: *[4]u8, c: Rgba, a: u8) void {
    const sa = mul255(c[3], a);
    if (sa == 0) return;
    const inv = 255 - sa;
    inline for (0..3) |k| {
        px[k] = @intCast(mul255(c[k], sa) + mul255(px[k], inv));
    }
    px[3] = @intCast(sa + mul255(px[3], inv));
}

/// General blend (PDF 11.3.5, with premultiplied backdrop):
///   co = cs·(1 − ab) + cb·(1 − as) + as·ab·B(Cb, Cs)
fn blendPixel(px: *[4]u8, c: Rgba, a: u8, mode: BlendMode) void {
    const sa_i = mul255(c[3], a);
    if (sa_i == 0) return;
    if (mode == .normal) return normalPixel(px, c, a);
    const sa: f32 = @as(f32, @floatFromInt(sa_i)) / 255;
    const ba: f32 = @as(f32, @floatFromInt(px[3])) / 255;
    var cb: [3]f32 = undefined;
    var cs: [3]f32 = undefined;
    for (0..3) |k| {
        cb[k] = if (px[3] == 0) 0 else @as(f32, @floatFromInt(px[k])) / @as(f32, @floatFromInt(px[3]));
        cs[k] = @as(f32, @floatFromInt(c[k])) / 255;
    }
    const b = blendColors(mode, cb, cs);
    const ra = sa + ba - sa * ba;
    for (0..3) |k| {
        const cbp = @as(f32, @floatFromInt(px[k])) / 255; // premultiplied backdrop
        const co = cs[k] * sa * (1 - ba) + cbp * (1 - sa) + sa * ba * b[k];
        px[k] = toByte(co);
    }
    px[3] = toByte(ra);
}

fn toByte(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v * 255 + 0.5, 0, 255));
}

/// B(cb, cs) for all blend modes, colours in 0..1.
pub fn blendColors(mode: BlendMode, cb: [3]f32, cs: [3]f32) [3]f32 {
    var out: [3]f32 = undefined;
    if (mode.isSeparable()) {
        for (0..3) |k| out[k] = blendSep(mode, cb[k], cs[k]);
        return out;
    }
    return switch (mode) {
        .hue => setLum(setSat(cs, sat(cb)), lum(cb)),
        .saturation => setLum(setSat(cb, sat(cs)), lum(cb)),
        .color => setLum(cs, lum(cb)),
        .luminosity => setLum(cb, lum(cs)),
        else => cs,
    };
}

fn blendSep(mode: BlendMode, cb: f32, cs: f32) f32 {
    return switch (mode) {
        .normal => cs,
        .multiply => cb * cs,
        .screen => cb + cs - cb * cs,
        .overlay => blendSep(.hard_light, cs, cb),
        .darken => @min(cb, cs),
        .lighten => @max(cb, cs),
        .color_dodge => if (cb == 0) 0 else if (cs >= 1) 1 else @min(1, cb / (1 - cs)),
        .color_burn => if (cb >= 1) 1 else if (cs <= 0) 0 else 1 - @min(1, (1 - cb) / cs),
        .hard_light => if (cs <= 0.5) cb * 2 * cs else blendSep(.screen, cb, 2 * cs - 1),
        .soft_light => blk: {
            if (cs <= 0.5) break :blk cb - (1 - 2 * cs) * cb * (1 - cb);
            const d = if (cb <= 0.25) ((16 * cb - 12) * cb + 4) * cb else @sqrt(cb);
            break :blk cb + (2 * cs - 1) * (d - cb);
        },
        .difference => @abs(cb - cs),
        .exclusion => cb + cs - 2 * cb * cs,
        else => cs,
    };
}

fn lum(c: [3]f32) f32 {
    return 0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2];
}

fn clipColor(c: [3]f32) [3]f32 {
    const l = lum(c);
    const n = @min(c[0], @min(c[1], c[2]));
    const x = @max(c[0], @max(c[1], c[2]));
    var out = c;
    if (n < 0) {
        for (&out) |*v| v.* = l + (v.* - l) * l / (l - n);
    }
    if (x > 1) {
        for (&out) |*v| v.* = l + (v.* - l) * (1 - l) / (x - l);
    }
    return out;
}

fn setLum(c: [3]f32, l: f32) [3]f32 {
    const d = l - lum(c);
    return clipColor(.{ c[0] + d, c[1] + d, c[2] + d });
}

fn sat(c: [3]f32) f32 {
    return @max(c[0], @max(c[1], c[2])) - @min(c[0], @min(c[1], c[2]));
}

fn setSat(c: [3]f32, s: f32) [3]f32 {
    var idx = [3]usize{ 0, 1, 2 };
    // Sort indices by value: min, mid, max.
    if (c[idx[0]] > c[idx[1]]) std.mem.swap(usize, &idx[0], &idx[1]);
    if (c[idx[1]] > c[idx[2]]) std.mem.swap(usize, &idx[1], &idx[2]);
    if (c[idx[0]] > c[idx[1]]) std.mem.swap(usize, &idx[0], &idx[1]);
    var out: [3]f32 = .{ 0, 0, 0 };
    const cmin = c[idx[0]];
    const cmid = c[idx[1]];
    const cmax = c[idx[2]];
    if (cmax > cmin) {
        out[idx[1]] = (cmid - cmin) * s / (cmax - cmin);
        out[idx[2]] = s;
    }
    out[idx[0]] = 0;
    return out;
}

/// Composite the premultiplied pixels of `src` onto `dst` (both in device
/// space) with constant alpha, blend mode and masks. Used to paint
/// transparency groups.
pub fn compositeBitmap(gpa: Allocator, dst: *Bitmap, src: *const Bitmap, st: PaintState) Allocator.Error!void {
    const r = dst.rect.intersect(src.rect);
    if (r.isEmpty()) return;
    const n = r.width();
    const mrow = try gpa.alloc(u8, n);
    defer gpa.free(mrow);
    var y = r.y0;
    while (y < r.y1) : (y += 1) {
        if (st.clip) |m| m.rowSlice(y, r.x0, mrow) else @memset(mrow, 255);
        const sw = src.rect.width();
        const soff = (@as(usize, @intCast(y - src.rect.y0)) * sw + @as(usize, @intCast(r.x0 - src.rect.x0))) * 4;
        const srow = src.data[soff..][0 .. n * 4];
        const drow = dst.rowPtr(y, r.x0, n);
        for (0..n) |i| {
            var a: u32 = mrow[i];
            if (st.soft_mask) |sm| a = mul255(a, sm.at(r.x0 + @as(i32, @intCast(i)), y));
            if (st.alpha != 255) a = mul255(a, st.alpha);
            if (a == 0) continue;
            const sp = srow[i * 4 ..][0..4];
            if (sp[3] == 0) continue;
            const dp = drow[i * 4 ..][0..4];
            if (st.blend == .normal) {
                // Premultiplied source-over scaled by a.
                const sa = mul255(sp[3], a);
                const inv = 255 - sa;
                inline for (0..3) |k| dp[k] = @intCast(@min(255, mul255(sp[k], a) + mul255(dp[k], inv)));
                dp[3] = @intCast(@min(255, sa + mul255(dp[3], inv)));
            } else {
                // Un-premultiply the source for the blend function.
                var c: Rgba = undefined;
                inline for (0..3) |k| c[k] = @intCast(@min(255, (@as(u32, sp[k]) * 255 + sp[3] / 2) / sp[3]));
                c[3] = sp[3];
                blendPixel(dp, c, @intCast(a), st.blend);
            }
        }
    }
}

/// Luminosity (or alpha) of a group bitmap as a soft mask. Pixels are
/// composited over `backdrop` first (luminosity masks).
pub fn luminosityMask(gpa: Allocator, src: *const Bitmap, backdrop: [3]u8, use_alpha: bool) Allocator.Error!Mask {
    var m = try Mask.init(gpa, src.rect);
    const n = src.rect.width() * src.rect.height();
    for (0..n) |i| {
        const p = src.data[i * 4 ..][0..4];
        if (use_alpha) {
            m.data[i] = p[3];
            continue;
        }
        const inv = 255 - @as(u32, p[3]);
        const r = p[0] + mul255(backdrop[0], inv);
        const g = p[1] + mul255(backdrop[1], inv);
        const b = p[2] + mul255(backdrop[2], inv);
        m.data[i] = @intCast(@min(255, (r * 77 + g * 151 + b * 28 + 128) >> 8));
    }
    return m;
}

const testing = std.testing;

test "solid painting with coverage and alpha" {
    const gpa = testing.allocator;
    var bm = try Bitmap.init(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 4, .y1 = 1 });
    defer bm.deinit(gpa);
    bm.fill(.{ 255, 255, 255, 255 });
    var p = Painter.init(gpa);
    defer p.deinit();
    try p.paintRow(&bm, 0, 0, &.{ 255, 128, 0, 255 }, .{ .solid = .{ 0, 0, 0, 255 } }, .{});
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, bm.data[0..4]);
    try testing.expectEqual(@as(u8, 127), bm.data[4]);
    try testing.expectEqual(@as(u8, 255), bm.data[8]);
    try p.paintRow(&bm, 0, 3, &.{255}, .{ .solid = .{ 255, 0, 0, 255 } }, .{ .alpha = 128 });
    try testing.expectEqualSlices(u8, &.{ 128, 0, 0, 255 }, bm.data[12..16]);
    // Out-of-range rows and columns are ignored.
    try p.paintRow(&bm, 5, 0, &.{255}, .{ .solid = .{ 0, 0, 0, 255 } }, .{});
    try p.paintRow(&bm, 0, -10, &@as([12]u8, @splat(255)), .{ .solid = .{ 0, 0, 255, 255 } }, .{});
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, bm.data[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, bm.data[4..8]);
}

test "blend modes" {
    const w: [3]f32 = .{ 1, 1, 1 };
    const g: [3]f32 = .{ 0.5, 0.5, 0.5 };
    try testing.expectEqual(@as(f32, 0.5), blendColors(.multiply, w, g)[0]);
    try testing.expectEqual(@as(f32, 0.75), blendColors(.screen, g, g)[0]);
    try testing.expectEqual(@as(f32, 0.5), blendColors(.difference, w, g)[0]);
    const lumc = blendColors(.luminosity, .{ 1, 0, 0 }, w);
    try testing.expectApproxEqAbs(@as(f32, 1), lum(lumc), 1e-5);
    // Multiply onto white keeps the source colour.
    var px: [4]u8 = .{ 255, 255, 255, 255 };
    blendPixel(&px, .{ 200, 100, 50, 255 }, 255, .multiply);
    try testing.expectEqualSlices(u8, &.{ 200, 100, 50, 255 }, &px);
}

test "group compositing and luminosity mask" {
    const gpa = testing.allocator;
    var dst = try Bitmap.init(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 2, .y1 = 1 });
    defer dst.deinit(gpa);
    dst.fill(.{ 255, 255, 255, 255 });
    var src = try Bitmap.init(gpa, .{ .x0 = 1, .y0 = 0, .x1 = 2, .y1 = 1 });
    defer src.deinit(gpa);
    src.fill(.{ 0, 0, 0, 255 });
    try compositeBitmap(gpa, &dst, &src, .{ .alpha = 255 });
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 0, 0, 0, 255 }, dst.data);
    var m = try luminosityMask(gpa, &dst, .{ 0, 0, 0 }, false);
    defer m.deinit(gpa);
    try testing.expectEqualSlices(u8, &.{ 255, 0 }, m.data);
}
