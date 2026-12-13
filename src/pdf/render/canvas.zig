//! Pixel buffers and compositing.
//!
//! A `Bitmap` holds premultiplied 8-bit pixels for a rectangle of device
//! space (the page, or the bounds of a transparency group): `nc` colour
//! channels in the bitmap's blending colour space (1 grey, 3 RGB, 4 CMYK)
//! followed by alpha. Painting goes row by row: the rasterizer delivers
//! coverage, a `Source` supplies colour (a solid colour, or a shader for
//! images, shadings and patterns), and `paintRow` combines coverage, clip
//! mask, soft mask and constant alpha and blends into the bitmap with one
//! of the PDF blend modes.
//!
//! RGB bitmaps without group bookkeeping take a fast path on bytes. The
//! general path computes the group compositing formulas of ISO 32000-2
//! 11.4 in floating point: shape and opacity apart (the alpha source flag
//! makes the soft mask and constant alpha shape), knockout groups (each
//! element composited with the group's initial backdrop, partly replacing
//! what is below it by its shape), the group alpha of non-isolated groups
//! (whose backdrop is removed again when they are composited) and the group
//! shape of elements of knockout groups. In subtractive spaces separable
//! blend modes work on complements, and the non-separable ones blend C, M
//! and Y as complements of R, G and B and take K from the backdrop (Hue,
//! Saturation, Color) or the source (Luminosity).
const std = @import("std");
const Allocator = std.mem.Allocator;
const raster = @import("raster.zig");
const IRect = raster.IRect;
const Mask = raster.Mask;
const mul255 = raster.mul255;

/// Non-premultiplied RGBA colour.
pub const Rgba = [4]u8;

/// A colour in a bitmap's space: up to four components and an alpha, all
/// 0..1, not premultiplied.
pub const Color = struct {
    c: [4]f32 = .{ 0, 0, 0, 0 },
    a: f32 = 1,
};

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
    /// Premultiplied colour channels and alpha, rows top to bottom.
    data: []u8,
    /// Colour channels per pixel (1, 3 or 4); alpha follows them.
    nc: u8 = 3,
    /// Separable blend modes work on complements (CMYK).
    subtractive: bool = false,
    /// Group alpha: the accumulated alpha of the group's elements without
    /// its initial backdrop (non-isolated groups), one byte per pixel.
    alpha_g: ?[]u8 = null,
    /// Group shape (groups that are elements of a knockout group).
    shape: ?[]u8 = null,
    /// A knockout group: elements composite with this initial backdrop
    /// instead of what has been painted before them.
    knockout: ?Backdrop = null,

    pub fn init(gpa: Allocator, rect: IRect) Allocator.Error!Bitmap {
        return initSpace(gpa, rect, 3, false);
    }

    /// A transparent bitmap with `nc` colour channels.
    pub fn initSpace(gpa: Allocator, rect: IRect, nc: u8, subtractive: bool) Allocator.Error!Bitmap {
        const data = try gpa.alloc(u8, rect.width() * rect.height() * (@as(usize, nc) + 1));
        @memset(data, 0);
        return .{ .rect = rect, .data = data, .nc = nc, .subtractive = subtractive };
    }

    /// Bytes a bitmap of `rect` takes with `nc` channels and `planes`
    /// extra bytes per pixel.
    pub fn bytesFor(rect: IRect, nc: u8, planes: usize) u64 {
        return @as(u64, rect.width()) * rect.height() * (@as(u64, nc) + 1 + planes);
    }

    /// Add a zeroed group alpha or shape plane.
    pub fn addPlane(b: *Bitmap, gpa: Allocator, which: enum { alpha_g, shape }) Allocator.Error!void {
        const p = try gpa.alloc(u8, b.rect.width() * b.rect.height());
        @memset(p, 0);
        switch (which) {
            .alpha_g => b.alpha_g = p,
            .shape => b.shape = p,
        }
    }

    pub fn deinit(b: *Bitmap, gpa: Allocator) void {
        gpa.free(b.data);
        if (b.alpha_g) |p| gpa.free(p);
        if (b.shape) |p| gpa.free(p);
        b.* = undefined;
    }

    pub fn fill(b: *Bitmap, c: Rgba) void {
        const p = premul(c);
        var i: usize = 0;
        while (i < b.data.len) : (i += 4) @memcpy(b.data[i..][0..4], &p);
    }

    /// Fill with a colour of the bitmap's space.
    pub fn fillColor(b: *Bitmap, c: Color) void {
        const st = b.stride();
        var px: [5]u8 = undefined;
        for (0..b.nc) |k| px[k] = unitByte(c.c[k] * c.a);
        px[b.nc] = unitByte(c.a);
        var i: usize = 0;
        while (i < b.data.len) : (i += st) @memcpy(b.data[i..][0..st], px[0..st]);
    }

    pub fn width(b: *const Bitmap) usize {
        return b.rect.width();
    }

    pub fn height(b: *const Bitmap) usize {
        return b.rect.height();
    }

    /// Bytes per pixel.
    pub fn stride(b: *const Bitmap) usize {
        return @as(usize, b.nc) + 1;
    }

    /// RGB without group bookkeeping: the fast path applies.
    pub fn simple(b: *const Bitmap) bool {
        return b.nc == 3 and b.alpha_g == null and b.shape == null and b.knockout == null;
    }

    /// Pixel slice of device row `y` from device x `x0` for `n` pixels;
    /// the caller guarantees the range is inside `rect`.
    pub fn rowPtr(b: *Bitmap, y: i32, x0: i32, n: usize) []u8 {
        const off = b.index(x0, y) * b.stride();
        return b.data[off..][0 .. n * b.stride()];
    }

    /// Pixel index of (x, y), inside `rect`.
    pub fn index(b: *const Bitmap, x: i32, y: i32) usize {
        return @as(usize, @intCast(y - b.rect.y0)) * b.rect.width() + @as(usize, @intCast(x - b.rect.x0));
    }

    fn contains(b: *const Bitmap, x: i32, y: i32) bool {
        return x >= b.rect.x0 and x < b.rect.x1 and y >= b.rect.y0 and y < b.rect.y1;
    }
};

/// A pixel as floats: premultiplied colour, alpha and group alpha.
const Px = struct {
    p: [4]f32 = .{ 0, 0, 0, 0 },
    a: f32 = 0,
    ag: f32 = 0,
};

fn loadPx(b: *const Bitmap, i: usize) Px {
    var out: Px = .{};
    const st = b.stride();
    const d = b.data[i * st ..][0..st];
    for (0..b.nc) |k| out.p[k] = byteUnit(d[k]);
    out.a = byteUnit(d[b.nc]);
    if (b.alpha_g) |ag| out.ag = byteUnit(ag[i]);
    return out;
}

/// The initial backdrop of a knockout group (and of a non-isolated group,
/// whose contribution is removed from the group's result).
pub const Backdrop = union(enum) {
    transparent,
    /// The parent's pixels, unchanged while the group is painted.
    bitmap: *const Bitmap,
    /// An opaque colour everywhere (the /BC of a luminosity soft mask).
    solid: Color,
    /// The target as it was when an implicit knockout group (a text object,
    /// a fill and stroke) began.
    snapshot: *Snapshot,

    /// The backdrop at (x, y) in a space with `nc` components.
    fn at(bd: Backdrop, x: i32, y: i32) Px {
        switch (bd) {
            .transparent => return .{},
            .bitmap => |b| {
                if (!b.contains(x, y)) return .{};
                var px = loadPx(b, b.index(x, y));
                px.ag = 0;
                return px;
            },
            .solid => |c| {
                var px: Px = .{ .a = c.a };
                for (0..4) |k| px.p[k] = c.c[k] * c.a;
                return px;
            },
            .snapshot => |s| return s.at(x, y),
        }
    }
};

/// The pixels of a bitmap as they were when the snapshot was taken, saved
/// in 64 x 64 tiles just before each is first changed.
pub const Snapshot = struct {
    gpa: Allocator,
    src: *Bitmap,
    tiles: []?[]u8,
    cols: usize,

    const size = 64;

    pub fn init(gpa: Allocator, src: *Bitmap) Allocator.Error!Snapshot {
        const cols = (src.width() + size - 1) / size;
        const rows = (src.height() + size - 1) / size;
        const tiles = try gpa.alloc(?[]u8, cols * rows);
        @memset(tiles, null);
        return .{ .gpa = gpa, .src = src, .tiles = tiles, .cols = cols };
    }

    pub fn deinit(s: *Snapshot) void {
        for (s.tiles) |t| if (t) |b| s.gpa.free(b);
        s.gpa.free(s.tiles);
        s.* = undefined;
    }

    fn perPixel(s: *const Snapshot) usize {
        return s.src.stride() + @intFromBool(s.src.alpha_g != null);
    }

    /// Save the tiles of row `y` from `x0` for `n` pixels (inside the
    /// bitmap) that aren't saved yet.
    fn ensure(s: *Snapshot, y: i32, x0: i32, n: usize) Allocator.Error!void {
        const r = s.src.rect;
        const ty: usize = @intCast(@divTrunc(y - r.y0, size));
        const tx0: usize = @intCast(@divTrunc(x0 - r.x0, size));
        const tx1: usize = @intCast(@divTrunc(x0 + @as(i32, @intCast(n)) - 1 - r.x0, size));
        var tx = tx0;
        while (tx <= tx1) : (tx += 1) {
            const slot = &s.tiles[ty * s.cols + tx];
            if (slot.* != null) continue;
            const pp = s.perPixel();
            const buf = try s.gpa.alloc(u8, size * size * pp);
            const st = s.src.stride();
            const w = s.src.width();
            const h = s.src.height();
            for (0..size) |j| {
                const sy = ty * size + j;
                if (sy >= h) break;
                const sx = tx * size;
                const len = @min(size, w - sx);
                const from = (sy * w + sx);
                @memcpy(buf[j * size * st ..][0 .. len * st], s.src.data[from * st ..][0 .. len * st]);
                if (s.src.alpha_g) |ag| @memcpy(buf[size * size * st + j * size ..][0..len], ag[from..][0..len]);
            }
            slot.* = buf;
        }
    }

    fn at(s: *const Snapshot, x: i32, y: i32) Px {
        const b = s.src;
        if (!b.contains(x, y)) return .{};
        const lx: usize = @intCast(x - b.rect.x0);
        const ly: usize = @intCast(y - b.rect.y0);
        const t = s.tiles[(ly / size) * s.cols + lx / size] orelse return loadPx(b, b.index(x, y));
        const st = b.stride();
        const o = (ly % size) * size + lx % size;
        var px: Px = .{};
        for (0..b.nc) |k| px.p[k] = byteUnit(t[o * st + k]);
        px.a = byteUnit(t[o * st + b.nc]);
        if (b.alpha_g != null) px.ag = byteUnit(t[size * size * st + o]);
        return px;
    }
};

pub fn premul(c: Rgba) [4]u8 {
    const a: u32 = c[3];
    return .{ @intCast(mul255(c[0], a)), @intCast(mul255(c[1], a)), @intCast(mul255(c[2], a)), c[3] };
}

/// Fills `out` with the colour of pixels (x0 + i, y): non-premultiplied
/// sRGB (`shadeFn`, for sRGB bitmaps) or colours of the target's space
/// (`colorFn`); a shader has one or both.
pub const Shader = struct {
    ctx: *const anyopaque,
    shadeFn: ?*const fn (ctx: *const anyopaque, y: i32, x0: i32, out: []Rgba) void = null,
    colorFn: ?*const fn (ctx: *const anyopaque, y: i32, x0: i32, out: []Color) void = null,
    /// Whether the colours' alpha is shape (masks, shading and pattern
    /// coverage) or opacity (image soft masks); it matters in knockout
    /// groups.
    alpha_is_shape: bool = true,

    pub fn shade(s: Shader, y: i32, x0: i32, out: []Rgba) void {
        s.shadeFn.?(s.ctx, y, x0, out);
    }
};

pub const Source = union(enum) {
    /// sRGB, for sRGB bitmaps.
    solid: Rgba,
    /// A colour of the target's space.
    color: Color,
    shader: Shader,

    fn fast(s: Source) bool {
        return switch (s) {
            .solid => true,
            .color => false,
            .shader => |sh| sh.shadeFn != null,
        };
    }
};

/// Everything that modulates a paint operation besides coverage.
pub const PaintState = struct {
    /// Constant alpha (CA / ca), 0..255.
    alpha: u8 = 255,
    blend: BlendMode = .normal,
    clip: ?*const Mask = null,
    soft_mask: ?*const SoftMask = null,
    /// The alpha source flag (AIS): the soft mask and constant alpha are
    /// shape rather than opacity.
    ais: bool = false,
};

/// A soft mask in device space: values inside `mask.rect`, `outside`
/// elsewhere (the transfer function of the backdrop's luminosity, or of 0).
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
    fcolors: std.ArrayList(Color) = .empty,
    alpha: std.ArrayList(u8) = .empty,
    mrow: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator) Painter {
        return .{ .gpa = gpa };
    }

    pub fn deinit(p: *Painter) void {
        p.colors.deinit(p.gpa);
        p.fcolors.deinit(p.gpa);
        p.alpha.deinit(p.gpa);
        p.mrow.deinit(p.gpa);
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
        if (!dst.simple() or !src.fast()) return p.paintRowGeneral(dst, y, x0, cov, src, st);

        // Effective alpha per pixel: coverage x clip x soft mask x constant.
        try p.alpha.resize(p.gpa, n);
        const a = p.alpha.items;
        @memcpy(a, cov);
        if (st.clip) |m| {
            try p.mrow.resize(p.gpa, n);
            const mrow = p.mrow.items;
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
            .color => unreachable,
        }
    }

    /// The general path: any colour space, knockout, group alpha and
    /// shape.
    fn paintRowGeneral(p: *Painter, dst: *Bitmap, y: i32, x0: i32, cov: []const u8, src: Source, st: PaintState) Allocator.Error!void {
        const n = cov.len;
        try p.mrow.resize(p.gpa, n);
        const mrow = p.mrow.items;
        if (st.clip) |m| m.rowSlice(y, x0, mrow) else @memset(mrow, 255);
        try p.fcolors.resize(p.gpa, n);
        const cols = p.fcolors.items;
        var alpha_is_shape = true;
        switch (src) {
            .solid => |c| @memset(cols, rgbaColor(c)),
            .color => |c| @memset(cols, c),
            .shader => |sh| {
                alpha_is_shape = sh.alpha_is_shape;
                if (sh.colorFn) |f| {
                    f(sh.ctx, y, x0, cols);
                } else {
                    try p.colors.resize(p.gpa, n);
                    sh.shade(y, x0, p.colors.items);
                    for (cols, p.colors.items) |*o, c| o.* = rgbaColor(c);
                }
            },
        }
        if (dst.knockout) |kb| if (kb == .snapshot) try kb.snapshot.ensure(y, x0, n);
        const k = byteUnit(st.alpha);
        for (0..n) |i| {
            if (cov[i] == 0 or mrow[i] == 0) continue;
            const x = x0 + @as(i32, @intCast(i));
            const base = byteUnit(cov[i]) * byteUnit(mrow[i]);
            const m = if (st.soft_mask) |sm| byteUnit(sm.at(x, y)) else 1;
            const c = cols[i];
            var f = base * (if (st.ais) m * k else 1);
            if (alpha_is_shape) f *= c.a;
            const a = base * m * k * c.a;
            compositePixel(dst, dst.index(x, y), x, y, c.c, f, a, st.blend);
        }
    }
};

/// Composite one source pixel into `dst` (ISO 32000-2 11.4.8): colour `cs`
/// of dst's space, source shape `fs` and alpha `as`.
fn compositePixel(dst: *Bitmap, i: usize, x: i32, y: i32, cs: [4]f32, fs: f32, as: f32, mode: BlendMode) void {
    const nc = dst.nc;
    var px = loadPx(dst, i);
    if (dst.knockout) |kb| {
        if (fs <= 0) return;
        const b0 = kb.at(x, y);
        var c0: [4]f32 = .{ 0, 0, 0, 0 };
        if (b0.a > 0) for (0..nc) |k| {
            c0[k] = b0.p[k] / b0.a;
        };
        const b = blendN(mode, nc, dst.subtractive, c0, cs);
        for (0..nc) |k| {
            const ct = (fs - as) * b0.p[k] + as * ((1 - b0.a) * cs[k] + b0.a * b[k]);
            px.p[k] = (1 - fs) * px.p[k] + ct;
        }
        px.a = (1 - fs) * px.a + (fs - as) * b0.a + as;
        px.ag = (1 - fs) * px.ag + (fs - as) * b0.ag + as;
    } else {
        if (as <= 0) return;
        var cb: [4]f32 = .{ 0, 0, 0, 0 };
        if (px.a > 0) for (0..nc) |k| {
            cb[k] = px.p[k] / px.a;
        };
        const b = blendN(mode, nc, dst.subtractive, cb, cs);
        for (0..nc) |k| px.p[k] = (1 - as) * px.p[k] + as * ((1 - px.a) * cs[k] + px.a * b[k]);
        px.a = px.a + as - px.a * as;
        px.ag = px.ag + as - px.ag * as;
    }
    const st = dst.stride();
    const d = dst.data[i * st ..][0..st];
    for (0..nc) |k| d[k] = unitByte(@min(px.p[k], px.a));
    d[nc] = unitByte(px.a);
    if (dst.alpha_g) |ag| ag[i] = unitByte(px.ag);
    if (dst.shape) |sp| {
        const g = byteUnit(sp[i]);
        sp[i] = unitByte(g + fs - g * fs);
    }
}

/// B(cb, cs) in a space with `nc` components (ISO 32000-2 11.3.5).
fn blendN(mode: BlendMode, nc: u8, subtractive: bool, cb: [4]f32, cs: [4]f32) [4]f32 {
    if (mode == .normal) return cs;
    var out: [4]f32 = cs;
    if (mode.isSeparable()) {
        for (0..nc) |k| out[k] = if (subtractive) 1 - blendSep(mode, 1 - cb[k], 1 - cs[k]) else blendSep(mode, cb[k], cs[k]);
        return out;
    }
    switch (nc) {
        1 => out[0] = if (mode == .luminosity) cs[0] else cb[0],
        3, 4 => {
            var b3: [3]f32 = undefined;
            var s3: [3]f32 = undefined;
            for (0..3) |k| {
                b3[k] = if (subtractive) 1 - cb[k] else cb[k];
                s3[k] = if (subtractive) 1 - cs[k] else cs[k];
            }
            const r = blendColors(mode, b3, s3);
            for (0..3) |k| out[k] = if (subtractive) 1 - r[k] else r[k];
            if (nc == 4) out[3] = if (mode == .luminosity) cs[3] else cb[3];
        },
        else => {},
    }
    return out;
}

fn byteUnit(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255;
}

fn unitByte(v: f32) u8 {
    if (!(v > 0)) return 0;
    if (v >= 1) return 255;
    return @intFromFloat(v * 255 + 0.5);
}

fn rgbaColor(c: Rgba) Color {
    return .{ .c = .{ byteUnit(c[0]), byteUnit(c[1]), byteUnit(c[2]), 0 }, .a = byteUnit(c[3]) };
}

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

/// Converts a colour from one space to another (a group's result to its
/// parent's space).
pub const Convert = struct {
    ctx: *const anyopaque,
    func: *const fn (ctx: *const anyopaque, in: [4]f32) [4]f32,
};

/// How a transparency group's pixels are painted as one element of its
/// parent (ISO 32000-2 11.4.4, 11.6.6).
pub const GroupOptions = struct {
    /// The initial backdrop of a non-isolated group (whose `alpha_g` holds
    /// the group alpha): its contribution is removed from the result.
    backdrop: ?Backdrop = null,
    /// The group's colour space differs from the parent's.
    convert: ?Convert = null,
};

/// Composite the premultiplied pixels of a transparency group `src` onto
/// `dst` (both in device space) with constant alpha, blend mode and masks.
pub fn compositeGroup(gpa: Allocator, dst: *Bitmap, src: *const Bitmap, st: PaintState, opts: GroupOptions) Allocator.Error!void {
    const r = dst.rect.intersect(src.rect);
    if (r.isEmpty()) return;
    const n = r.width();
    const mrow = try gpa.alloc(u8, n);
    defer gpa.free(mrow);
    const fast = dst.simple() and src.simple() and opts.backdrop == null and opts.convert == null;
    var last_in: [4]f32 = .{ -1, -1, -1, -1 };
    var last_out: [4]f32 = undefined;
    var y = r.y0;
    while (y < r.y1) : (y += 1) {
        if (st.clip) |m| m.rowSlice(y, r.x0, mrow) else @memset(mrow, 255);
        if (!fast) {
            if (dst.knockout) |kb| if (kb == .snapshot) try kb.snapshot.ensure(y, r.x0, n);
            for (0..n) |i| {
                if (mrow[i] == 0) continue;
                const x = r.x0 + @as(i32, @intCast(i));
                const si = src.index(x, y);
                var g = loadPx(src, si);
                var ga = g.a;
                if (src.alpha_g != null) {
                    // Remove the initial backdrop: alpha_g C = P_n - (1 - alpha_g) P_0.
                    ga = g.ag;
                    const b0 = if (opts.backdrop) |bd| bd.at(x, y) else Px{};
                    for (0..src.nc) |k| g.p[k] = @max(0, g.p[k] - (1 - ga) * b0.p[k]);
                }
                const gf: f32 = if (src.shape) |sp| byteUnit(sp[si]) else @floatFromInt(@intFromBool(ga > 0));
                if (ga <= 0 and (dst.knockout == null or gf <= 0)) continue;
                var cs: [4]f32 = .{ 0, 0, 0, 0 };
                if (ga > 0) for (0..src.nc) |k| {
                    cs[k] = @min(1, g.p[k] / ga);
                };
                if (opts.convert) |cv| {
                    if (!std.mem.eql(f32, &cs, &last_in)) {
                        last_in = cs;
                        last_out = cv.func(cv.ctx, cs);
                    }
                    cs = last_out;
                }
                const base = byteUnit(mrow[i]);
                const m = if (st.soft_mask) |sm| byteUnit(sm.at(x, y)) else 1;
                const k = byteUnit(st.alpha);
                const fs = base * gf * (if (st.ais) m * k else 1);
                const as = base * ga * m * k;
                compositePixel(dst, dst.index(x, y), x, y, cs, fs, as, st.blend);
            }
            continue;
        }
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

/// Copy the pixels of `src` (same space and stride) over the same area of
/// `dst`: the result of a group that composites as if it weren't one.
pub fn copyPixels(dst: *Bitmap, src: *const Bitmap) void {
    const r = dst.rect.intersect(src.rect);
    if (r.isEmpty() or dst.nc != src.nc) return;
    const n = r.width();
    var y = r.y0;
    while (y < r.y1) : (y += 1) {
        const di = dst.index(r.x0, y);
        const si = src.index(r.x0, y);
        @memcpy(dst.data[di * dst.stride() ..][0 .. n * dst.stride()], src.data[si * src.stride() ..][0 .. n * src.stride()]);
    }
}

/// Fill `dst` with the initial backdrop `bd` (a non-isolated group starts
/// from its backdrop).
pub fn fillBackdrop(dst: *Bitmap, bd: Backdrop) void {
    const st = dst.stride();
    var y = dst.rect.y0;
    while (y < dst.rect.y1) : (y += 1) {
        var x = dst.rect.x0;
        while (x < dst.rect.x1) : (x += 1) {
            const px = bd.at(x, y);
            const d = dst.data[dst.index(x, y) * st ..][0..st];
            for (0..dst.nc) |k| d[k] = unitByte(px.p[k]);
            d[dst.nc] = unitByte(px.a);
        }
    }
}

/// Luminosity of a colour of a mask group's space.
pub const Luminosity = struct {
    ctx: *const anyopaque,
    func: *const fn (ctx: *const anyopaque, comps: []const f32) f32,
};

/// A soft mask from a group bitmap: its alpha, or the luminosity of its
/// colour composited over the opaque `backdrop` (ISO 32000-2 11.5).
pub fn maskFromGroup(gpa: Allocator, src: *const Bitmap, backdrop: [4]f32, lumi: ?Luminosity) Allocator.Error!Mask {
    var m = try Mask.init(gpa, src.rect);
    const n = src.rect.width() * src.rect.height();
    const nc = src.nc;
    var last_in: [4]f32 = .{ -1, -1, -1, -1 };
    var last_out: u8 = 0;
    for (0..n) |i| {
        const p = loadPx(src, i);
        const l = lumi orelse {
            m.data[i] = unitByte(p.a);
            continue;
        };
        var c: [4]f32 = .{ 0, 0, 0, 0 };
        for (0..nc) |k| c[k] = p.p[k] + (1 - p.a) * backdrop[k];
        if (!std.mem.eql(f32, &c, &last_in)) {
            last_in = c;
            last_out = unitByte(l.func(l.ctx, c[0..nc]));
        }
        m.data[i] = last_out;
    }
    return m;
}

/// Composite `src` over an opaque `white` of its space and write the
/// result to the sRGB bitmap `dst` through `to_srgb` (the page group's
/// result on the medium). Without a white, the alpha is kept.
pub fn flatten(dst: *Bitmap, src: *const Bitmap, white: ?[4]f32, to_srgb: ?Convert) void {
    const r = dst.rect.intersect(src.rect);
    if (r.isEmpty()) return;
    var last_in: [4]f32 = .{ -1, -1, -1, -1 };
    var last_out: [4]f32 = undefined;
    var y = r.y0;
    while (y < r.y1) : (y += 1) {
        var x = r.x0;
        while (x < r.x1) : (x += 1) {
            const p = loadPx(src, src.index(x, y));
            var c: [4]f32 = .{ 0, 0, 0, 0 };
            var a = p.a;
            if (white) |w| {
                for (0..src.nc) |k| c[k] = p.p[k] + (1 - p.a) * w[k];
                a = 1;
            } else if (p.a > 0) {
                for (0..src.nc) |k| c[k] = @min(1, p.p[k] / p.a);
            }
            if (to_srgb) |cv| {
                if (!std.mem.eql(f32, &c, &last_in)) {
                    last_in = c;
                    last_out = cv.func(cv.ctx, c);
                }
                c = last_out;
            }
            const d = dst.data[dst.index(x, y) * 4 ..][0..4];
            for (0..3) |k| d[k] = unitByte(c[k] * a);
            d[3] = unitByte(a);
        }
    }
}

/// Composite the sRGB bitmap over an opaque colour, in place.
pub fn flattenRgb(b: *Bitmap, bg: [3]u8) void {
    var i: usize = 0;
    while (i < b.data.len) : (i += 4) {
        const px = b.data[i..][0..4];
        const inv: u32 = 255 - @as(u32, px[3]);
        if (inv == 0) continue;
        inline for (0..3) |k| px[k] = @intCast(@min(255, @as(u32, px[k]) + mul255(bg[k], inv)));
        px[3] = 255;
    }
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

test "blend modes in CMYK work on complements" {
    // Multiply of 50% cyan and 50% magenta inks gives both inks.
    const b = blendN(.multiply, 4, true, .{ 0.5, 0, 0, 0 }, .{ 0, 0.5, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 0.5), b[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), b[1], 1e-6);
    // Screen keeps the lighter ink amount.
    const s = blendN(.screen, 4, true, .{ 0.6, 0, 0, 0.4 }, .{ 0.2, 0, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 0.12), s[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), s[3], 1e-6);
    // Non-separable: K from the backdrop for Hue, from the source for
    // Luminosity.
    try testing.expectEqual(@as(f32, 0.3), blendN(.hue, 4, true, .{ 0, 0, 0, 0.3 }, .{ 1, 0, 0, 0.9 })[3]);
    try testing.expectEqual(@as(f32, 0.9), blendN(.luminosity, 4, true, .{ 0, 0, 0, 0.3 }, .{ 1, 0, 0, 0.9 })[3]);
    // Color: the hue of cyan with the (zero) luminosity of black ink stays
    // black ink in CMY.
    const c = blendN(.color, 4, true, .{ 1, 1, 1, 0 }, .{ 1, 0, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 1), c[0], 1e-5);
}

test "group compositing and soft masks" {
    const gpa = testing.allocator;
    var dst = try Bitmap.init(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 2, .y1 = 1 });
    defer dst.deinit(gpa);
    dst.fill(.{ 255, 255, 255, 255 });
    var src = try Bitmap.init(gpa, .{ .x0 = 1, .y0 = 0, .x1 = 2, .y1 = 1 });
    defer src.deinit(gpa);
    src.fill(.{ 0, 0, 0, 255 });
    try compositeGroup(gpa, &dst, &src, .{ .alpha = 255 }, .{});
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 0, 0, 0, 255 }, dst.data);
    const Rgb = struct {
        fn f(_: *const anyopaque, c: []const f32) f32 {
            return 0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2];
        }
    };
    var m = try maskFromGroup(gpa, &dst, .{ 0, 0, 0, 0 }, .{ .ctx = undefined, .func = Rgb.f });
    defer m.deinit(gpa);
    try testing.expectEqualSlices(u8, &.{ 255, 0 }, m.data);
}

test "knockout, non-isolated groups and the alpha source flag" {
    const gpa = testing.allocator;
    const rect: IRect = .{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 };
    var page = try Bitmap.init(gpa, rect);
    defer page.deinit(gpa);
    page.fill(.{ 255, 255, 255, 255 });
    var p = Painter.init(gpa);
    defer p.deinit();
    // A knockout group over the page: the second object at 50% replaces
    // the first instead of compositing over it.
    var g = try Bitmap.init(gpa, rect);
    defer g.deinit(gpa);
    g.knockout = .transparent;
    try p.paintRow(&g, 0, 0, &.{255}, .{ .solid = .{ 255, 0, 0, 255 } }, .{ .alpha = 128 });
    try p.paintRow(&g, 0, 0, &.{255}, .{ .solid = .{ 0, 0, 255, 255 } }, .{ .alpha = 128 });
    try testing.expectEqual(@as(u8, 0), g.data[0]);
    try testing.expectEqual(@as(u8, 128), g.data[2]);
    try testing.expectEqual(@as(u8, 128), g.data[3]);
    // Half coverage knocks out half of what is there.
    try p.paintRow(&g, 0, 0, &.{128}, .{ .solid = .{ 0, 255, 0, 255 } }, .{});
    try testing.expectEqual(@as(u8, 128), g.data[1]);
    try testing.expectEqual(@as(u8, 64), g.data[2]);
    // With AIS the constant alpha is shape: at 50% the object knocks out
    // half of the backdrop and is opaque where it does.
    var h = try Bitmap.init(gpa, rect);
    defer h.deinit(gpa);
    h.knockout = .transparent;
    try p.paintRow(&h, 0, 0, &.{255}, .{ .solid = .{ 255, 0, 0, 255 } }, .{});
    try p.paintRow(&h, 0, 0, &.{255}, .{ .solid = .{ 0, 0, 255, 255 } }, .{ .alpha = 128, .ais = true });
    try testing.expectEqual(@as(u8, 127), h.data[0]);
    try testing.expectEqual(@as(u8, 128), h.data[2]);
    try testing.expectEqual(@as(u8, 255), h.data[3]);
    // A non-isolated group starts from the page and removes it again: drawn
    // at 50% it gives half of its own colour, however it blended inside.
    var n = try Bitmap.init(gpa, rect);
    defer n.deinit(gpa);
    try n.addPlane(gpa, .alpha_g);
    fillBackdrop(&n, .{ .bitmap = &page });
    try p.paintRow(&n, 0, 0, &.{255}, .{ .solid = .{ 0, 0, 0, 255 } }, .{});
    try testing.expectEqual(@as(u8, 255), n.alpha_g.?[0]);
    try compositeGroup(gpa, &page, &n, .{ .alpha = 128 }, .{ .backdrop = .{ .bitmap = &page } });
    try testing.expectEqual(@as(u8, 127), page.data[0]);
}

test "snapshot knockout keeps the backdrop of an implicit group" {
    const gpa = testing.allocator;
    var bm = try Bitmap.init(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 70, .y1 = 2 });
    defer bm.deinit(gpa);
    bm.fill(.{ 255, 255, 255, 255 });
    var p = Painter.init(gpa);
    defer p.deinit();
    var snap = try Snapshot.init(gpa, &bm);
    defer snap.deinit();
    bm.knockout = .{ .snapshot = &snap };
    const cov: [70]u8 = @splat(255);
    // Two overlapping glyphs at 50%: the second replaces the first.
    try p.paintRow(&bm, 0, 0, &cov, .{ .solid = .{ 0, 0, 0, 255 } }, .{ .alpha = 128 });
    try p.paintRow(&bm, 0, 0, &cov, .{ .solid = .{ 0, 0, 0, 255 } }, .{ .alpha = 128 });
    bm.knockout = null;
    try testing.expectEqual(@as(u8, 127), bm.data[0]);
    try testing.expectEqual(@as(u8, 127), bm.data[69 * 4]);
    try testing.expectEqual(@as(u8, 255), bm.data[70 * 4]);
}
