//! Colour conversions of the JPEG 2000 decoder (jpx.zig): the colour spaces
//! of JPX colour specification boxes (ITU-T T.801 M.11.7) that become sRGB,
//! grey or CMYK samples.
//!
//! Enumerated colour spaces (T.801 Table M.25, T.800 Table I.10):
//!   - bi-level(1) inverted to grey; CMY inverted to RGB; YCCK, YCbCr(2) of
//!     the inverted CMY plus K, to CMYK;
//!   - sYCC (IEC 61966-2-1 Amd 1): BT.601's matrix at full range;
//!   - YCbCr(2), uncalibrated (sRGB's primaries and transfer), at full
//!     range; YCbCr(3), "based on BT.601", at video range, likewise;
//!   - YCbCr(1): BT.601's matrix at video range, BT.709's primaries and
//!     transfer, as T.801 describes it and Kakadu reads it;
//!   - YPbPr(1125/60) and YPbPr(1250/50) (BT.709-3 part 1): BT.709's and
//!     BT.601's matrices at video range, BT.709's and EBU's primaries, and
//!     BT.709's transfer;
//!   - PhotoYCC (Kodak Photo CD): the inverse of Y = 255/1.402·Y′,
//!     C1 = 111.40·(B′−Y′) + 156, C2 = 135.64·(R′−Y′) + 137 at 8 bits
//!     (scaled to other depths), with BT.709's primaries and transfer
//!     extended beyond 1 and below 0;
//!   - CIELab (M.11.7.4.1): the ranges and offsets of the EP field or their
//!     defaults, unsigned and signed channels, the standard illuminants and
//!     colour temperatures (CIE daylight from 4000 K, the Planckian locus
//!     below), with Bradford adaptation to D65;
//!   - CIEJab (M.11.7.4.2): J, a = C·cos h and b = C·sin h of CIECAM97s
//!     (CIE 131), inverted under the viewing conditions T.801 leaves open:
//!     D65 white, adapting luminance 16 cd/m² (a fifth of sRGB's 80 cd/m²
//!     display), background Yb = 20, average surround (F = 1, c = 0.69,
//!     FLL = 1, Nc = 1) and the model's degree of adaptation. CIE 131's
//!     preliminary opponent dimensions are not used: they span about ±2 for
//!     sRGB colours, which the default ranges (255) could not hold;
//!   - e-sRGB (PIMA 7667: 255·2^(n−9)·R′ + 2^(n−2) + 2^(n−3), the formula
//!     used at every depth) and e-sYCC (PIMA 7667 Annex B, equations B7 to
//!     B9);
//!   - ROMM-RGB (ISO 22028-2), with Bradford adaptation from D50;
//!   - scRGB and scRGB grey (IEC 61966-2-2): 8192·x + 4096 at 16 bits for
//!     scRGB channels of 14 bits or more, and otherwise, and for grey, the
//!     scRGB-nl encoding 1280·x′ + 1024 at 12 bits, scaled to the depth.
//!
//! Parameterized colour spaces (ITU-T H.273 code points, T.801 M.11.7.3.4):
//!   - matrices 0 (identity: the components are G, B and R, equations 48 to
//!     50), 1, 4, 5, 6, 7, 9 and 12 (KR and KB, from the primaries for 12),
//!     8 (YCgCo, and YCgCo-R when the chroma depth is one more), 10 and 13
//!     (constant luminance), 11 (Y′D′zD′x), 14 (ICtCp, for PQ and for HLG),
//!     15 (IPT-C2), 16 and 17 (YCgCo-Re and YCgCo-Ro), and 2 taken as RGB;
//!   - video and full range (equations 27 to 38);
//!   - colour primaries 1, 2 (sRGB's), 4 to 12 and 22, with Bradford
//!     adaptation of other whites to D65; 10 is CIE XYZ, unadapted;
//!   - transfer characteristics 1, 2 (sRGB's) and 4 to 18, inverted to
//!     linear light: BT.709's and SMPTE 240M's scene light, the extended
//!     xvYCC and BT.1361 curves, sRGB extended beyond 0 and 1,
//!     PQ with 203 cd/m² as white (BT.2408) and HLG through BT.2100's OOTF
//!     for a 1000 cd/m² display, likewise relative to 203 cd/m²;
//!   - one channel is grey: luma through the transfer characteristics.
//! Reserved code points are not supported.
//!
//! Out-of-gamut colours (outside sRGB, or below black or above white) are
//! mapped to the nearest sRGB colour in CIELAB (D65), as ISO 32000-2
//! 8.6.5.8 asks for the default rendering intent (RelativeColorimetric).
//! Device spaces (CMY, CMYK, YCCK, bi-level) are clipped.

const std = @import("std");

pub const V3 = [3]f64;
pub const M3 = [3][3]f64;

/// A colour channel the conversion reads.
pub const Channel = struct {
    /// Precision of the stored values (1-16).
    prec: u8,
    /// Precision of the channel (1-38): values of deeper channels are stored
    /// scaled to 16 bits.
    full: u8,
    signed: bool,
};

/// What a colour specification box says (method 1 or 5).
pub const Spec = struct {
    /// 1 enumerated, 5 parameterized.
    method: u8,
    enumcs: u32 = 0,
    /// Enumerated parameters (CIELab, CIEJab).
    ep: []const u8 = &.{},
    /// H.273 code points.
    primaries: u16 = 2,
    transfer: u16 = 2,
    matrix: u16 = 2,
    full_range: bool = false,
};

pub const Target = enum { gray, rgb, cmyk };

const Kind = enum {
    /// Samples are already in the target space.
    none,
    invert,
    cmy,
    ycck,
    sycc,
    /// Y′CbCr with KR and KB, to R′G′B′ for `disp`.
    ycc,
    photo,
    esycc,
    /// R′G′B′ code values: (v·scale − offset) / span.
    rgb,
    /// GBR (H.273 matrix 0).
    gbr,
    ycgco,
    cl,
    ydzdx,
    lms,
    lab,
    jab,
    romm,
    /// One channel of luma for `disp`.
    luma,
};

pub const Converter = struct {
    kind: Kind = .none,
    target: Target = .rgb,
    /// Channels converted, the first ones of every pixel; the result
    /// replaces them (as many channels).
    n: u8 = 0,
    ch: [4]Chan = undefined,
    /// Y′CbCr: luma weights, video range.
    kr: f64 = 0.299,
    kb: f64 = 0.114,
    video: bool = false,
    /// .rgb: offset and span of the code values (per channel, in the
    /// channel's full depth).
    offset: V3 = .{ 0, 0, 0 },
    span: V3 = .{ 1, 1, 1 },
    /// YCgCo-R (H.273 equations 58 to 65), and the depth of RGB.
    ycgco_r: bool = false,
    rgb_bits: u8 = 8,
    /// Constant luminance: NB, PB, NR, PR (H.273 equations 72 to 75).
    cl: [4]f64 = .{ 0, 0, 0, 0 },
    /// ICtCp and IPT-C2: I′C′C′ to L′M′S′, and LMS to RGB.
    to_lms: M3 = undefined,
    lms_to_rgb: M3 = undefined,
    disp: Display = .{},
    lab: Lab = .{},
    cam: Cam97 = .{},

    const Chan = struct {
        /// Largest stored value, and the factor to the channel's full depth.
        max: f64,
        scale: f64,
        prec: u8,
        full: u8,
        signed: bool,
    };

    /// The conversion of `spec` for colour channels `chans`, or null when
    /// the colour space is not supported or does not fit the channels.
    pub fn init(spec: Spec, chans: []const Channel) ?Converter {
        var c: Converter = .{};
        for (chans[0..@min(chans.len, 4)], 0..) |ch, i| {
            const prec = @max(ch.prec, 1);
            c.ch[i] = .{
                .max = std.math.ldexp(@as(f64, 1), prec) - 1,
                .scale = std.math.ldexp(@as(f64, 1), @as(i32, ch.full) - prec),
                .prec = prec,
                .full = @max(ch.full, prec),
                .signed = ch.signed,
            };
        }
        const n = chans.len;
        if (spec.method == 1) {
            if (!c.enumerated(spec, n)) return null;
        } else if (spec.method == 5) {
            if (!c.parameterized(spec, n)) return null;
        } else return null;
        return c;
    }

    fn enumerated(c: *Converter, spec: Spec, n: usize) bool {
        switch (spec.enumcs) {
            16 => c.set(.none, .rgb, 3, n) orelse return false,
            17 => c.set(.none, .gray, 1, n) orelse return false,
            15 => c.set(.none, .gray, 1, n) orelse return false,
            0 => c.set(.invert, .gray, 1, n) orelse return false,
            12 => c.set(.none, .cmyk, 4, n) orelse return false,
            13 => c.set(.ycck, .cmyk, 4, n) orelse return false,
            11 => c.set(.cmy, .rgb, 3, n) orelse return false,
            18 => c.set(.sycc, .rgb, 3, n) orelse return false,
            3 => c.set(.ycc, .rgb, 3, n) orelse return false,
            4 => {
                c.set(.ycc, .rgb, 3, n) orelse return false;
                c.video = true;
            },
            1 => {
                c.set(.ycc, .rgb, 3, n) orelse return false;
                c.video = true;
                c.disp = Display.init(.bt709, 1);
            },
            22 => {
                c.set(.ycc, .rgb, 3, n) orelse return false;
                c.video = true;
                c.kr = 0.2126;
                c.kb = 0.0722;
                c.disp = Display.init(.bt709, 1);
            },
            23 => {
                c.set(.ycc, .rgb, 3, n) orelse return false;
                c.video = true;
                c.disp = Display.init(.bt709, 5);
            },
            9 => {
                c.set(.photo, .rgb, 3, n) orelse return false;
                c.disp = Display.init(.bt709, 1);
            },
            14 => {
                c.set(.lab, .rgb, 3, n) orelse return false;
                c.lab = Lab.init(spec.ep, c.ch, false);
            },
            19 => {
                c.set(.jab, .rgb, 3, n) orelse return false;
                c.lab = Lab.init(spec.ep, c.ch, true);
                c.cam = Cam97.init();
            },
            20 => {
                c.set(.rgb, .rgb, 3, n) orelse return false;
                for (0..3) |i| {
                    // PIMA 7667 (4.4.2): 255·2^(n−9) per unit, offset 2^(n−2) + 2^(n−3).
                    const f: i32 = c.ch[i].full;
                    c.span[i] = 255 * std.math.ldexp(@as(f64, 1), f - 9);
                    c.offset[i] = std.math.ldexp(@as(f64, 3), f - 3);
                }
            },
            24 => c.set(.esycc, .rgb, 3, n) orelse return false,
            21 => {
                c.set(.romm, .rgb, 3, n) orelse return false;
                c.lab.to_srgb = adaptedToSrgb(romm_to_xyz, d50);
            },
            25 => {
                c.set(.rgb, .rgb, 3, n) orelse return false;
                for (0..3) |i| {
                    const f: i32 = c.ch[i].full;
                    if (f >= 14) {
                        // scRGB: 8192·x + 4096 at 16 bits, linear.
                        c.span[i] = std.math.ldexp(@as(f64, 1), f - 3);
                        c.offset[i] = std.math.ldexp(@as(f64, 1), f - 4);
                    } else {
                        // scRGB-nl: 1280·x′ + 1024 at 12 bits.
                        c.span[i] = 1280 * std.math.ldexp(@as(f64, 1), f - 12);
                        c.offset[i] = std.math.ldexp(@as(f64, 1), f - 2);
                    }
                }
                c.disp = Display.init(if (c.ch[0].full >= 14) .linear else .srgb, 1);
            },
            26 => {
                c.set(.luma, .gray, 1, n) orelse return false;
                const f: i32 = c.ch[0].full;
                c.span[0] = 1280 * std.math.ldexp(@as(f64, 1), f - 12);
                c.offset[0] = std.math.ldexp(@as(f64, 1), f - 2);
            },
            else => return false,
        }
        return true;
    }

    fn parameterized(c: *Converter, spec: Spec, n: usize) bool {
        const tc = Transfer.fromH273(spec.transfer) orelse return false;
        if (primaries(spec.primaries) == null) return false;
        c.disp = Display.init(tc, spec.primaries);
        c.video = !spec.full_range;
        if (n < 3) {
            if (n < 1) return false;
            c.set(.luma, .gray, 1, n) orelse return false;
            c.span[0] = 0;
            return true;
        }
        c.set(.ycc, .rgb, 3, n) orelse return false;
        switch (spec.matrix) {
            0 => c.kind = .gbr,
            2 => c.kind = .rgb,
            1 => {
                c.kr = 0.2126;
                c.kb = 0.0722;
            },
            4 => {
                c.kr = 0.30;
                c.kb = 0.11;
            },
            5, 6 => {},
            7 => {
                c.kr = 0.212;
                c.kb = 0.087;
            },
            9, 10 => {
                c.kr = 0.2627;
                c.kb = 0.0593;
            },
            12, 13 => {
                const k = lumaWeights(spec.primaries);
                c.kr = k[0];
                c.kb = k[2];
            },
            8, 16, 17 => {
                c.kind = .ycgco;
                const by = c.ch[0].prec;
                c.ycgco_r = spec.matrix != 8 or c.ch[1].prec == by + 1;
                const drop: u8 = switch (spec.matrix) {
                    16 => 2,
                    17 => 1,
                    else => 0,
                };
                if (by <= drop) return false;
                c.rgb_bits = by - drop;
            },
            11 => c.kind = .ydzdx,
            14, 15 => {
                c.kind = .lms;
                const rgb_to_lms: M3 = if (spec.matrix == 14)
                    .{ .{ 1688, 2146, 262 }, .{ 683, 2951, 462 }, .{ 99, 309, 3688 } }
                else
                    .{ .{ 1747, 2169, 180 }, .{ 673, 3029, 394 }, .{ 50, 207, 3839 } };
                const from_lms: M3 = if (spec.matrix == 15)
                    .{ .{ 1638, 1638, 820 }, .{ 18248, -19870, 1622 }, .{ 3300, 1463, -4763 } }
                else if (spec.transfer == 18)
                    .{ .{ 2048, 2048, 0 }, .{ 3625, -7465, 3840 }, .{ 9500, -9212, -288 } }
                else
                    .{ .{ 2048, 2048, 0 }, .{ 6610, -13613, 7003 }, .{ 17933, -17390, -543 } };
                c.lms_to_rgb = inverse(scale3(rgb_to_lms, 1.0 / 4096.0)) orelse return false;
                c.to_lms = inverse(scale3(from_lms, 1.0 / 4096.0)) orelse return false;
            },
            else => return false,
        }
        if (spec.matrix == 10 or spec.matrix == 13) {
            c.kind = .cl;
            c.cl = .{ tc.encode(1 - c.kb), 1 - tc.encode(c.kb), tc.encode(1 - c.kr), 1 - tc.encode(c.kr) };
        }
        if (c.kind == .rgb) {
            for (0..3) |i| {
                c.span[i] = c.ch[i].max * c.ch[i].scale;
                c.offset[i] = 0;
                if (c.video) {
                    const s = std.math.ldexp(@as(f64, 1), @as(i32, c.ch[i].full) - 8);
                    c.span[i] = 219 * s;
                    c.offset[i] = 16 * s;
                }
            }
        }
        return true;
    }

    /// How many channels apply converts: 0 when the samples are already in
    /// the target space.
    pub fn converts(c: *const Converter) usize {
        return if (c.kind == .none) 0 else c.n;
    }

    /// Sets the kind when there are at least `want` channels.
    fn set(c: *Converter, kind: Kind, target: Target, want: u8, have: usize) ?void {
        if (have < want) return null;
        c.kind = kind;
        c.target = target;
        c.n = want;
        if (kind == .rgb or kind == .luma) for (0..want) |i| {
            c.span[i] = c.ch[i].max * c.ch[i].scale;
        };
    }

    /// Converts the first `n` channels of a pixel in place; results are
    /// scaled to 0..out_max.
    pub fn apply(c: *const Converter, px: []u32, out_max: f64) void {
        if (c.kind == .none) return;
        if (c.kind == .sycc) return c.sycc(px, out_max);
        var v: [4]f64 = undefined;
        for (0..c.n) |i| v[i] = @floatFromInt(px[i]);
        var o: [4]f64 = .{ 0, 0, 0, 0 };
        switch (c.kind) {
            .none, .sycc => unreachable,
            .invert => o[0] = 1 - v[0] / c.ch[0].max,
            .cmy => for (0..3) |i| {
                o[i] = 1 - v[i] / c.ch[i].max;
            },
            .ycck => {
                const rgb = yccToRgb(c.yUnit(v[0]), c.cUnit(v[1], 1), c.cUnit(v[2], 2), 0.299, 0.114);
                o = .{ 1 - rgb[0], 1 - rgb[1], 1 - rgb[2], v[3] / c.ch[3].max };
            },
            .ycc => o3(&o, c.disp.rgb(yccToRgb(c.yUnit(v[0]), c.cUnit(v[1], 1), c.cUnit(v[2], 2), c.kr, c.kb))),
            .photo => {
                // Kodak's encoding at 8 bits: Y = 255/1.402·Y′,
                // C1 = 111.40·(B′ − Y′) + 156, C2 = 135.64·(R′ − Y′) + 137.
                const y8 = v[0] * 255 / c.ch[0].max;
                const c1 = v[1] * 255 / c.ch[1].max;
                const c2 = v[2] * 255 / c.ch[2].max;
                const y = 1.402 * y8 / 255;
                const b = y + (c1 - 156) / 111.40;
                const r = y + (c2 - 137) / 135.64;
                const g = (y - 0.299 * r - 0.114 * b) / 0.587;
                o3(&o, c.disp.rgb(.{ r, g, b }));
            },
            .esycc => {
                // PIMA 7667 B.2: B7, B8 and the matrix of B9.
                const y = v[0] / c.ch[0].max;
                const cb = (v[1] - (c.ch[1].max + 1) / 2) / c.ch[1].max;
                const cr = (v[2] - (c.ch[2].max + 1) / 2) / c.ch[2].max;
                o3(&o, c.disp.rgb(.{ y + 2.804 * cr, y - 0.6882 * cb - 1.4282 * cr, y + 3.5440 * cb + 0.0003 * cr }));
            },
            .rgb => {
                var e: V3 = undefined;
                for (0..3) |i| e[i] = (v[i] * c.ch[i].scale - c.offset[i]) / c.span[i];
                o3(&o, c.disp.rgb(e));
            },
            .gbr => {
                var e: V3 = undefined;
                for (0..3) |i| e[i] = c.rgbUnit(v[i], c.ch[i].prec);
                o3(&o, c.disp.rgb(.{ e[2], e[0], e[1] }));
            },
            .ycgco => {
                // H.273 equations 54 to 57, or 62 to 65 (integers).
                const y: i64 = @intCast(px[0]);
                const half_c: i64 = @as(i64, 1) << @intCast(c.ch[1].prec - 1);
                const cg = @as(i64, @intCast(px[1])) - half_c;
                const co = @as(i64, @intCast(px[2])) - half_c;
                var r: i64 = undefined;
                var g: i64 = undefined;
                var b: i64 = undefined;
                var hi: i64 = undefined;
                if (c.ycgco_r) {
                    const t = y - (cg >> 1);
                    g = t + cg;
                    b = t - (co >> 1);
                    r = b + co;
                    hi = (@as(i64, 1) << @intCast(c.rgb_bits)) - 1;
                } else {
                    const t = y - cg;
                    g = y + cg;
                    b = t - co;
                    r = t + co;
                    hi = (@as(i64, 1) << @intCast(c.ch[0].prec)) - 1;
                }
                const rgb: [3]i64 = .{ r, g, b };
                var e: V3 = undefined;
                for (0..3) |i| e[i] = c.rgbUnit(@floatFromInt(std.math.clamp(rgb[i], 0, hi)), c.rgb_bits);
                o3(&o, c.disp.rgb(e));
            },
            .cl => {
                // H.273 equations 66 to 75 inverted.
                const tc = c.disp.transfer;
                const y = c.yUnit(v[0]);
                const pb = c.cUnit(v[1], 1);
                const pr = c.cUnit(v[2], 2);
                const eb = y + 2 * pb * (if (pb <= 0) c.cl[0] else c.cl[1]);
                const er = y + 2 * pr * (if (pr <= 0) c.cl[2] else c.cl[3]);
                const ly = tc.decode(y);
                const lb = tc.decode(eb);
                const lr = tc.decode(er);
                const lg = (ly - c.kr * lr - c.kb * lb) / (1 - c.kr - c.kb);
                o3(&o, c.disp.linear(.{ lr, lg, lb }));
            },
            .ydzdx => {
                // H.273 equations 76 to 78 inverted.
                const y = c.yUnit(v[0]);
                const dz = c.cUnit(v[1], 1);
                const dx = c.cUnit(v[2], 2);
                o3(&o, c.disp.rgb(.{ 2 * dx + 0.991902 * y, y, (2 * dz + y) / 0.986566 }));
            },
            .lms => {
                const e = mul(c.to_lms, .{ c.yUnit(v[0]), c.cUnit(v[1], 1), c.cUnit(v[2], 2) });
                const tc = c.disp.transfer;
                o3(&o, c.disp.linear(mul(c.lms_to_rgb, .{ tc.decode(e[0]), tc.decode(e[1]), tc.decode(e[2]) })));
            },
            .lab => {
                const e = c.lab.values(v[0..3].*);
                const fy = (e[0] + 16) / 116;
                const f: V3 = .{ fy + e[1] / 500, fy, fy - e[2] / 200 };
                var xyz: V3 = undefined;
                for (0..3) |i| xyz[i] = c.lab.white[i] * labInverse(f[i]);
                o3(&o, srgbFromLinear(mul(c.lab.to_srgb, xyz)));
            },
            .jab => {
                const e = c.lab.values(v[0..3].*);
                const chroma = @sqrt(e[1] * e[1] + e[2] * e[2]);
                var h = std.math.radiansToDegrees(std.math.atan2(e[2], e[1]));
                if (h < 0) h += 360;
                const xyz = c.cam.toXyz(e[0], chroma, h);
                o3(&o, srgbFromLinear(mul(xyz_to_srgb, .{ xyz[0] / 100, xyz[1] / 100, xyz[2] / 100 })));
            },
            .romm => {
                // ISO 22028-2: gamma 1.8 with a linear segment below 1/512.
                var lin: V3 = undefined;
                for (0..3) |i| {
                    const e = v[i] / c.ch[i].max;
                    lin[i] = if (e < 16.0 / 512.0) e / 16 else std.math.pow(f64, e, 1.8);
                }
                o3(&o, srgbFromLinear(mul(c.lab.to_srgb, lin)));
            },
            .luma => {
                const e = if (c.span[0] != 0)
                    (v[0] * c.ch[0].scale - c.offset[0]) / c.span[0]
                else
                    c.yUnit(v[0]);
                o[0] = c.disp.gray(e);
            },
        }
        for (0..c.n) |i| {
            const x = std.math.clamp(if (std.math.isNan(o[i])) 0 else o[i], 0, 1);
            px[i] = @intFromFloat(@round(x * out_max));
        }
    }

    fn o3(o: *[4]f64, rgb: V3) void {
        o.* = .{ rgb[0], rgb[1], rgb[2], 0 };
    }

    /// Luma (channel 0) in 0..1: full range or video range.
    fn yUnit(c: *const Converter, v: f64) f64 {
        const ch = c.ch[0];
        if (!c.video) return v / ch.max;
        const s = std.math.ldexp(@as(f64, 1), @as(i32, ch.prec) - 8);
        return (v / s - 16) / 219;
    }

    /// Chroma in −0.5..0.5: full range or video range.
    fn cUnit(c: *const Converter, v: f64, i: usize) f64 {
        const ch = c.ch[i];
        if (!c.video) return (v - (ch.max + 1) / 2) / ch.max;
        const s = std.math.ldexp(@as(f64, 1), @as(i32, ch.prec) - 8);
        return (v / s - 128) / 224;
    }

    /// An RGB sample of `bits` bits in 0..1 (H.273 equations 27 to 35).
    fn rgbUnit(c: *const Converter, v: f64, bits: u8) f64 {
        if (!c.video) return v / (std.math.ldexp(@as(f64, 1), bits) - 1);
        const s = std.math.ldexp(@as(f64, 1), @as(i32, bits) - 8);
        return (v / s - 16) / 219;
    }

    /// sYCC the way OpenJPEG's tools convert it, for colours inside sRGB;
    /// colours outside are mapped.
    fn sycc(c: *const Converter, px: []u32, out_max: f64) void {
        const pmax: i32 = @intFromFloat(c.ch[0].max);
        const ob: i32 = @intFromFloat((c.ch[1].max + 1) / 2);
        const or_: i32 = @intFromFloat((c.ch[2].max + 1) / 2);
        const y: i32 = @intCast(px[0]);
        const cbf: f32 = @floatFromInt(@as(i32, @intCast(px[1])) - ob);
        const crf: f32 = @floatFromInt(@as(i32, @intCast(px[2])) - or_);
        const r = y + @as(i32, @intFromFloat(1.402 * crf));
        const g = y - @as(i32, @intFromFloat(0.344 * cbf + 0.714 * crf));
        const b = y + @as(i32, @intFromFloat(1.772 * cbf));
        if (r >= 0 and r <= pmax and g >= 0 and g <= pmax and b >= 0 and b <= pmax) {
            const rgb: [3]i32 = .{ r, g, b };
            for (0..3) |i| {
                const x: f64 = @floatFromInt(rgb[i]);
                px[i] = @intFromFloat(@round(x * out_max / c.ch[0].max));
            }
            return;
        }
        var v: V3 = undefined;
        for (0..3) |i| v[i] = @floatFromInt(px[i]);
        const e = c.disp.rgb(yccToRgb(c.yUnit(v[0]), c.cUnit(v[1], 1), c.cUnit(v[2], 2), 0.299, 0.114));
        for (0..3) |i| px[i] = @intFromFloat(@round(std.math.clamp(e[i], 0, 1) * out_max));
    }
};

fn yccToRgb(y: f64, cb: f64, cr: f64, kr: f64, kb: f64) V3 {
    const r = y + 2 * (1 - kr) * cr;
    const b = y + 2 * (1 - kb) * cb;
    const g = (y - kr * r - kb * b) / (1 - kr - kb);
    return .{ r, g, b };
}

// Transfer characteristics

pub const Transfer = enum {
    /// IEC 61966-2-1, extended to negative values and beyond 1 (odd
    /// symmetric), as sYCC, e-sRGB and scRGB-nl use it.
    srgb,
    /// BT.709 (and BT.601, BT.2020) scene light, odd symmetric: also
    /// IEC 61966-2-4 (xvYCC) and PhotoYCC's extended range.
    bt709,
    bt1361,
    gamma22,
    gamma28,
    smpte240,
    linear,
    log100,
    log316,
    pq,
    hlg,
    st428,

    const a709 = 1.099296826809442;
    const b709 = 0.018053968510807;

    pub fn fromH273(tc: u16) ?Transfer {
        return switch (tc) {
            1, 6, 14, 15, 11 => .bt709,
            2, 13 => .srgb,
            4 => .gamma22,
            5 => .gamma28,
            7 => .smpte240,
            8 => .linear,
            9 => .log100,
            10 => .log316,
            12 => .bt1361,
            16 => .pq,
            17 => .st428,
            18 => .hlg,
            else => null,
        };
    }

    /// Non-linear signal to linear light (1 = reference white, scene light
    /// for HLG; PQ in units of 10000 cd/m²).
    pub fn decode(t: Transfer, v: f64) f64 {
        if (!std.math.isFinite(v)) return 0;
        const s: f64 = if (v < 0) -1 else 1;
        const a = @abs(v);
        return switch (t) {
            .srgb => s * (if (a <= 0.04045) a / 12.92 else std.math.pow(f64, (a + 0.055) / 1.055, 2.4)),
            .bt709 => s * (if (a < 4.5 * b709) a / 4.5 else std.math.pow(f64, (a + a709 - 1) / a709, 1.0 / 0.45)),
            .bt1361 => if (v >= -4.5 * b709 / 4.0)
                (if (v < 4.5 * b709) v / 4.5 else std.math.pow(f64, (v + a709 - 1) / a709, 1.0 / 0.45))
            else
                -std.math.pow(f64, (-4 * v + a709 - 1) / a709, 1.0 / 0.45) / 4,
            .gamma22 => s * std.math.pow(f64, a, 2.2),
            .gamma28 => s * std.math.pow(f64, a, 2.8),
            .smpte240 => s * (if (a < 4 * 0.0228) a / 4 else std.math.pow(f64, (a + 0.1115) / 1.1115, 1.0 / 0.45)),
            .linear => v,
            .log100 => if (v <= 0) 0 else std.math.pow(f64, 10, 2 * (v - 1)),
            .log316 => if (v <= 0) 0 else std.math.pow(f64, 10, 2.5 * (v - 1)),
            .pq => blk: {
                if (v <= 0) break :blk 0;
                const m1 = 2610.0 / 16384.0;
                const m2 = 2523.0 / 4096.0 * 128.0;
                const c1 = 3424.0 / 4096.0;
                const c2 = 2413.0 / 4096.0 * 32.0;
                const c3 = 2392.0 / 4096.0 * 32.0;
                const p = std.math.pow(f64, @min(v, 1), 1.0 / m2);
                break :blk std.math.pow(f64, @max(p - c1, 0) / (c2 - c3 * p), 1.0 / m1);
            },
            .hlg => blk: {
                if (v <= 0) break :blk 0;
                const ha = 0.17883277;
                const hb = 1 - 4 * ha;
                const hc = 0.5 - ha * @log(4 * ha);
                break :blk if (v <= 0.5) v * v / 3 else (@exp((v - hc) / ha) + hb) / 12;
            },
            .st428 => if (v <= 0) 0 else 52.37 / 48.0 * std.math.pow(f64, v, 2.6),
        };
    }

    /// Linear light to the non-linear signal (the inverse of decode).
    pub fn encode(t: Transfer, l: f64) f64 {
        if (!std.math.isFinite(l)) return 0;
        const s: f64 = if (l < 0) -1 else 1;
        const a = @abs(l);
        return switch (t) {
            .srgb => s * (if (a <= 0.0031308) 12.92 * a else 1.055 * std.math.pow(f64, a, 1.0 / 2.4) - 0.055),
            .bt709 => s * (if (a < b709) 4.5 * a else a709 * std.math.pow(f64, a, 0.45) - (a709 - 1)),
            .bt1361 => if (l >= -b709 / 4.0)
                (if (l < b709) 4.5 * l else a709 * std.math.pow(f64, l, 0.45) - (a709 - 1))
            else
                -(a709 * std.math.pow(f64, -4 * l, 0.45) - (a709 - 1)) / 4,
            .gamma22 => s * std.math.pow(f64, a, 1.0 / 2.2),
            .gamma28 => s * std.math.pow(f64, a, 1.0 / 2.8),
            .smpte240 => s * (if (a < 0.0228) 4 * a else 1.1115 * std.math.pow(f64, a, 0.45) - 0.1115),
            .linear => l,
            .log100 => if (l < 0.01) 0 else 1 + std.math.log10(l) / 2,
            .log316 => if (l < std.math.sqrt(10.0) / 1000.0) 0 else 1 + std.math.log10(l) / 2.5,
            .pq => blk: {
                if (l <= 0) break :blk 0;
                const m1 = 2610.0 / 16384.0;
                const m2 = 2523.0 / 4096.0 * 128.0;
                const c1 = 3424.0 / 4096.0;
                const c2 = 2413.0 / 4096.0 * 32.0;
                const c3 = 2392.0 / 4096.0 * 32.0;
                const p = std.math.pow(f64, l, m1);
                break :blk std.math.pow(f64, (c1 + c2 * p) / (1 + c3 * p), m2);
            },
            .hlg => blk: {
                if (l <= 0) break :blk 0;
                const ha = 0.17883277;
                const hb = 1 - 4 * ha;
                const hc = 0.5 - ha * @log(4 * ha);
                break :blk if (l <= 1.0 / 12.0) @sqrt(3 * l) else ha * @log(12 * l - hb) + hc;
            },
            .st428 => if (l <= 0) 0 else std.math.pow(f64, 48 * l / 52.37, 1.0 / 2.6),
        };
    }
};

// Primaries and the display stage

/// Chromaticities (x, y) of red, green, blue and white of H.273's
/// ColourPrimaries; null for reserved values.
fn primaries(code: u16) ?[4][2]f64 {
    const w65: [2]f64 = .{ 0.3127, 0.3290 };
    const c: [2]f64 = .{ 0.310, 0.316 };
    return switch (code) {
        1, 2 => .{ .{ 0.640, 0.330 }, .{ 0.300, 0.600 }, .{ 0.150, 0.060 }, w65 },
        4 => .{ .{ 0.67, 0.33 }, .{ 0.21, 0.71 }, .{ 0.14, 0.08 }, c },
        5 => .{ .{ 0.64, 0.33 }, .{ 0.29, 0.60 }, .{ 0.15, 0.06 }, w65 },
        6, 7 => .{ .{ 0.630, 0.340 }, .{ 0.310, 0.595 }, .{ 0.155, 0.070 }, w65 },
        8 => .{ .{ 0.681, 0.319 }, .{ 0.243, 0.692 }, .{ 0.145, 0.049 }, c },
        9 => .{ .{ 0.708, 0.292 }, .{ 0.170, 0.797 }, .{ 0.131, 0.046 }, w65 },
        10 => .{ .{ 1, 0 }, .{ 0, 1 }, .{ 0, 0 }, .{ 1.0 / 3.0, 1.0 / 3.0 } },
        11 => .{ .{ 0.680, 0.320 }, .{ 0.265, 0.690 }, .{ 0.150, 0.060 }, .{ 0.314, 0.351 } },
        12 => .{ .{ 0.680, 0.320 }, .{ 0.265, 0.690 }, .{ 0.150, 0.060 }, w65 },
        22 => .{ .{ 0.630, 0.340 }, .{ 0.295, 0.605 }, .{ 0.155, 0.077 }, w65 },
        else => null,
    };
}

fn xyY(c: [2]f64) V3 {
    return .{ c[0] / c[1], 1, (1 - c[0] - c[1]) / c[1] };
}

/// RGB to XYZ (white at Y = 1) of a set of primaries; CIE XYZ itself
/// (primaries 10, with y = 0 for red and blue) is the identity.
fn rgbToXyz(p: [4][2]f64) M3 {
    if (p[0][1] == 0 or p[1][1] == 0 or p[2][1] == 0) return identity;
    var m: M3 = undefined;
    for (0..3) |j| {
        const v = xyY(p[j]);
        for (0..3) |i| m[i][j] = v[i];
    }
    const s = mul(inverse(m) orelse return identity, xyY(p[3]));
    for (0..3) |i| for (0..3) |j| {
        m[i][j] *= s[j];
    };
    return m;
}

/// KR, KG and KB of a set of primaries (H.273 equations 39 to 44).
fn lumaWeights(code: u16) V3 {
    const m = rgbToXyz(primaries(code) orelse primaries(1).?);
    return m[1];
}

const identity: M3 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
const d65: V3 = .{ 0.95047, 1.0, 1.08883 };
const d50: V3 = .{ 0.9642, 1.0, 0.8249 };
const srgb_to_xyz: M3 = .{ .{ 0.4124564, 0.3575761, 0.1804375 }, .{ 0.2126729, 0.7151522, 0.0721750 }, .{ 0.0193339, 0.1191920, 0.9503041 } };
const xyz_to_srgb: M3 = .{ .{ 3.2404542, -1.5371385, -0.4985314 }, .{ -0.9692660, 1.8760108, 0.0415560 }, .{ 0.0556434, -0.2040259, 1.0572252 } };
const romm_to_xyz: M3 = .{ .{ 0.7976749, 0.1351917, 0.0313534 }, .{ 0.2880402, 0.7118741, 0.0000857 }, .{ 0, 0, 0.8252100 } };

/// Bradford adaptation from `src` white to D65.
fn bradford(src: V3) M3 {
    const m: M3 = .{ .{ 0.8951, 0.2664, -0.1614 }, .{ -0.7502, 1.7135, 0.0367 }, .{ 0.0389, -0.0685, 1.0296 } };
    const mi = inverse(m).?;
    const cs = mul(m, src);
    const cd = mul(m, d65);
    var diag: M3 = identity;
    for (0..3) |i| diag[i][i] = cd[i] / cs[i];
    return mm(mi, mm(diag, m));
}

/// From XYZ (or linear RGB through `to_xyz`) under `white` to linear sRGB.
fn adaptedToSrgb(to_xyz: M3, white: V3) M3 {
    return mm(xyz_to_srgb, mm(bradford(white), to_xyz));
}

/// From non-linear or linear RGB of a transfer and primaries to sRGB.
const Display = struct {
    transfer: Transfer = .srgb,
    /// Linear RGB to linear sRGB; `plain` when that is the identity.
    m: M3 = identity,
    plain: bool = true,
    /// PQ: 10000 cd/m² over the 203 cd/m² of reference white.
    scale: f64 = 1,
    /// HLG: luminance weights for BT.2100's OOTF.
    hlg: ?V3 = null,

    fn init(t: Transfer, prim: u16) Display {
        var d: Display = .{ .transfer = t };
        const p = primaries(prim) orelse primaries(1).?;
        const to_xyz = rgbToXyz(p);
        if (prim != 1 and prim != 2) {
            d.plain = false;
            d.m = if (prim == 10) xyz_to_srgb else adaptedToSrgb(to_xyz, xyY(p[3]));
        }
        if (t == .pq) d.scale = 10000.0 / 203.0;
        if (t == .hlg) d.hlg = to_xyz[1];
        return d;
    }

    /// Non-linear R′G′B′ to encoded sRGB in 0..1.
    fn rgb(d: Display, e: V3) V3 {
        if (d.plain and d.transfer == .srgb and d.scale == 1) {
            if (inUnit(e)) return e;
        }
        return d.linear(.{ d.transfer.decode(e[0]), d.transfer.decode(e[1]), d.transfer.decode(e[2]) });
    }

    /// Linear RGB (scene light for HLG) to encoded sRGB in 0..1.
    fn linear(d: Display, l: V3) V3 {
        var x = l;
        if (d.hlg) |w| {
            // BT.2100 OOTF for a 1000 cd/m² display (gamma 1.2), relative to
            // 203 cd/m².
            const ys = @max(w[0] * x[0] + w[1] * x[1] + w[2] * x[2], 0);
            const k = 1000.0 / 203.0 * std.math.pow(f64, ys, 0.2);
            for (&x) |*v| v.* *= k;
        }
        for (&x) |*v| v.* *= d.scale;
        if (!d.plain) x = mul(d.m, x);
        return srgbFromLinear(x);
    }

    /// Luma through the transfer to encoded sRGB grey.
    fn gray(d: Display, e: f64) f64 {
        var l = d.transfer.decode(e);
        if (d.hlg != null) l = 1000.0 / 203.0 * std.math.pow(f64, @max(l, 0), 1.2);
        l *= d.scale;
        return Transfer.srgb.encode(std.math.clamp(l, 0, 1));
    }
};

fn inUnit(e: V3) bool {
    return e[0] >= 0 and e[0] <= 1 and e[1] >= 0 and e[1] <= 1 and e[2] >= 0 and e[2] <= 1;
}

/// Linear sRGB, possibly outside the gamut, to encoded sRGB in 0..1.
pub fn srgbFromLinear(l: V3) V3 {
    const g = gamutMap(l);
    return .{ Transfer.srgb.encode(g[0]), Transfer.srgb.encode(g[1]), Transfer.srgb.encode(g[2]) };
}

// Gamut mapping

/// The sRGB colour nearest to linear sRGB `l` in CIELAB (D65): `l` itself
/// when it is inside the gamut. Projected Gauss-Newton steps from the
/// clipped colour, at most 24.
pub fn gamutMap(l_in: V3) V3 {
    var l = l_in;
    for (&l) |*v| v.* = if (std.math.isFinite(v.*)) std.math.clamp(v.*, -64, 64) else 0;
    const eps = 1e-9;
    if (l[0] >= -eps and l[0] <= 1 + eps and l[1] >= -eps and l[1] <= 1 + eps and l[2] >= -eps and l[2] <= 1 + eps) {
        return .{ std.math.clamp(l[0], 0, 1), std.math.clamp(l[1], 0, 1), std.math.clamp(l[2], 0, 1) };
    }
    const target = labOf(l);
    var x: V3 = .{ std.math.clamp(l[0], 0, 1), std.math.clamp(l[1], 0, 1), std.math.clamp(l[2], 0, 1) };
    var fx = dist2(labOf(x), target);
    var iter: usize = 0;
    while (iter < 24) : (iter += 1) {
        const r = sub3(labOf(x), target);
        const j = labJacobian(x);
        // Gradient of |r|²/2 and the Gauss-Newton matrix.
        var g: V3 = undefined;
        for (0..3) |k| g[k] = j[0][k] * r[0] + j[1][k] * r[1] + j[2][k] * r[2];
        var free: [3]bool = undefined;
        var nfree: usize = 0;
        for (0..3) |k| {
            free[k] = !((x[k] <= 0 and g[k] > 0) or (x[k] >= 1 and g[k] < 0));
            nfree += @intFromBool(free[k]);
        }
        if (nfree == 0) break;
        var h: M3 = identity;
        var rhs: V3 = .{ 0, 0, 0 };
        for (0..3) |a| {
            if (!free[a]) continue;
            rhs[a] = -g[a];
            for (0..3) |b| {
                if (!free[b]) continue;
                h[a][b] = j[0][a] * j[0][b] + j[1][a] * j[1][b] + j[2][a] * j[2][b];
            }
        }
        var d = if (inverse(h)) |hi| mul(hi, rhs) else rhs;
        for (0..3) |k| {
            if (!free[k]) d[k] = 0;
        }
        var step: f64 = 1;
        var improved = false;
        var tries: usize = 0;
        while (tries < 12) : (tries += 1) {
            var xn: V3 = undefined;
            for (0..3) |k| xn[k] = std.math.clamp(x[k] + step * d[k], 0, 1);
            const fn_ = dist2(labOf(xn), target);
            if (fn_ < fx) {
                const moved = @abs(xn[0] - x[0]) + @abs(xn[1] - x[1]) + @abs(xn[2] - x[2]);
                x = xn;
                fx = fn_;
                improved = moved > 1e-10;
                break;
            }
            step /= 2;
        }
        if (!improved) break;
    }
    return x;
}

fn labF(t: f64) f64 {
    const e = 216.0 / 24389.0;
    return if (t > e) std.math.cbrt(t) else (24389.0 / 27.0 * t + 16) / 116;
}

fn labFDeriv(t: f64) f64 {
    const e = 216.0 / 24389.0;
    if (t > e) {
        const c = std.math.cbrt(t);
        return 1.0 / (3 * c * c);
    }
    return 24389.0 / 27.0 / 116.0;
}

fn labInverse(f: f64) f64 {
    return if (f > 6.0 / 29.0) f * f * f else 3 * (6.0 / 29.0) * (6.0 / 29.0) * (f - 4.0 / 29.0);
}

/// CIELAB (D65 white) of linear sRGB.
fn labOf(l: V3) V3 {
    const xyz = mul(srgb_to_xyz, l);
    const fx = labF(xyz[0] / d65[0]);
    const fy = labF(xyz[1] / d65[1]);
    const fz = labF(xyz[2] / d65[2]);
    return .{ 116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz) };
}

fn labJacobian(l: V3) M3 {
    const xyz = mul(srgb_to_xyz, l);
    var dd: V3 = undefined;
    for (0..3) |i| dd[i] = labFDeriv(xyz[i] / d65[i]) / d65[i];
    const a: M3 = .{ .{ 0, 116, 0 }, .{ 500, -500, 0 }, .{ 0, 200, -200 } };
    var ad: M3 = undefined;
    for (0..3) |i| for (0..3) |j| {
        ad[i][j] = a[i][j] * dd[j];
    };
    return mm(ad, srgb_to_xyz);
}

fn dist2(a: V3, b: V3) f64 {
    const d = sub3(a, b);
    return d[0] * d[0] + d[1] * d[1] + d[2] * d[2];
}

fn sub3(a: V3, b: V3) V3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

// CIELab and CIEJab code values

const Lab = struct {
    /// Code value to colour value: (N·scale − offset)·range/max.
    range: V3 = .{ 100, 170, 200 },
    offset: V3 = .{ 0, 0, 0 },
    max: V3 = .{ 255, 255, 255 },
    scale: V3 = .{ 1, 1, 1 },
    /// Subtracted from stored values of signed channels.
    shift: V3 = .{ 0, 0, 0 },
    white: V3 = d50,
    to_srgb: M3 = identity,

    /// Ranges, offsets and illuminant of the EP field (M.11.7.4) or their
    /// defaults, for unsigned and signed channels; `jab` for CIEJab.
    fn init(ep: []const u8, ch: [4]Converter.Chan, jab: bool) Lab {
        var l: Lab = .{};
        if (jab) l.range = .{ 100, 255, 255 };
        for (0..3) |i| {
            const c = ch[i];
            const full: i32 = c.full;
            l.scale[i] = c.scale;
            // MAX (Table M.24bis) and the offset defaults (Tables M.29bis,
            // M.30bis).
            if (c.signed) {
                l.max[i] = std.math.ldexp(@as(f64, 1), full - 1) - 1;
                l.shift[i] = std.math.ldexp(@as(f64, 1), full - 1);
            } else {
                l.max[i] = std.math.ldexp(@as(f64, 1), full) - 1;
                l.offset[i] = switch (i) {
                    0 => 0,
                    1 => std.math.ldexp(@as(f64, 1), full - 1),
                    else => if (jab)
                        std.math.ldexp(@as(f64, 1), full - 1)
                    else
                        std.math.ldexp(@as(f64, 1), full - 2) + std.math.ldexp(@as(f64, 1), full - 3),
                };
            }
        }
        if (ep.len >= 24) {
            for (0..3) |i| {
                const r: f64 = @floatFromInt(be32(ep, 8 * i));
                if (r > 0) l.range[i] = r;
                // Offsets count in steps of 2^ceil(log2 MAX) / 2^n (M-18):
                // 1 for unsigned channels, 1/2 for signed ones.
                const step: f64 = if (ch[i].signed) 0.5 else 1.0;
                l.offset[i] = @as(f64, @floatFromInt(be32(ep, 8 * i + 4))) * step;
            }
        }
        if (!jab and ep.len >= 28) l.white = illuminant(be32(ep, 24));
        l.to_srgb = adaptedToSrgb(identity, l.white);
        return l;
    }

    /// L*a*b* (or Jab) of stored values.
    fn values(l: *const Lab, v: V3) V3 {
        var e: V3 = undefined;
        for (0..3) |i| e[i] = ((v[i] - l.shift[i] / l.scale[i]) * l.scale[i] - l.offset[i]) * l.range[i] / l.max[i];
        return e;
    }
};

/// XYZ (Y = 1) of a CIELab IL field (Table M.29): standard illuminants, or
/// 'CT' and a colour temperature in kelvin; D50 otherwise.
fn illuminant(il: u32) V3 {
    return switch (il) {
        0x00443530 => d50,
        0x00443635 => d65,
        0x00443735 => .{ 0.94972, 1.0, 1.22638 },
        0x00005341 => .{ 1.09850, 1.0, 0.35585 },
        0x00005343 => .{ 0.98074, 1.0, 1.18232 },
        0x00004632 => .{ 0.99186, 1.0, 0.67393 },
        0x00004637 => .{ 0.95041, 1.0, 1.08747 },
        0x00463131 => .{ 1.00962, 1.0, 0.64350 },
        else => if (il >> 16 == 0x4354 and il & 0xFFFF != 0) xyY(temperature(@floatFromInt(il & 0xFFFF))) else d50,
    };
}

/// Chromaticity of a colour temperature: the CIE daylight locus from
/// 4000 K, the Planckian locus (Kim et al.'s approximation) below; clamped
/// to 1667-25000 K.
fn temperature(t_in: f64) [2]f64 {
    const t = std.math.clamp(t_in, 1667, 25000);
    if (t >= 4000) {
        const x = if (t <= 7000)
            -4.6070e9 / (t * t * t) + 2.9678e6 / (t * t) + 0.09911e3 / t + 0.244063
        else
            -2.0064e9 / (t * t * t) + 1.9018e6 / (t * t) + 0.24748e3 / t + 0.237040;
        return .{ x, -3 * x * x + 2.870 * x - 0.275 };
    }
    const x = -0.2661239e9 / (t * t * t) - 0.2343589e6 / (t * t) + 0.8776956e3 / t + 0.179910;
    const y = if (t <= 2222)
        -1.1063814 * x * x * x - 1.34811020 * x * x + 2.18555832 * x - 0.20219683
    else
        -0.9549476 * x * x * x - 1.37418593 * x * x + 2.09137015 * x - 0.16748867;
    return .{ x, y };
}

// CIECAM97s (CIE 131), inverted

const Cam97 = struct {
    fl: f64 = 0,
    d: f64 = 0,
    rgbw: V3 = .{ 1, 1, 1 },
    p: f64 = 1,
    n: f64 = 0.2,
    z: f64 = 1,
    nbb: f64 = 1,
    aw: f64 = 1,

    // Viewing conditions (see the file header).
    const la = 16.0;
    const yb = 20.0;
    const f_ = 1.0;
    const c_ = 0.69;
    const fll = 1.0;
    const nc = 1.0;
    const white: V3 = .{ 95.047, 100, 108.883 };
    const noise = 2.05;

    const mb: M3 = .{ .{ 0.8951, 0.2664, -0.1614 }, .{ -0.7502, 1.7135, 0.0367 }, .{ 0.0389, -0.0685, 1.0296 } };
    const mb_inv: M3 = .{ .{ 0.98699, -0.14705, 0.15996 }, .{ 0.43231, 0.51836, 0.04929 }, .{ -0.00853, 0.04004, 0.96849 } };
    const mh: M3 = .{ .{ 0.38971, 0.68898, -0.07868 }, .{ -0.22981, 1.18340, 0.04641 }, .{ 0, 0, 1 } };
    const mh_inv: M3 = .{ .{ 1.91019, -1.11214, 0.20195 }, .{ 0.37095, 0.62905, 0 }, .{ 0, 0, 1 } };

    fn init() Cam97 {
        var m: Cam97 = .{};
        const k = 1.0 / (5 * la + 1);
        const k4 = k * k * k * k;
        m.fl = 0.2 * k4 * (5 * la) + 0.1 * (1 - k4) * (1 - k4) * std.math.cbrt(@as(f64, 5 * la));
        m.d = f_ - f_ / (1 + 2 * std.math.pow(f64, la, 0.25) + la * la / 300.0);
        m.rgbw = mul(mb, .{ white[0] / white[1], 1, white[2] / white[1] });
        m.p = std.math.pow(f64, m.rgbw[2], 0.0834);
        const bp = std.math.pow(f64, m.rgbw[2], m.p);
        const rgbwc: V3 = .{
            (m.d / m.rgbw[0] + 1 - m.d) * m.rgbw[0] * white[1],
            (m.d / m.rgbw[1] + 1 - m.d) * m.rgbw[1] * white[1],
            (m.d / bp + 1 - m.d) * bp * white[1],
        };
        const w = mul(mm(mh, mb_inv), rgbwc);
        m.n = yb / white[1];
        m.z = 1 + fll * @sqrt(m.n);
        m.nbb = 0.725 * std.math.pow(f64, 1.0 / m.n, 0.2);
        m.aw = m.nbb * (2 * m.post(w[0]) + m.post(w[1]) + m.post(w[2]) / 20 - noise);
        return m;
    }

    fn post(m: *const Cam97, x: f64) f64 {
        const t = std.math.pow(f64, m.fl * @abs(x) / 100, 0.73);
        const r = 40 * t / (t + 2);
        return (if (x < 0) -r else r) + 1;
    }

    fn postInverse(m: *const Cam97, ra: f64) f64 {
        const a = std.math.clamp(ra, -38.999, 40.999);
        const r = if (a < 1)
            -100 * std.math.pow(f64, (2 - 2 * a) / (39 + a), 1.0 / 0.73)
        else
            100 * std.math.pow(f64, (2 * a - 2) / (41 - a), 1.0 / 0.73);
        return r / m.fl;
    }

    /// Eccentricity factor between the unique hues (CIE 131, Table 2).
    fn eccentricity(h_in: f64) f64 {
        const hs = [_]f64{ 20.14, 90.0, 164.25, 237.53, 380.14 };
        const es = [_]f64{ 0.8, 0.7, 1.0, 1.2, 0.8 };
        const h = if (h_in < 20.14) h_in + 360 else h_in;
        var i: usize = 0;
        while (i < 3 and h >= hs[i + 1]) i += 1;
        return es[i] + (es[i + 1] - es[i]) * (h - hs[i]) / (hs[i + 1] - hs[i]);
    }

    /// XYZ (Y = 100 for white) of lightness J, chroma C and hue angle h.
    fn toXyz(m: *const Cam97, j: f64, chroma: f64, h: f64) V3 {
        if (!(j > 0) or !std.math.isFinite(j) or !std.math.isFinite(chroma) or !std.math.isFinite(h)) return .{ 0, 0, 0 };
        const jj = @min(j, 1000);
        const a = std.math.pow(f64, jj / 100, 1.0 / (c_ * m.z)) * m.aw;
        const e = eccentricity(h);
        const s = std.math.pow(f64, @max(chroma, 0) / (2.44 * std.math.pow(f64, jj / 100, 0.67 * m.n) * (1.64 - std.math.pow(f64, 0.29, m.n))), 1.0 / 0.69);
        const p = a / m.nbb + noise;
        const hr = std.math.degreesToRadians(h);
        const q = 11.0 / 23.0 * @cos(hr) + 108.0 / 23.0 * @sin(hr);
        const k = 50000.0 / 13.0 * e * nc * m.nbb;
        const den = k + s * q;
        const r = if (den > 1e-12) s * p / den else 0;
        const ao = r * @cos(hr);
        const bo = r * @sin(hr);
        const ra = 20.0 / 61.0 * p + 41.0 / 61.0 * 11.0 / 23.0 * ao + 288.0 / 61.0 / 23.0 * bo;
        const ga = 20.0 / 61.0 * p - 81.0 / 61.0 * 11.0 / 23.0 * ao - 261.0 / 61.0 / 23.0 * bo;
        const ba = 20.0 / 61.0 * p - 20.0 / 61.0 * 11.0 / 23.0 * ao - 20.0 / 61.0 * 315.0 / 23.0 * bo;
        const rcy = mul(mm(mb, mh_inv), .{ m.postInverse(ra), m.postInverse(ga), m.postInverse(ba) });
        const yc = 0.43231 * rcy[0] + 0.51836 * rcy[1] + 0.04929 * rcy[2];
        if (!(yc > 0)) return .{ 0, 0, 0 };
        const bp = std.math.pow(f64, m.rgbw[2], m.p);
        var y: V3 = .{
            rcy[0] / yc / (m.d / m.rgbw[0] + 1 - m.d),
            rcy[1] / yc / (m.d / m.rgbw[1] + 1 - m.d),
            std.math.pow(f64, @abs(rcy[2] / yc), 1.0 / m.p) / std.math.pow(f64, m.d / bp + 1 - m.d, 1.0 / m.p),
        };
        if (rcy[2] < 0) y[2] = -y[2];
        const yp = yc * (0.43231 * y[0] + 0.51836 * y[1] + 0.04929 * y[2]);
        if (!(yp > 0)) return .{ 0, 0, 0 };
        y[2] /= std.math.pow(f64, yp / yc, 1.0 / m.p - 1);
        const out = mul(mb_inv, y);
        return .{ out[0] * yc, out[1] * yc, out[2] * yc };
    }
};

// 3 × 3 algebra

fn mul(m: M3, v: V3) V3 {
    return .{
        m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2],
        m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2],
        m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2],
    };
}

fn mm(a: M3, b: M3) M3 {
    var out: M3 = undefined;
    for (0..3) |i| for (0..3) |j| {
        out[i][j] = a[i][0] * b[0][j] + a[i][1] * b[1][j] + a[i][2] * b[2][j];
    };
    return out;
}

fn scale3(a: M3, s: f64) M3 {
    var out = a;
    for (&out) |*row| for (row) |*v| {
        v.* *= s;
    };
    return out;
}

fn inverse(m: M3) ?M3 {
    const det = m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) -
        m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]) +
        m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0]);
    if (@abs(det) < 1e-300 or !std.math.isFinite(det)) return null;
    var out: M3 = undefined;
    out[0][0] = (m[1][1] * m[2][2] - m[1][2] * m[2][1]) / det;
    out[0][1] = (m[0][2] * m[2][1] - m[0][1] * m[2][2]) / det;
    out[0][2] = (m[0][1] * m[1][2] - m[0][2] * m[1][1]) / det;
    out[1][0] = (m[1][2] * m[2][0] - m[1][0] * m[2][2]) / det;
    out[1][1] = (m[0][0] * m[2][2] - m[0][2] * m[2][0]) / det;
    out[1][2] = (m[0][2] * m[1][0] - m[0][0] * m[1][2]) / det;
    out[2][0] = (m[1][0] * m[2][1] - m[1][1] * m[2][0]) / det;
    out[2][1] = (m[0][1] * m[2][0] - m[0][0] * m[2][1]) / det;
    out[2][2] = (m[0][0] * m[1][1] - m[0][1] * m[1][0]) / det;
    return out;
}

fn be32(b: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, b[i..][0..4], .big);
}

// Tests

const testing = std.testing;

fn testChans(comptime n: usize, prec: u8) [n]Channel {
    return @splat(.{ .prec = prec, .full = prec, .signed = false });
}

/// Converts one pixel of `n` channels at precision `prec`.
fn convert1(spec: Spec, comptime n: usize, prec: u8, in: [n]u32) [n]u32 {
    const c = Converter.init(spec, &testChans(n, prec)).?;
    var px = in;
    c.apply(&px, std.math.ldexp(@as(f64, 1), prec) - 1);
    return px;
}

test "transfer characteristics invert" {
    for (std.enums.values(Transfer)) |t| {
        for ([_]f64{ 0.001, 0.01, 0.05, 0.18, 0.5, 0.9, 1.0 }) |l| {
            const v = t.encode(l);
            // The log curves cut off below their range.
            if ((t == .log100 and l <= 0.01) or (t == .log316 and l < 0.0032)) continue;
            try testing.expectApproxEqRel(l, t.decode(v), 1e-9);
        }
    }
    // Odd symmetric curves, and BT.1361's quarter-scale negative branch.
    try testing.expectApproxEqAbs(-0.5, Transfer.srgb.decode(Transfer.srgb.encode(-0.5)), 1e-12);
    try testing.expectApproxEqAbs(-0.2, Transfer.bt1361.decode(Transfer.bt1361.encode(-0.2)), 1e-12);
    // Published points: BT.709 at 0.018 (4.5·L), PQ at 100 cd/m² (0.5081),
    // HLG at 1/12 (0.5).
    try testing.expectApproxEqAbs(0.5081, Transfer.pq.encode(0.01), 1e-4);
    try testing.expectApproxEqAbs(0.5, Transfer.hlg.encode(1.0 / 12.0), 1e-12);
    try testing.expectApproxEqAbs(0.081, Transfer.bt709.encode(0.018), 1e-3);
}

test "luma weights from primaries (H.273 equations 39 to 44)" {
    const k709 = lumaWeights(1);
    try testing.expectApproxEqAbs(0.2126, k709[0], 1e-4);
    try testing.expectApproxEqAbs(0.0722, k709[2], 1e-4);
    const k2020 = lumaWeights(9);
    try testing.expectApproxEqAbs(0.2627, k2020[0], 1e-4);
    try testing.expectApproxEqAbs(0.0593, k2020[2], 1e-4);
}

test "e-sRGB and e-sYCC code values (PIMA 7667)" {
    const esrgb: Spec = .{ .method = 1, .enumcs = 20 };
    // e-sRGB10: black at 384, white at 894 (Table 2); e-sRGB12 at 1536 and
    // 3576.
    try testing.expectEqual([3]u32{ 0, 0, 0 }, convert1(esrgb, 3, 10, .{ 384, 384, 384 }));
    try testing.expectEqual([3]u32{ 1023, 1023, 1023 }, convert1(esrgb, 3, 10, .{ 894, 894, 894 }));
    try testing.expectEqual([3]u32{ 4095, 4095, 4095 }, convert1(esrgb, 3, 12, .{ 3576, 3576, 3576 }));
    // Mid grey: R′ = 0.5 is 384 + 255.
    try testing.expectEqual([3]u32{ 512, 512, 512 }, convert1(esrgb, 3, 10, .{ 639, 639, 639 }));
    // e-sYCC: neutral chroma at 2^(m−1), luma (2^m − 1)·Y′.
    const esycc: Spec = .{ .method = 1, .enumcs = 24 };
    try testing.expectEqual([3]u32{ 255, 255, 255 }, convert1(esycc, 3, 8, .{ 255, 128, 128 }));
    try testing.expectEqual([3]u32{ 128, 128, 128 }, convert1(esycc, 3, 8, .{ 128, 128, 128 }));
    // Pure sRGB red: Y′ = 0.299, Cb′ = −0.299/3.544, Cr′ = 0.701/2.804.
    const red = convert1(esycc, 3, 8, .{ 76, 106, 192 });
    try testing.expect(red[0] >= 253 and red[1] <= 3 and red[2] <= 3);
}

test "video range YCbCr, YCbCr(1) and PhotoYCC whites" {
    // Black, white and a grey at video range stay neutral.
    for ([_]u32{ 1, 4, 22, 23 }) |e| {
        const spec: Spec = .{ .method = 1, .enumcs = e };
        try testing.expectEqual([3]u32{ 0, 0, 0 }, convert1(spec, 3, 8, .{ 16, 128, 128 }));
        try testing.expectEqual([3]u32{ 255, 255, 255 }, convert1(spec, 3, 8, .{ 235, 128, 128 }));
    }
    // BT.709's transfer: a video grey of E′ = 0.5 is linear 0.2597, sRGB
    // 0.5465; YCbCr(3) keeps sRGB's transfer.
    const y1 = convert1(.{ .method = 1, .enumcs = 1 }, 3, 10, .{ 64 + 438, 512, 512 });
    try testing.expectApproxEqAbs(@as(f64, 0.5465 * 1023), @as(f64, @floatFromInt(y1[0])), 1.0);
    const y3 = convert1(.{ .method = 1, .enumcs = 4 }, 3, 10, .{ 64 + 438, 512, 512 });
    try testing.expectApproxEqAbs(@as(f64, 0.5 * 1023), @as(f64, @floatFromInt(y3[0])), 1.0);
    // PhotoYCC reference white: Y = 255/1.402, C1 = 156, C2 = 137.
    const photo: Spec = .{ .method = 1, .enumcs = 9 };
    try testing.expectEqual([3]u32{ 255, 255, 255 }, convert1(photo, 3, 8, .{ 182, 156, 137 }));
    try testing.expectEqual([3]u32{ 0, 0, 0 }, convert1(photo, 3, 8, .{ 0, 156, 137 }));
}

test "CIELab defaults, parameters and illuminants (T.801 M.11.7.4.1)" {
    const lab: Spec = .{ .method = 1, .enumcs = 14 };
    // L* = 100 with neutral a*, b* (offsets 128 and 96) is the D50 white,
    // adapted to sRGB's.
    try testing.expectEqual([3]u32{ 255, 255, 255 }, convert1(lab, 3, 8, .{ 255, 128, 96 }));
    try testing.expectEqual([3]u32{ 0, 0, 0 }, convert1(lab, 3, 8, .{ 0, 128, 96 }));
    // EP: ranges 100, 255, 255, offsets 0, 128, 128, D65; L* = 50 grey is
    // sRGB 0.4663 (118.9).
    var ep: [28]u8 = undefined;
    for ([_]u32{ 100, 0, 255, 128, 255, 128, 0x00443635 }, 0..) |v, i| std.mem.writeInt(u32, ep[4 * i ..][0..4], v, .big);
    const grey = convert1(.{ .method = 1, .enumcs = 14, .ep = &ep }, 3, 8, .{ 128, 128, 128 });
    try testing.expectApproxEqAbs(@as(f64, 119), @as(f64, @floatFromInt(grey[1])), 1);
    // Illuminants: D65, a colour temperature of 6504 K (near D65), and
    // illuminant A.
    try testing.expectApproxEqAbs(@as(f64, 0.95047), illuminant(0x00443635)[0], 1e-6);
    const ct = illuminant(0x43540000 | 6504);
    try testing.expectApproxEqAbs(@as(f64, 0.9505), ct[0], 2e-3);
    try testing.expectApproxEqAbs(@as(f64, 1.089), ct[2], 3e-3);
    const a = temperature(2856);
    try testing.expectApproxEqAbs(@as(f64, 0.4476), a[0], 2e-3);
}

test "CIECAM97s inverse (Little CMS 1 forward, eccentricity by hue angle)" {
    const cam = Cam97.init();
    // XYZ (D65, Y = 100), and the J, C, h Little CMS 1 computes for them.
    const cases = [_][6]f64{
        .{ 95.047, 100, 108.883, 100.0, 6.4706564095, 210.7893105501 },
        .{ 41.24, 21.26, 1.93, 45.0855472144, 123.7063048869, 25.6598645150 },
        .{ 18.05, 7.22, 95.05, 19.7082315984, 112.7362628242, 268.4722709808 },
        .{ 35.76, 71.52, 11.92, 79.0217132408, 103.0518939470, 138.9249404906 },
        .{ 20, 20, 20, 38.9335705895, 13.2722204670, 29.5295973141 },
        .{ 59.29, 28.48, 96.98, 52.4845369916, 101.6986859757, 328.4811609792 },
        .{ 77.00, 92.78, 13.85, 95.6285458655, 76.0730681528, 105.6758493593 },
    };
    for (cases) |c| {
        const xyz = cam.toXyz(c[3], c[4], c[5]);
        for (0..3) |i| try testing.expectApproxEqAbs(c[i], xyz[i], 0.02);
    }
    try testing.expectEqual(V3{ 0, 0, 0 }, cam.toXyz(0, 0, 0));
}

test "H.273: GBR order, YCgCo-R, constant luminance and ICtCp" {
    // Identity matrix: the components are G, B, R.
    const gbr: Spec = .{ .method = 5, .primaries = 1, .transfer = 13, .matrix = 0, .full_range = true };
    try testing.expectEqual([3]u32{ 30, 200, 100 }, convert1(gbr, 3, 8, .{ 200, 100, 30 }));
    // YCgCo-Re: 8-bit RGB in 10-bit components (equations 58 to 65).
    const rgb: [3]i64 = .{ 30, 200, 100 };
    const co = rgb[0] - rgb[2];
    const t = rgb[2] + (co >> 1);
    const cg = rgb[1] - t;
    const y = t + (cg >> 1);
    const re: Spec = .{ .method = 5, .primaries = 1, .transfer = 13, .matrix = 16, .full_range = true };
    const got = convert1(re, 3, 10, .{ @intCast(y), @intCast(cg + 512), @intCast(co + 512) });
    for (0..3) |i| try testing.expectApproxEqAbs(@as(f64, @floatFromInt(rgb[i])) * 1023 / 255, @as(f64, @floatFromInt(got[i])), 0.5);
    // Constant luminance: grey stays grey; ICtCp (PQ) of 203 cd/m² white
    // is white.
    const cl: Spec = .{ .method = 5, .primaries = 9, .transfer = 14, .matrix = 10, .full_range = true };
    try testing.expectEqual([3]u32{ 1023, 1023, 1023 }, convert1(cl, 3, 10, .{ 1023, 512, 512 }));
    const pq_white = Transfer.pq.encode(0.0203);
    const ictcp: Spec = .{ .method = 5, .primaries = 9, .transfer = 16, .matrix = 14, .full_range = true };
    const w = convert1(ictcp, 3, 12, .{ @intFromFloat(@round(pq_white * 4095)), 2048, 2048 });
    for (w) |v| try testing.expectApproxEqAbs(@as(f64, 4095), @as(f64, @floatFromInt(v)), 6);
    // Reserved code points are not supported.
    try testing.expect(Converter.init(.{ .method = 5, .matrix = 3 }, &testChans(3, 8)) == null);
    try testing.expect(Converter.init(.{ .method = 5, .transfer = 19 }, &testChans(3, 8)) == null);
}

test "gamut mapping: nearest in CIELAB, inside unchanged" {
    const inside: V3 = .{ 0.2, 0.5, 0.9 };
    try testing.expectEqual(inside, gamutMap(inside));
    const outs = [_]V3{ .{ 1.3, 0.2, -0.1 }, .{ -0.2, 0.8, 0.1 }, .{ 1.2, 1.2, 1.2 }, .{ 0.5, -0.3, 1.4 } };
    for (outs) |o| {
        const m = gamutMap(o);
        for (m) |v| try testing.expect(v >= 0 and v <= 1);
        const target = labOf(o);
        const clipped: V3 = .{ std.math.clamp(o[0], 0, 1), std.math.clamp(o[1], 0, 1), std.math.clamp(o[2], 0, 1) };
        try testing.expect(dist2(labOf(m), target) <= dist2(labOf(clipped), target) + 1e-9);
    }
    // Brighter than white maps to white.
    const w = gamutMap(.{ 1.5, 1.5, 1.5 });
    for (w) |v| try testing.expectApproxEqAbs(@as(f64, 1), v, 1e-6);
    const nan = gamutMap(.{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) });
    for (nan) |v| try testing.expect(v >= 0 and v <= 1);
}
