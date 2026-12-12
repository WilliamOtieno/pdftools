//! Colour spaces (ISO 32000-1 §8.6) and conversion to sRGB.
//!
//! Device spaces convert directly; DeviceCMYK uses multilinear
//! interpolation between the sixteen ink combinations of a typical press
//! profile (measured from Ghostscript's default CMYK conversion), which is
//! much closer to what other renderers show than 1 − c. CalGray, CalRGB and
//! Lab go through CIE XYZ with Bradford adaptation to D65. Indexed,
//! Separation and DeviceN map to their base or alternate spaces through the
//! lookup table or tint transform.
//!
//! Colour management (icc.zig) needs a `Cms`, which the renderer keeps per
//! document; `loadCtx` with one interprets ICCBased spaces through their
//! profiles (falling back to /Alternate, or the device space with /N
//! components, when a profile is unusable), replaces device spaces by the
//! DefaultGray/DefaultRGB/DefaultCMYK resources (ISO 32000-2 8.6.5.6) and
//! by the output intent's profile (14.11.5), and honours rendering intents.
//! Without one (`load`), ICCBased spaces use their /Alternate as before.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("../document.zig");
const Document = document.Document;
const object = @import("../object.zig");
const Object = object.Object;
const Dict = object.Dict;
const function = @import("function.zig");
const Function = function.Function;
pub const icc = @import("icc.zig");
pub const Intent = icc.Intent;

pub const max_components = 32;

pub const Error = error{InvalidColorSpace} || function.Error;

pub const Family = enum { gray, rgb, cmyk, cal_gray, cal_rgb, lab, icc, indexed, separation, devicen, pattern };

/// An ICC profile ready for use: one transform per rendering intent, the
/// component ranges and, built on first use, image tables.
pub const IccSpace = struct {
    profile: *const icc.Profile,
    xf: [4]icc.Transform,
    /// ICCBased /Range, per component.
    range: [icc.max_channels][2]f32,
    tables: [4]?*const icc.Table = .{ null, null, null, null },

    fn init(profile: *const icc.Profile) IccSpace {
        var s: IccSpace = .{ .profile = profile, .xf = undefined, .range = undefined };
        for (&s.xf, 0..) |*x, i| x.* = .init(profile, @fromBackingInt(@intCast(i)));
        for (&s.range) |*r| r.* = .{ 0, 1 };
        return s;
    }

    /// Clamp PDF component values to /Range and normalise them for the
    /// profile.
    pub fn normalise(s: *const IccSpace, c: []const f32, out: []f32) void {
        for (0..s.profile.n) |k| out[k] = s.normaliseOne(k, if (k < c.len) c[k] else 0);
    }

    /// `normalise` for component `k` alone.
    pub fn normaliseOne(s: *const IccSpace, k: usize, c: f32) f32 {
        const x = if (std.math.isNan(c)) 0 else c;
        const r = s.range[k];
        return s.profile.normaliseOne(k, std.math.clamp(x, @min(r[0], r[1]), @max(r[0], r[1])));
    }

    /// The image table for an intent, built on first use in `arena` (which
    /// must live as long as the space); null for more than 4 channels, or
    /// when the tables of `cms` have used up their memory budget (images
    /// are then converted per pixel).
    pub fn table(s: *IccSpace, cms: *Cms, arena: Allocator, intent: Intent) Allocator.Error!?*const icc.Table {
        const i = @backingInt(intent);
        if (s.tables[i]) |t| return t;
        if (cms.table_bytes >= Cms.max_table_bytes) return null;
        const t = try icc.buildTable(arena, &s.xf[i]) orelse return null;
        cms.table_bytes += t.bytes();
        s.tables[i] = t;
        return t;
    }

    fn isSrgb(s: *const IccSpace) bool {
        for (s.xf) |x| if (!x.is_srgb) return false;
        for (s.range[0..s.profile.n]) |r| if (r[0] != 0 or r[1] != 1) return false;
        return true;
    }
};

/// Colour management state of a document: ICC spaces by profile stream,
/// Default* spaces by resource dictionary, the output intent.
pub const Cms = struct {
    /// ICCBased spaces by the address of their profile stream; null when
    /// the profile is unusable.
    spaces: std.AutoHashMapUnmanaged(usize, ?*const ColorSpace) = .empty,
    /// DefaultGray, DefaultRGB, DefaultCMYK by resource dictionary.
    defaults: std.AutoHashMapUnmanaged(usize, [3]?*const ColorSpace) = .empty,
    /// The output intent's profile as DeviceGray, DeviceRGB or DeviceCMYK.
    output: [3]?*const ColorSpace = .{ null, null, null },
    /// Memory held by image tables (a document can have many profiles).
    table_bytes: usize = 0,

    const max_table_bytes = 64 << 20;
};

/// Where colour spaces are loaded: `arena` holds per-page results; with a
/// `cms`, profiles are interpreted and cached in `keep`, which must live as
/// long as the Cms.
pub const Ctx = struct {
    doc: *Document,
    arena: Allocator,
    cms: ?*Cms = null,
    keep: Allocator = undefined,
};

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
    /// ICCBased: the profile.
    icc: ?*IccSpace = null,
    /// A device space interpreted through a profile (the output intent):
    /// keeps the device space's initial colour.
    device: ?Family = null,

    pub const gray: ColorSpace = .{ .family = .gray, .n = 1 };
    pub const rgb: ColorSpace = .{ .family = .rgb, .n = 3 };
    pub const cmyk: ColorSpace = .{ .family = .cmyk, .n = 4 };
    pub const pattern: ColorSpace = .{ .family = .pattern, .n = 0 };

    /// The initial colour (ISO 32000-1 Table 74): black, or index 0, or
    /// tint 1.
    pub fn initialColor(cs: *const ColorSpace, out: []f32) void {
        @memset(out, 0);
        switch (cs.device orelse cs.family) {
            .cmyk => if (out.len >= 4) {
                out[3] = 1;
            },
            .separation, .devicen => @memset(out[0..@min(out.len, cs.n)], 1),
            // ICCBased: 0, or the nearest value in /Range.
            .icc => if (cs.icc) |s| for (0..@min(out.len, cs.n)) |k| {
                const r = s.range[k];
                out[k] = std.math.clamp(0, @min(r[0], r[1]), @max(r[0], r[1]));
            },
            .lab => {},
            else => {},
        }
    }

    /// Convert to sRGB, components in 0..1, with the default rendering
    /// intent (RelativeColorimetric).
    pub fn toRgb(cs: *const ColorSpace, c: []const f32) [3]f32 {
        return cs.toRgbDepth(c, .relative, 0);
    }

    /// Convert to sRGB with a rendering intent (only ICC profiles use it).
    pub fn toRgbIntent(cs: *const ColorSpace, c: []const f32, intent: Intent) [3]f32 {
        return cs.toRgbDepth(c, intent, 0);
    }

    fn toRgbDepth(cs: *const ColorSpace, c: []const f32, intent: Intent, depth: usize) [3]f32 {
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
            .icc => {
                const s = cs.icc orelse return .{ 0, 0, 0 };
                var v: [icc.max_channels]f32 = undefined;
                s.normalise(c, &v);
                return s.xf[@backingInt(intent)].evalNormalised(v[0..s.profile.n]);
            },
            .indexed => {
                const base = cs.base orelse return .{ 0, 0, 0 };
                const idx: u32 = @intFromFloat(std.math.clamp(@round(at(c, 0)), 0, @as(f32, @floatFromInt(cs.hival))));
                var comps: [max_components]f32 = undefined;
                const n = base.n;
                for (0..n) |k| {
                    const off = @as(usize, idx) * n + k;
                    const byte: f32 = if (off < cs.lookup.len) @floatFromInt(cs.lookup[off]) else 0;
                    comps[k] = if (base.family == .lab or base.family == .icc) labLookup(base, k, byte) else byte / 255;
                }
                return base.toRgbDepth(comps[0..n], intent, depth + 1);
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
                return alt.toRgbDepth(comps[0..alt.n], intent, depth + 1);
            },
            .pattern => {
                if (cs.base) |b| return b.toRgbDepth(c, intent, depth + 1);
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
            .icc => if (cs.icc) |s| (if (k < icc.max_channels) s.range[k] else .{ 0, 1 }) else .{ 0, 1 },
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
/// /ColorSpace resources. Results are allocated from `arena`. ICCBased
/// spaces use their /Alternate: see `loadCtx` for colour management.
pub fn load(doc: *Document, arena: Allocator, o: Object, resources: ?*const Dict) Error!*const ColorSpace {
    return loadDepth(.{ .doc = doc, .arena = arena }, o, resources, resources, 0);
}

/// `load` with colour management when `ctx.cms` is set: ICCBased spaces
/// through their profiles, device spaces through the Default* resources of
/// `resources` or the output intent.
pub fn loadCtx(ctx: Ctx, o: Object, resources: ?*const Dict) Error!*const ColorSpace {
    return loadDepth(ctx, o, resources, resources, 0);
}

/// DeviceGray, DeviceRGB or DeviceCMYK as selected by an operator (g, rg,
/// k, ...) or an image: the Default* space of `resources`, the output
/// intent's profile, or the device space itself.
pub fn device(ctx: Ctx, family: Family, resources: ?*const Dict) Error!*const ColorSpace {
    const i: usize = switch (family) {
        .gray => 0,
        .rgb => 1,
        else => 2,
    };
    const plain = [3]*const ColorSpace{ &ColorSpace.gray, &ColorSpace.rgb, &ColorSpace.cmyk };
    const cms = ctx.cms orelse return plain[i];
    if (resources) |r| {
        if ((try defaultsOf(ctx, cms, r))[i]) |d| return d;
    }
    return cms.output[i] orelse plain[i];
}

fn defaultsOf(ctx: Ctx, cms: *Cms, r: *const Dict) Error![3]?*const ColorSpace {
    if (cms.defaults.get(@intFromPtr(r))) |d| return d;
    var out: [3]?*const ColorSpace = .{ null, null, null };
    if (try ctx.doc.getDict(r, "ColorSpace")) |csd| {
        const names = [3][]const u8{ "DefaultGray", "DefaultRGB", "DefaultCMYK" };
        const ns = [3]usize{ 1, 3, 4 };
        // Kept with the cache; loaded without names or defaults, so a
        // default space can't refer to itself.
        const kctx: Ctx = .{ .doc = ctx.doc, .arena = ctx.keep, .cms = ctx.cms, .keep = ctx.keep };
        for (names, ns, 0..) |name, n, i| {
            const v = csd.get(name) orelse continue;
            const cs = loadDepth(kctx, v, null, null, 1) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (cs.n != n) continue;
            switch (cs.family) {
                .pattern, .indexed, .separation, .devicen => continue,
                else => {},
            }
            out[i] = cs;
        }
    }
    try cms.defaults.put(ctx.keep, @intFromPtr(r), out);
    return out;
}

/// `names`: the resources named spaces are looked up in (none inside a
/// named space); `res`: the resources of the operation, for Default*.
fn loadDepth(ctx: Ctx, o_in: Object, names: ?*const Dict, res: ?*const Dict, depth: usize) Error!*const ColorSpace {
    const doc = ctx.doc;
    const arena = ctx.arena;
    if (depth > 8) return error.InvalidColorSpace;
    const o = try doc.resolve(o_in);
    switch (o) {
        .name => |n| {
            if (deviceByName(n)) |f| return device(ctx, f, res);
            if (std.mem.eql(u8, n, "Pattern")) return &ColorSpace.pattern;
            // Named resource.
            if (names) |r| {
                if (try doc.getDict(r, "ColorSpace")) |csd| {
                    if (csd.get(n)) |v| return loadDepth(ctx, v, null, res, depth + 1);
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
                if (deviceByName(fam)) |f| return device(ctx, f, res);
                if (std.mem.eql(u8, fam, "Pattern")) return &ColorSpace.pattern;
            }
            if (std.mem.eql(u8, fam, "ICCBased")) {
                const so = (try arg(doc, arr, 1)) orelse return error.InvalidColorSpace;
                const s = so.asDict() orelse return error.InvalidColorSpace;
                if (ctx.cms) |cms| if (so.asStream()) |stream| {
                    const key = @intFromPtr(stream);
                    const cached = cms.spaces.get(key) orelse blk: {
                        const cs = try iccSpace(ctx, stream);
                        try cms.spaces.put(ctx.keep, key, cs);
                        break :blk cs;
                    };
                    if (cached) |cs| return cs;
                };
                if (s.get("Alternate")) |alt| {
                    if (loadDepth(ctx, alt, names, res, depth + 1)) |a| return a else |err| if (err == error.OutOfMemory) return err;
                }
                const n = (try doc.getInt(s, "N")) orelse 3;
                return device(ctx, switch (n) {
                    1 => .gray,
                    4 => .cmyk,
                    else => .rgb,
                }, res);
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
            if (std.mem.eql(u8, fam, "Indexed") or std.mem.eql(u8, fam, "I")) {
                const base = try loadDepth(ctx, (try arg(doc, arr, 1)) orelse return error.InvalidColorSpace, names, res, depth + 1);
                if (base.family == .indexed or base.family == .pattern or base.n == 0) return error.InvalidColorSpace;
                const hival_i = ((try arg(doc, arr, 2)) orelse return error.InvalidColorSpace).asInt() orelse return error.InvalidColorSpace;
                const hival: u32 = @intCast(std.math.clamp(hival_i, 0, 255));
                const lk = (try arg(doc, arr, 3)) orelse return error.InvalidColorSpace;
                const lookup: []const u8 = switch (lk) {
                    .string => |str| str.bytes,
                    .stream => |str| doc.decodeStream(str) catch return error.InvalidColorSpace,
                    else => return error.InvalidColorSpace,
                };
                cs.* = .{ .family = .indexed, .n = 1, .base = base, .hival = hival, .lookup = lookup };
                return cs;
            }
            if (std.mem.eql(u8, fam, "Separation") or std.mem.eql(u8, fam, "DeviceN")) {
                const is_sep = std.mem.eql(u8, fam, "Separation");
                const colorants = (try arg(doc, arr, 1)) orelse return error.InvalidColorSpace;
                var n: usize = 1;
                var none = false;
                if (is_sep) {
                    none = colorants.isName("None");
                } else {
                    const na = colorants.asArray() orelse return error.InvalidColorSpace;
                    n = na.items.len;
                    if (n == 0 or n > max_components) return error.InvalidColorSpace;
                    none = true;
                    for (na.items) |it| {
                        if (!(try doc.resolve(it)).isName("None")) none = false;
                    }
                }
                const alt = try loadDepth(ctx, (try arg(doc, arr, 2)) orelse return error.InvalidColorSpace, names, res, depth + 1);
                if (alt.family == .pattern or alt.n == 0) return error.InvalidColorSpace;
                const tint = function.load(doc, arena, (try arg(doc, arr, 3)) orelse return error.InvalidColorSpace) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidColorSpace,
                };
                cs.* = .{ .family = if (is_sep) .separation else .devicen, .n = n, .base = alt, .tint = tint, .none = none };
                return cs;
            }
            if (std.mem.eql(u8, fam, "Pattern")) {
                const base = try loadDepth(ctx, (try arg(doc, arr, 1)) orelse return error.InvalidColorSpace, names, res, depth + 1);
                cs.* = .{ .family = .pattern, .n = base.n, .base = base };
                return cs;
            }
            if (deviceByName(fam)) |f| return device(ctx, f, res);
            return error.InvalidColorSpace;
        },
        else => return error.InvalidColorSpace,
    }
}

/// The colour space of an ICC profile stream (ICCBased), kept in
/// `ctx.keep`; null when the profile is unusable. A profile that is sRGB
/// gives the device space, so such pages render as before.
fn iccSpace(ctx: Ctx, stream: *const object.Stream) Error!?*const ColorSpace {
    const doc = ctx.doc;
    const n_i = (try doc.getInt(stream.dict, "N")) orelse return null;
    if (n_i < 1 or n_i > icc.max_channels) return null;
    const n: usize = @intCast(n_i);
    const bytes = doc.decodeStream(stream) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const space = (try profileSpace(ctx.keep, bytes, n)) orelse return null;
    if (try doc.getArray(stream.dict, "Range")) |ra| {
        if (ra.items.len >= 2 * n) for (0..n) |k| {
            const lo = (try doc.resolve(ra.items[2 * k])).asNumber() orelse continue;
            const hi = (try doc.resolve(ra.items[2 * k + 1])).asNumber() orelse continue;
            if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or @abs(lo) > 1e6 or @abs(hi) > 1e6) continue;
            space.range[k] = .{ @floatCast(lo), @floatCast(hi) };
        };
    }
    if (space.isSrgb()) return if (n == 1) &ColorSpace.gray else &ColorSpace.rgb;
    const cs = try ctx.keep.create(ColorSpace);
    cs.* = .{ .family = .icc, .n = n, .icc = space };
    return cs;
}

fn profileSpace(arena: Allocator, bytes: []const u8, n: usize) Allocator.Error!?*IccSpace {
    const prof = icc.parse(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (prof.n != n) return null;
    const space = try arena.create(IccSpace);
    space.* = .init(prof);
    return space;
}

/// A colour space for an ICC profile's bytes with `n` components (for
/// image formats that carry their own profile, such as JPEG 2000), or null
/// when the profile is unusable or doesn't have `n` channels. `arena` must
/// outlive the result, `bytes` too.
pub fn fromProfile(arena: Allocator, bytes: []const u8, n: usize) Allocator.Error!?*const ColorSpace {
    if (n < 1 or n > icc.max_channels) return null;
    const space = (try profileSpace(arena, bytes, n)) orelse return null;
    if (space.isSrgb()) return if (n == 1) &ColorSpace.gray else &ColorSpace.rgb;
    const cs = try arena.create(ColorSpace);
    cs.* = .{ .family = .icc, .n = n, .icc = space };
    return cs;
}

/// The output intent of a page or the document (ISO 32000-2 14.11.5): the
/// first /OutputIntents entry with a usable /DestOutputProfile, PDF/X
/// before others; page intents win. Sets `cms.output`.
pub fn loadOutputIntent(ctx: Ctx, page: ?*const Dict) document.Error!void {
    const cms = ctx.cms orelse return;
    cms.output = .{ null, null, null };
    const doc = ctx.doc;
    var arr: ?*object.Array = null;
    if (page) |pg| arr = try doc.getArray(pg, "OutputIntents");
    if (arr == null) {
        const cat = doc.catalog() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        arr = try doc.getArray(cat, "OutputIntents");
    }
    const list = arr orelse return;
    for ([_]bool{ true, false }) |pdfx_only| {
        for (list.items, 0..) |item, i| {
            if (i >= 64) break;
            const d = (try doc.resolve(item)).asDict() orelse continue;
            const is_x = if (try doc.getName(d, "S")) |sn| std.mem.eql(u8, sn, "GTS_PDFX") else false;
            if (pdfx_only != is_x) continue;
            const stream = (try doc.getStream(d, "DestOutputProfile")) orelse continue;
            const space = (try outputSpace(ctx, cms, stream)) orelse continue;
            const i_dev: usize = switch (space.n) {
                1 => 0,
                3 => 1,
                4 => 2,
                else => continue,
            };
            cms.output[i_dev] = space;
            return;
        }
    }
}

fn outputSpace(ctx: Ctx, cms: *Cms, stream: *const object.Stream) Allocator.Error!?*const ColorSpace {
    // Cached under the stream address + 1, apart from the ICCBased use of
    // the same stream (whose initial colour differs).
    const key = @intFromPtr(stream) + 1;
    if (cms.spaces.get(key)) |c| return c;
    var result: ?*const ColorSpace = null;
    const bytes = ctx.doc.decodeStream(stream) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (bytes) |b| if (icc.parse(ctx.keep, b)) |prof| {
        if (prof.n == 1 or prof.n == 3 or prof.n == 4) {
            const space = try ctx.keep.create(IccSpace);
            space.* = .init(prof);
            const fam: Family = switch (prof.n) {
                1 => .gray,
                3 => .rgb,
                else => .cmyk,
            };
            if (space.isSrgb()) {
                result = if (prof.n == 1) &ColorSpace.gray else &ColorSpace.rgb;
            } else {
                const cs = try ctx.keep.create(ColorSpace);
                cs.* = .{ .family = .icc, .n = prof.n, .icc = space, .device = fam };
                result = cs;
            }
        }
    } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    try cms.spaces.put(ctx.keep, key, result);
    return result;
}

fn deviceByName(n: []const u8) ?Family {
    const eql = std.mem.eql;
    if (eql(u8, n, "DeviceGray") or eql(u8, n, "G") or eql(u8, n, "CalGray")) return .gray;
    if (eql(u8, n, "DeviceRGB") or eql(u8, n, "RGB") or eql(u8, n, "CalRGB")) return .rgb;
    if (eql(u8, n, "DeviceCMYK") or eql(u8, n, "CMYK") or eql(u8, n, "CalCMYK")) return .cmyk;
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

test "ICC image tables stay within a memory budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/icc", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    const bytes = dir.readFileAlloc(io, "rgb-wide.icc", a, .unlimited) catch return error.SkipZigTest;
    const cs = (try fromProfile(a, bytes, 3)).?;
    try testing.expectEqual(Family.icc, cs.family);
    try testing.expect(try fromProfile(a, bytes, 4) == null);
    var cms: Cms = .{};
    const t = (try cs.icc.?.table(&cms, a, .relative)).?;
    try testing.expect(cms.table_bytes > 0);
    cms.table_bytes = Cms.max_table_bytes;
    try testing.expect(try cs.icc.?.table(&cms, a, .perceptual) == null);
    try testing.expectEqual(t, (try cs.icc.?.table(&cms, a, .relative)).?);
}
