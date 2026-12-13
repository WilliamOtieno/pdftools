//! Image XObjects and inline images -> RGBA pixels.
//!
//! Handles every stream filter of filters.zig plus DCTDecode (jpeg.zig),
//! CCITTFaxDecode (ccitt.zig), JPXDecode (jpx.zig) and JBIG2Decode
//! (jbig2.zig). Samples of 1-16 bits are unpacked, mapped through the
//! /Decode array and converted to sRGB by the colour space (with lookup
//! tables for 8-bit and indexed data, and the image tables of icc.zig for
//! ICC profiles). The image's /Intent, or the graphics state's, selects the
//! rendering intent. JPEG data with an embedded (APP2) ICC profile is
//! interpreted in the image's /ColorSpace, as Ghostscript and poppler do.
//! Transparency comes from /ImageMask (stencil masks), colour-key /Mask
//! arrays, explicit /Mask images and /SMask soft masks (with /Matte).
//! Images much larger than their size on the page are box-filtered down by
//! an integer factor while unpacking. Images drawn into a transparency
//! group that blends in another space than sRGB also get their colours in
//! that space (`Ctx.native`), so that blending sees the image's own
//! components.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("../document.zig");
const Document = document.Document;
const object = @import("../object.zig");
const Object = object.Object;
const Dict = object.Dict;
const filters = @import("../filters.zig");
const color = @import("color.zig");
const canvas = @import("canvas.zig");
const jpeg = @import("jpeg.zig");
const ccitt = @import("ccitt.zig");
const jpx = @import("jpx.zig");
const jbig2 = @import("jbig2.zig");

pub const Rgba = canvas.Rgba;

pub const Error = error{ UnsupportedImage, InvalidImage, ImageTooLarge } || color.Error;

pub const Image = struct {
    width: u32,
    height: u32,
    /// Non-premultiplied RGBA, rows top to bottom (gpa-owned).
    pixels: []Rgba,
    /// Stencil mask: only the alpha matters; colour comes from the fill.
    stencil: bool = false,
    interpolate: bool = false,
    /// Every pixel is opaque.
    opaque_: bool = true,
    /// The alpha comes from a soft mask (/SMask or /SMaskInData): it is
    /// opacity rather than shape.
    soft: bool = false,
    /// With `Ctx.native`: the colours in the target space, as `pixels`
    /// (gpa-owned).
    native: ?[][4]u8 = null,

    pub fn deinit(img: *Image, gpa: Allocator) void {
        gpa.free(img.pixels);
        if (img.native) |n| gpa.free(n);
        img.* = undefined;
    }
};

/// A target colour space for `Image.native`.
pub const Native = struct {
    ctx: *const anyopaque,
    /// Components of `cs` -> the target space (up to 4 components, 0..1).
    convert: *const fn (ctx: *const anyopaque, cs: *const color.ColorSpace, comps: []const f32) [4]f32,
};

pub const Ctx = struct {
    doc: *Document,
    gpa: Allocator,
    /// For colour spaces and other parse results.
    arena: Allocator,
    resources: ?*const Dict,
    max_pixels: u64 = 1 << 28,
    /// Colour management (see color.Ctx); null: none.
    cms: ?*color.Cms = null,
    /// Lives as long as `cms` (profiles, image tables).
    keep: Allocator = undefined,
    /// The graphics state's rendering intent (an image's /Intent wins).
    intent: color.Intent = .relative,
    /// Also produce the colours in another space (`Image.native`).
    native: ?Native = null,

    fn colorCtx(ctx: Ctx) color.Ctx {
        return .{ .doc = ctx.doc, .arena = ctx.arena, .cms = ctx.cms, .keep = ctx.keep };
    }

    /// The device space for JPEG data with no usable /ColorSpace.
    fn byComponents(ctx: Ctx, n: usize) color.Error!*const color.ColorSpace {
        return color.device(ctx.colorCtx(), switch (n) {
            1 => .gray,
            4 => .cmyk,
            else => .rgb,
        }, ctx.resources);
    }
};

pub const Codec = enum { none, dct, ccitt, jpx, jbig2 };

fn get2(d: *const Dict, short: []const u8, long: []const u8) ?Object {
    return d.get(long) orelse d.get(short);
}

/// The image codec a stream uses, if any (for warnings).
pub fn codecOf(doc: *Document, d: *const Dict) Codec {
    const specs = doc.streamFilters(d) catch return .none;
    for (specs) |s| switch (s.filter) {
        .dct => return .dct,
        .ccitt => return .ccitt,
        .jpx => return .jpx,
        .jbig2 => return .jbig2,
        else => {},
    };
    return .none;
}

/// Decode an image. `target` is the approximate size in device pixels the
/// image is drawn at (used to downsample large images).
pub fn decode(ctx: Ctx, d: *const Dict, raw: []const u8, target: [2]f64) Error!Image {
    return decodeImpl(ctx, d, raw, target, 0);
}

const Raw = struct {
    data: []const u8,
    width: u32,
    height: u32,
    bpc: u32,
    ncomp: usize,
    /// Decoded by the JPEG codec: samples are already 8-bit components.
    from_jpeg: bool = false,
    owned: ?[]u8 = null,
    /// The colour space chosen by the codec (JPX), overriding /ColorSpace.
    codec_cs: ?*const color.ColorSpace = null,
    /// Opacity from the codec (JPX with /SMaskInData): 8 bits per pixel,
    /// used when there is no /SMask.
    alpha: ?[]const u8 = null,
};

fn decodeImpl(ctx: Ctx, d: *const Dict, raw: []const u8, target: [2]f64, depth: usize) Error!Image {
    const doc = ctx.doc;
    if (depth > 2) return error.InvalidImage;
    const w_i = (try doc.resolve(get2(d, "W", "Width") orelse return error.InvalidImage)).asInt() orelse return error.InvalidImage;
    const h_i = (try doc.resolve(get2(d, "H", "Height") orelse return error.InvalidImage)).asInt() orelse return error.InvalidImage;
    if (w_i <= 0 or h_i <= 0 or w_i > 1 << 20 or h_i > 1 << 20) return error.InvalidImage;
    const width: u32 = @intCast(w_i);
    const height: u32 = @intCast(h_i);
    // JPX images are decoded at a lower resolution when large.
    if (@as(u64, width) * height > ctx.max_pixels and codecOf(doc, d) != .jpx) return error.ImageTooLarge;

    const is_mask = if (get2(d, "IM", "ImageMask")) |v| (try doc.resolve(v)).asBool() orelse false else false;
    const interpolate = if (get2(d, "I", "Interpolate")) |v| (try doc.resolve(v)).asBool() orelse false else false;
    var bpc: u32 = if (is_mask) 1 else blk: {
        const v = get2(d, "BPC", "BitsPerComponent") orelse break :blk 8;
        break :blk @intCast(std.math.clamp((try doc.resolve(v)).asInt() orelse 8, 1, 16));
    };

    // Filters.
    const specs = doc.streamFilters(d) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.UnsupportedImage,
    };
    const res = filters.decodeChain(ctx.arena, raw, specs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidImage,
    };
    var data = res.data;
    var jpeg_comps: usize = 0;
    var owned: ?[]u8 = null;
    defer if (owned) |o| ctx.gpa.free(o);
    if (res.remaining.len > 0) {
        const codec = res.remaining[0];
        switch (codec.filter) {
            .dct => {
                var ct: ?u1 = null;
                if (codec.parms) |p| if (p.getInt("ColorTransform")) |v| {
                    ct = if (v == 0) 0 else 1;
                };
                var img = jpeg.decode(ctx.gpa, data, .{ .max_pixels = ctx.max_pixels, .color_transform = ct }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ImageTooLarge => return error.ImageTooLarge,
                    else => return error.InvalidImage,
                };
                owned = img.data;
                data = img.data;
                jpeg_comps = img.components;
                bpc = 8;
                // The JPEG header is authoritative for the sample layout.
                if (img.width != width or img.height != height) {
                    if (@as(u64, img.width) * img.height * img.components > data.len) return error.InvalidImage;
                }
                _ = &img;
                if (img.width != width or img.height != height) {
                    // Rare: trust the JPEG size.
                    return finish(ctx, d, .{ .data = data, .width = img.width, .height = img.height, .bpc = 8, .ncomp = jpeg_comps, .from_jpeg = true }, is_mask, interpolate, target, depth);
                }
            },
            .ccitt => {
                const p = codec.parms;
                var params: ccitt.Params = .{ .columns = width, .rows = height, .max_pixels = ctx.max_pixels };
                if (p) |pd| {
                    if (pd.getInt("K")) |k| params.k = @intCast(std.math.clamp(k, -1, 1 << 20));
                    if (pd.getInt("Columns")) |c| params.columns = @intCast(std.math.clamp(c, 1, 1 << 20));
                    if (pd.getInt("Rows")) |r| params.rows = @intCast(std.math.clamp(r, 0, 1 << 20));
                    if (pd.get("BlackIs1")) |v| params.black_is_1 = v.asBool() orelse false;
                    if (pd.get("EncodedByteAlign")) |v| params.encoded_byte_align = v.asBool() orelse false;
                    if (pd.get("EndOfLine")) |v| params.end_of_line = v.asBool() orelse false;
                    if (pd.get("EndOfBlock")) |v| params.end_of_block = v.asBool() orelse true;
                }
                if (params.rows == 0) params.rows = height;
                const out = ccitt.decode(ctx.gpa, data, params) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ImageTooLarge => return error.ImageTooLarge,
                    error.InvalidData => return error.InvalidImage,
                };
                owned = out.data;
                if (params.columns != width) {
                    return finish(ctx, d, .{ .data = out.data, .width = params.columns, .height = out.rows, .bpc = 1, .ncomp = 1 }, is_mask, interpolate, target, depth);
                }
                data = out.data;
                bpc = 1;
            },
            .jbig2 => {
                var img = jbig2.decode(ctx.gpa, data, try jbig2Globals(ctx, codec.parms), .{
                    .max_pixels = ctx.max_pixels,
                    .width = width,
                    .height = height,
                }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ImageTooLarge => return error.ImageTooLarge,
                    error.InvalidData => return error.InvalidImage,
                };
                defer img.deinit(ctx.gpa);
                owned = try jbig2Samples(ctx.gpa, img, width, height);
                data = owned.?;
                bpc = 1;
            },
            .jpx => {
                if (is_mask) return error.InvalidImage;
                return decodeJpx(ctx, d, data, interpolate, target, depth);
            },
            else => return error.UnsupportedImage,
        }
    }
    var ncomp: usize = 1;
    if (jpeg_comps > 0) ncomp = jpeg_comps;
    return finish(ctx, d, .{ .data = data, .width = width, .height = height, .bpc = bpc, .ncomp = ncomp, .from_jpeg = jpeg_comps > 0 }, is_mask, interpolate, target, depth);
}

/// The decoded /JBIG2Globals stream of a JBIG2Decode filter, if any.
/// Globals that cannot be read are left out.
fn jbig2Globals(ctx: Ctx, parms: ?*const Dict) Error![]const u8 {
    const p = parms orelse return &.{};
    const s = ctx.doc.getStream(p, "JBIG2Globals") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    } orelse return &.{};
    const specs = ctx.doc.streamFilters(s.dict) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const res = filters.decodeChain(ctx.arena, s.data, specs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    return if (res.remaining.len == 0) res.data else &.{};
}

/// The samples of a JBIG2 page as the filter delivers them: 0 for black
/// (JBIG2 codes black as 1), rows of the image's width and height. Parts of
/// the page outside the image are cut off; parts of the image outside the
/// page are white.
fn jbig2Samples(gpa: Allocator, img: jbig2.Image, width: u32, height: u32) Allocator.Error![]u8 {
    const stride = (@as(usize, width) + 7) / 8;
    const src_stride = (@as(usize, img.width) + 7) / 8;
    const out = try gpa.alloc(u8, stride * height);
    @memset(out, 0xFF);
    const n = @min(stride, src_stride);
    for (0..@min(height, img.height)) |y| {
        // Padding bits of the page are 0, so a narrower page is white on
        // the right.
        for (out[y * stride ..][0..n], img.data[y * src_stride ..][0..n]) |*o, b| o.* = ~b;
    }
    return out;
}

fn finish(ctx: Ctx, d: *const Dict, raw_in: Raw, is_mask: bool, interpolate: bool, target: [2]f64, depth: usize) Error!Image {
    const doc = ctx.doc;
    var raw = raw_in;
    var cs: *const color.ColorSpace = &color.ColorSpace.gray;
    if (raw.codec_cs) |c| {
        cs = c;
    } else if (!is_mask) {
        if (get2(d, "CS", "ColorSpace")) |cso| {
            cs = color.loadCtx(ctx.colorCtx(), cso, ctx.resources) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => if (raw.from_jpeg) try ctx.byComponents(raw.ncomp) else return error.InvalidImage,
            };
        } else if (raw.from_jpeg) {
            cs = try ctx.byComponents(raw.ncomp);
        } else {
            // JPX carries its own colour space; anything else without one
            // is malformed: treat as gray.
            cs = &color.ColorSpace.gray;
        }
        if (cs.family == .pattern) cs = &color.ColorSpace.gray;
        if (raw.from_jpeg) {
            if (cs.n != raw.ncomp) cs = try ctx.byComponents(raw.ncomp);
        } else {
            raw.ncomp = cs.n;
        }
    }
    var intent = ctx.intent;
    if (d.get("Intent")) |io| {
        if ((try doc.resolve(io)).asName()) |n| intent = color.Intent.fromName(n);
    }
    if (raw.ncomp == 0 or raw.ncomp > color.max_components) return error.InvalidImage;

    // Decode array.
    var decode_lo: [color.max_components]f32 = undefined;
    var decode_hi: [color.max_components]f32 = undefined;
    var decode_default = true;
    for (0..raw.ncomp) |k| {
        const r = if (is_mask) [2]f32{ 0, 1 } else cs.decodeRange(k, raw.bpc);
        decode_lo[k] = r[0];
        decode_hi[k] = r[1];
    }
    if (get2(d, "D", "Decode")) |dv| {
        if ((try doc.resolve(dv)).asArray()) |arr| {
            if (arr.items.len >= 2 * raw.ncomp) {
                for (0..raw.ncomp) |k| {
                    const lo: f32 = @floatCast((try doc.resolve(arr.items[2 * k])).asNumber() orelse decode_lo[k]);
                    const hi: f32 = @floatCast((try doc.resolve(arr.items[2 * k + 1])).asNumber() orelse decode_hi[k]);
                    if (lo != decode_lo[k] or hi != decode_hi[k]) decode_default = false;
                    decode_lo[k] = lo;
                    decode_hi[k] = hi;
                }
            }
        }
    }

    const w = raw.width;
    const h = raw.height;
    const row_bytes = (@as(usize, w) * raw.ncomp * raw.bpc + 7) / 8;
    // Integer box-filter factors for large images.
    const fx: u32 = reduceFactor(w, target[0]);
    const fy: u32 = reduceFactor(h, target[1]);
    const ow = (w + fx - 1) / fx;
    const oh = (h + fy - 1) / fy;

    // Colour-key mask ranges.
    var key: ?[color.max_components][2]u32 = null;
    var mask_img: ?Image = null;
    defer if (mask_img) |*m| m.deinit(ctx.gpa);
    var smask_img: ?Image = null;
    defer if (smask_img) |*m| m.deinit(ctx.gpa);
    var matte: ?[3]f32 = null;
    var matte_comps: [color.max_components]f32 = @splat(0);
    if (!is_mask and depth == 0) {
        if (d.get("Mask")) |mo| {
            const mv = try doc.resolve(mo);
            switch (mv) {
                .array => |arr| if (arr.items.len >= 2 * raw.ncomp) {
                    var k_ranges: [color.max_components][2]u32 = undefined;
                    for (0..raw.ncomp) |k| {
                        const lo = (try doc.resolve(arr.items[2 * k])).asInt() orelse 0;
                        const hi = (try doc.resolve(arr.items[2 * k + 1])).asInt() orelse 0;
                        k_ranges[k] = .{ @intCast(std.math.clamp(lo, 0, 65535)), @intCast(std.math.clamp(hi, 0, 65535)) };
                    }
                    key = k_ranges;
                },
                .stream => |s| {
                    mask_img = decodeImpl(ctx, s.dict, s.data, .{ @floatFromInt(ow), @floatFromInt(oh) }, depth + 1) catch null;
                },
                else => {},
            }
        }
        if (raw.alpha) |a| if (d.get("SMask") == null) {
            smask_img = try alphaImage(ctx.gpa, a, w, h, fx, fy);
        };
        if (try doc.getStream(d, "SMask")) |s| {
            if (decodeImpl(ctx, s.dict, s.data, .{ @floatFromInt(ow), @floatFromInt(oh) }, depth + 1)) |img| {
                smask_img = img;
                if (try doc.getArray(s.dict, "Matte")) |ma| {
                    if (ma.items.len >= cs.n) {
                        for (0..cs.n) |k| matte_comps[k] = @floatCast((try doc.resolve(ma.items[k])).asNumber() orelse 0);
                        matte = cs.toRgbIntent(matte_comps[0..cs.n], intent);
                    }
                }
            } else |err| if (err == error.OutOfMemory) return err;
        }
    }

    const pixels = try ctx.gpa.alloc(Rgba, @as(usize, ow) * oh);
    errdefer ctx.gpa.free(pixels);

    // Per-sample conversion helpers.
    var conv: Converter = try .init(ctx.arena, cs, raw, is_mask, &decode_lo, &decode_hi, decode_default, intent);
    if (!is_mask and cs.family == .icc and conv.fast == .none and ctx.cms != null) {
        const space = cs.icc.?;
        if (try space.table(ctx.cms.?, ctx.keep, intent)) |t| {
            conv.table = t;
            conv.fast = .icc;
            if (raw.bpc <= 8) {
                const norm = try ctx.arena.create([4][256]f32);
                const levels = @as(usize, 1) << @intCast(raw.bpc);
                for (0..space.profile.n) |k| for (0..levels) |v| {
                    norm[k][v] = space.normaliseOne(k, decode_lo[k] + @as(f32, @floatFromInt(v)) * (decode_hi[k] - decode_lo[k]) / conv.max_val);
                };
                conv.norm = norm;
            }
        }
    }

    // Accumulators for box filtering.
    const acc = try ctx.gpa.alloc([4]u32, ow);
    defer ctx.gpa.free(acc);
    const row_rgba = try ctx.gpa.alloc(Rgba, w);
    defer ctx.gpa.free(row_rgba);
    // Colours in the target space.
    const native_on = ctx.native != null and !is_mask and depth == 0;
    const native: ?[][4]u8 = if (native_on) try ctx.gpa.alloc([4]u8, @as(usize, ow) * oh) else null;
    errdefer if (native) |n| ctx.gpa.free(n);
    const acc_n = try ctx.gpa.alloc([4]u32, if (native_on) ow else 0);
    defer ctx.gpa.free(acc_n);
    const row_n = try ctx.gpa.alloc([4]u8, if (native_on) w else 0);
    defer ctx.gpa.free(row_n);

    var oy: u32 = 0;
    var y: u32 = 0;
    while (oy < oh) : (oy += 1) {
        @memset(acc, .{ 0, 0, 0, 0 });
        @memset(acc_n, .{ 0, 0, 0, 0 });
        var rows_in: u32 = 0;
        while (rows_in < fy and y < h) : ({
            rows_in += 1;
            y += 1;
        }) {
            const off = @as(usize, y) * row_bytes;
            const row: []const u8 = if (off + row_bytes <= raw.data.len) raw.data[off..][0..row_bytes] else &.{};
            conv.convertRow(row, row_rgba, key);
            for (row_rgba, 0..) |px, x| {
                const a = &acc[x / fx];
                // Premultiply while averaging so transparent pixels don't bleed.
                const al: u32 = px[3];
                a[0] += @as(u32, px[0]) * al;
                a[1] += @as(u32, px[1]) * al;
                a[2] += @as(u32, px[2]) * al;
                a[3] += al;
            }
            if (native_on) {
                conv.nativeRow(row, row_n, ctx.native.?);
                for (row_n, row_rgba, 0..) |nc, px, x| {
                    const al: u32 = px[3];
                    for (0..4) |k| acc_n[x / fx][k] += @as(u32, nc[k]) * al;
                }
            }
        }
        if (rows_in == 0) rows_in = 1;
        const out_row = pixels[@as(usize, oy) * ow ..][0..ow];
        for (out_row, acc, 0..) |*o, a, ox| {
            const cols_in: u32 = @min(fx, w - @as(u32, @intCast(ox)) * fx);
            const n = rows_in * cols_in;
            if (a[3] == 0) {
                o.* = .{ 0, 0, 0, 0 };
                continue;
            }
            o.* = .{
                @intCast((a[0] + a[3] / 2) / a[3]),
                @intCast((a[1] + a[3] / 2) / a[3]),
                @intCast((a[2] + a[3] / 2) / a[3]),
                @intCast((a[3] + n / 2) / n),
            };
        }
        if (native) |nat| for (nat[@as(usize, oy) * ow ..][0..ow], acc_n, acc) |*o, an, a| {
            if (a[3] == 0) {
                o.* = .{ 0, 0, 0, 0 };
                continue;
            }
            for (0..4) |k| o[k] = @intCast((an[k] + a[3] / 2) / a[3]);
        };
    }

    var opaque_ = !is_mask and key == null;
    if (mask_img) |m| {
        applyAlpha(pixels, ow, oh, m, true);
        opaque_ = false;
    }
    var soft = false;
    if (smask_img) |m| {
        applyAlpha(pixels, ow, oh, m, false);
        opaque_ = false;
        soft = true;
        if (matte) |mt| unMatte(pixels, mt);
        if (matte != null) if (native) |nat| {
            const mn = ctx.native.?.convert(ctx.native.?.ctx, cs, matte_comps[0..cs.n]);
            unMatteNative(nat, pixels, mn);
        };
    }
    if (key != null) opaque_ = false;
    return .{ .width = ow, .height = oh, .pixels = pixels, .stencil = is_mask, .interpolate = interpolate, .opaque_ = opaque_, .soft = soft, .native = native };
}

/// JPXDecode: the codestream's colour, or /ColorSpace when the dictionary
/// has one, and its opacity channel when /SMaskInData asks for it.
fn decodeJpx(ctx: Ctx, d: *const Dict, data: []const u8, interpolate: bool, target: [2]f64, depth: usize) Error!Image {
    const doc = ctx.doc;
    var dict_cs: ?*const color.ColorSpace = null;
    if (get2(d, "CS", "ColorSpace")) |cso| {
        dict_cs = color.loadCtx(ctx.colorCtx(), cso, ctx.resources) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (dict_cs) |c| if (c.family == .pattern) {
            dict_cs = null;
        };
    }
    const indexed = if (dict_cs) |c| c.family == .indexed else false;
    var want: ?[2]u32 = null;
    if (target[0] > 0 and target[1] > 0 and std.math.isFinite(target[0]) and std.math.isFinite(target[1])) {
        want = .{ @intFromFloat(@min(@ceil(target[0]), 1 << 20)), @intFromFloat(@min(@ceil(target[1]), 1 << 20)) };
    }
    // Of the JPX colour specifications the first by precedence that can be
    // used (ISO 32000-2 7.4.9): an ICC profile only with colour management
    // and when it reads. Chroma keys are ignored there too.
    var img = jpx.decode(ctx.gpa, data, .{
        .max_pixels = ctx.max_pixels,
        .reduce_to = want,
        .palette = !indexed,
        .chroma_key = false,
        .icc_usable = .{ .ctx = &ctx, .func = jpxIccUsable },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ImageTooLarge => return error.ImageTooLarge,
        error.InvalidJpx => return error.InvalidImage,
    };
    defer img.deinit(ctx.gpa);

    const smask_in_data = if (d.get("SMaskInData")) |v| (try doc.resolve(v)).asInt() orelse 0 else 0;
    var ncolor: usize = img.color_channels;
    var alpha_ch: ?usize = if (img.alpha != .none) ncolor else null;
    // Opacity without a channel definition: the extra channel.
    if (alpha_ch == null and smask_in_data != 0) {
        const n = if (dict_cs) |c| c.n else ncolor - 1;
        if (ncolor >= 2 and n == ncolor - 1 and (dict_cs != null or ncolor == 2 or ncolor == 4 or ncolor == 5)) {
            ncolor -= 1;
            alpha_ch = ncolor;
        }
    }
    if (smask_in_data == 0) alpha_ch = null;
    if (alpha_ch != null and (img.alpha == .premultiplied or smask_in_data == 2)) {
        img.alpha = .premultiplied;
        img.color_channels = @intCast(ncolor);
        jpx.unpremultiply(&img);
    }

    // The JPX colour space unless the dictionary has one that fits. An
    // embedded ICC profile (img.icc) is applied with colour management, and
    // otherwise (or when it is unusable) stands for the device space with
    // as many components.
    var cs: *const color.ColorSpace = switch (img.space) {
        .gray => &color.ColorSpace.gray,
        .srgb => &color.ColorSpace.rgb,
        .cmyk => &color.ColorSpace.cmyk,
        .icc, .unknown => jpxDefault(ncolor),
    };
    if (img.space == .icc and dict_cs == null and ctx.cms != null) {
        // The profile is read in place, and img.icc is freed on return.
        if (img.icc) |bytes| if (try color.fromProfile(ctx.keep, try ctx.keep.dupe(u8, bytes), ncolor)) |p| {
            cs = p;
        };
    }
    if (cs.n > ncolor) cs = jpxDefault(ncolor);
    if (dict_cs) |c| if (c.n <= ncolor) {
        cs = c;
    };
    const n = cs.n;

    // Samples of the colour channels, exact for indexed spaces and
    // colour-key masks and otherwise scaled to 8 bits.
    const has_key = if (d.get("Mask")) |m| (try doc.resolve(m)) == .array else false;
    const exact = indexed or has_key;
    const bits: u32 = if (exact) img.bits else 8;
    const nin = img.channels();
    const pixels = @as(usize, img.width) * img.height;
    const row_bytes = (@as(usize, img.width) * n * bits + 7) / 8;
    const out = try ctx.gpa.alloc(u8, row_bytes * img.height);
    defer ctx.gpa.free(out);
    @memset(out, 0);
    const wide = img.bits > 8;
    const max: u32 = (@as(u32, 1) << img.bits) - 1;
    var alpha: ?[]u8 = null;
    defer if (alpha) |a| ctx.gpa.free(a);
    if (alpha_ch != null) alpha = try ctx.gpa.alloc(u8, pixels);
    // Samples scaled to 8 bits.
    const to8 = try ctx.gpa.alloc(u8, max + 1);
    defer ctx.gpa.free(to8);
    for (to8, 0..) |*t, v| t.* = @intCast((v * 255 + max / 2) / max);
    for (0..img.height) |y| {
        const row = out[y * row_bytes ..][0..row_bytes];
        var bit: usize = 0;
        for (0..img.width) |x| {
            const i = y * img.width + x;
            for (0..n) |k| {
                const v = sample(img.data, wide, i * nin + k);
                if (bits == 8) {
                    row[x * n + k] = if (exact) @intCast(v) else to8[v];
                } else {
                    var b: u5 = @intCast(bits);
                    while (b > 0) : (bit += 1) {
                        b -= 1;
                        if ((v >> b) & 1 != 0) row[bit / 8] |= @as(u8, 0x80) >> @intCast(bit % 8);
                    }
                }
            }
            if (alpha) |a| a[i] = to8[sample(img.data, wide, i * nin + alpha_ch.?)];
        }
    }
    return finish(ctx, d, .{
        .data = out,
        .width = img.width,
        .height = img.height,
        .bpc = bits,
        .ncomp = n,
        .codec_cs = cs,
        .alpha = alpha,
    }, false, interpolate, target, depth);
}

/// jpx.Options.icc_usable: whether an ICC profile from a JPX colour
/// specification can be applied to so many channels.
fn jpxIccUsable(p: *const anyopaque, profile: []const u8, channels: usize) bool {
    const ctx: *const Ctx = @ptrCast(@alignCast(p));
    if (ctx.cms == null) return false;
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const cs = color.fromProfile(arena.allocator(), profile, channels) catch return false;
    return cs != null;
}

fn sample(data: []const u8, wide: bool, i: usize) u32 {
    return if (wide) @as(u32, data[2 * i]) << 8 | data[2 * i + 1] else data[i];
}

/// A soft mask image from 8-bit opacity values, box-filtered by fx × fy
/// like the image itself.
fn alphaImage(gpa: Allocator, a: []const u8, w: u32, h: u32, fx: u32, fy: u32) Allocator.Error!Image {
    const ow = (w + fx - 1) / fx;
    const oh = (h + fy - 1) / fy;
    const pixels = try gpa.alloc(Rgba, @as(usize, ow) * oh);
    for (0..oh) |oy| {
        for (0..ow) |ox| {
            var sum: u32 = 0;
            var cnt: u32 = 0;
            var y = oy * fy;
            while (y < @min(h, (oy + 1) * fy)) : (y += 1) {
                var x = ox * fx;
                while (x < @min(w, (ox + 1) * fx)) : (x += 1) {
                    sum += a[y * w + x];
                    cnt += 1;
                }
            }
            const v: u8 = @intCast((sum + cnt / 2) / @max(cnt, 1));
            pixels[oy * ow + ox] = .{ v, v, v, 255 };
        }
    }
    return .{ .width = ow, .height = oh, .pixels = pixels };
}

/// The device space for JPX colour channels: the first channel of two,
/// the first three of five or more.
fn jpxDefault(n: usize) *const color.ColorSpace {
    return switch (n) {
        0...2 => &color.ColorSpace.gray,
        4 => &color.ColorSpace.cmyk,
        else => &color.ColorSpace.rgb,
    };
}

fn reduceFactor(src: u32, target: f64) u32 {
    if (!(target > 0) or !std.math.isFinite(target)) return 1;
    const f = @floor(@as(f64, @floatFromInt(src)) / @max(1, target));
    return @intFromFloat(std.math.clamp(f, 1, 64));
}

/// Multiply image alpha by another image's gray value (soft mask) or by
/// its stencil alpha (explicit mask), resampling nearest-neighbour.
fn applyAlpha(pixels: []Rgba, w: u32, h: u32, m: Image, stencil: bool) void {
    for (0..h) |y| {
        const my = @min(m.height - 1, @as(u32, @intCast(y * m.height / h)));
        for (0..w) |x| {
            const mx = @min(m.width - 1, @as(u32, @intCast(x * m.width / w)));
            const mp = m.pixels[@as(usize, my) * m.width + mx];
            const v: u32 = if (stencil) mp[3] else mp[0];
            const p = &pixels[y * w + x];
            p[3] = @intCast(@as(u32, p[3]) * v / 255);
        }
    }
}

fn unMatte(pixels: []Rgba, matte: [3]f32) void {
    for (pixels) |*p| {
        if (p[3] == 0 or p[3] == 255) continue;
        const a: f32 = @as(f32, @floatFromInt(p[3])) / 255;
        for (0..3) |k| {
            const c: f32 = @as(f32, @floatFromInt(p[k])) / 255;
            const m = matte[k];
            const v = (c - m) / a + m;
            p[k] = @intFromFloat(std.math.clamp(v * 255 + 0.5, 0, 255));
        }
    }
}

fn unMatteNative(nat: [][4]u8, pixels: []const Rgba, matte: [4]f32) void {
    for (nat, pixels) |*p, px| {
        if (px[3] == 0 or px[3] == 255) continue;
        const a: f32 = @as(f32, @floatFromInt(px[3])) / 255;
        for (0..4) |k| {
            const c: f32 = @as(f32, @floatFromInt(p[k])) / 255;
            const v = (c - matte[k]) / a + matte[k];
            p[k] = @intFromFloat(std.math.clamp(v * 255 + 0.5, 0, 255));
        }
    }
}

/// Converts packed sample rows to RGBA.
const Converter = struct {
    cs: *const color.ColorSpace,
    raw: Raw,
    is_mask: bool,
    lo: *const [color.max_components]f32,
    hi: *const [color.max_components]f32,
    max_val: f32,
    /// Single-component spaces with bpc <= 8, and indexed spaces: colour
    /// per raw sample value.
    lut: ?[]Rgba = null,
    /// ICC profiles with up to 4 channels.
    table: ?*const color.icc.Table = null,
    /// With `table` and bpc <= 8: normalised table input per channel and
    /// sample value.
    norm: ?*const [4][256]f32 = null,
    intent: color.Intent = .relative,
    fast: enum { none, gray8, rgb8, cmyk8, lut, icc } = .none,
    comps: [color.max_components]f32 = undefined,
    cache_key: [color.max_components]u16 = undefined,
    cache_rgb: Rgba = .{ 0, 0, 0, 255 },
    cache_valid: bool = false,

    fn init(arena: Allocator, cs: *const color.ColorSpace, raw: Raw, is_mask: bool, lo: *const [color.max_components]f32, hi: *const [color.max_components]f32, default_decode: bool, intent: color.Intent) Allocator.Error!Converter {
        var c: Converter = .{
            .cs = cs,
            .raw = raw,
            .is_mask = is_mask,
            .lo = lo,
            .hi = hi,
            .max_val = @floatFromInt((@as(u32, 1) << @intCast(@min(raw.bpc, 16))) - 1),
            .intent = intent,
        };
        if (is_mask) return c;
        if (raw.bpc == 8 and default_decode) {
            switch (cs.family) {
                .gray => c.fast = .gray8,
                .rgb => c.fast = .rgb8,
                .cmyk => c.fast = .cmyk8,
                else => {},
            }
            if (c.fast != .none) return c;
        }
        if (raw.ncomp == 1 and raw.bpc <= 8) {
            const n: usize = @as(usize, 1) << @intCast(raw.bpc);
            const lut = try arena.alloc(Rgba, n);
            for (lut, 0..) |*e, v| {
                const f = lo[0] + @as(f32, @floatFromInt(v)) * (hi[0] - lo[0]) / c.max_val;
                const rgb = cs.toRgbIntent(&.{f}, intent);
                e.* = .{ toByte(rgb[0]), toByte(rgb[1]), toByte(rgb[2]), 255 };
            }
            c.lut = lut;
            c.fast = .lut;
        }
        return c;
    }

    fn sample(c: *const Converter, row: []const u8, idx: usize) u32 {
        const bpc = c.raw.bpc;
        switch (bpc) {
            8 => return if (idx < row.len) row[idx] else 0,
            16 => return if (2 * idx + 1 < row.len) (@as(u32, row[2 * idx]) << 8) | row[2 * idx + 1] else 0,
            1, 2, 4 => {
                const bit = idx * bpc;
                const byte_i = bit / 8;
                if (byte_i >= row.len) return 0;
                const shift: u3 = @intCast(8 - bpc - (bit % 8));
                return (row[byte_i] >> shift) & @as(u8, @intCast((@as(u16, 1) << @intCast(bpc)) - 1));
            },
            else => {
                // Arbitrary bit widths (e.g. 12): read big-endian bits.
                var v: u32 = 0;
                var b = idx * bpc;
                for (0..bpc) |_| {
                    const byte_i = b / 8;
                    if (byte_i >= row.len) return v;
                    v = (v << 1) | ((row[byte_i] >> @intCast(7 - b % 8)) & 1);
                    b += 1;
                }
                return v;
            },
        }
    }

    /// A row's colours converted to a target space (see `Native`).
    fn nativeRow(c: *const Converter, row: []const u8, out: [][4]u8, nat: Native) void {
        const n = c.raw.ncomp;
        var last: [color.max_components]u32 = undefined;
        var last_out: [4]u8 = .{ 0, 0, 0, 0 };
        var have = false;
        for (out, 0..) |*o, x| {
            var keyv: [color.max_components]u32 = undefined;
            for (0..n) |k| keyv[k] = c.sample(row, x * n + k);
            if (have and std.mem.eql(u32, last[0..n], keyv[0..n])) {
                o.* = last_out;
                continue;
            }
            var comps: [color.max_components]f32 = undefined;
            for (0..n) |k| comps[k] = c.lo[k] + @as(f32, @floatFromInt(keyv[k])) * (c.hi[k] - c.lo[k]) / c.max_val;
            const v = nat.convert(nat.ctx, c.cs, comps[0..n]);
            for (0..4) |k| o[k] = toByte(v[k]);
            last = keyv;
            last_out = o.*;
            have = true;
        }
    }

    fn convertRow(c: *Converter, row: []const u8, out: []Rgba, key: ?[color.max_components][2]u32) void {
        const n = c.raw.ncomp;
        const w = out.len;
        if (c.is_mask) {
            // Stencil: Decode [0 1] (default) paints where the sample is 0.
            const invert = c.lo[0] > c.hi[0];
            for (out, 0..) |*o, x| {
                const s = c.sample(row, x);
                const paint = (s == 0) != invert;
                o.* = .{ 0, 0, 0, if (paint) 255 else 0 };
            }
            return;
        }
        switch (c.fast) {
            .gray8 => for (out, 0..) |*o, x| {
                const g = if (x < row.len) row[x] else 0;
                o.* = .{ g, g, g, 255 };
            },
            .rgb8 => for (out, 0..) |*o, x| {
                if (3 * x + 2 < row.len) {
                    o.* = .{ row[3 * x], row[3 * x + 1], row[3 * x + 2], 255 };
                } else o.* = .{ 0, 0, 0, 255 };
            },
            .cmyk8 => for (out, 0..) |*o, x| {
                if (4 * x + 3 < row.len) {
                    const k = c.cachedCmyk(row[4 * x ..][0..4]);
                    o.* = k;
                } else o.* = .{ 0, 0, 0, 255 };
            },
            .lut => {
                const lut = c.lut.?;
                for (out, 0..) |*o, x| o.* = lut[@min(lut.len - 1, c.sample(row, x))];
            },
            .icc => if (c.norm) |norm| {
                const t = c.table.?;
                var v: [4]f32 = undefined;
                var keyv: [4]u8 = undefined;
                var last: ?[4]u8 = null;
                var last_px: Rgba = .{ 0, 0, 0, 255 };
                for (out, 0..) |*o, x| {
                    for (0..n) |k| keyv[k] = @intCast(c.sample(row, x * n + k));
                    if (last) |l| if (std.mem.eql(u8, l[0..n], keyv[0..n])) {
                        o.* = last_px;
                        continue;
                    };
                    for (0..n) |k| v[k] = norm[k][keyv[k]];
                    const rgb = t.lookup(v[0..n]);
                    o.* = .{ rgb[0], rgb[1], rgb[2], 255 };
                    last = keyv;
                    last_px = o.*;
                }
            } else {
                const t = c.table.?;
                const space = c.cs.icc.?;
                var v: [color.icc.max_channels]f32 = undefined;
                var keyv: [4]u16 = undefined;
                var last: ?[4]u16 = null;
                var last_px: Rgba = .{ 0, 0, 0, 255 };
                for (out, 0..) |*o, x| {
                    for (0..n) |k| keyv[k] = @intCast(c.sample(row, x * n + k));
                    if (last) |l| if (std.mem.eql(u16, l[0..n], keyv[0..n])) {
                        o.* = last_px;
                        continue;
                    };
                    for (0..n) |k| c.comps[k] = c.lo[k] + @as(f32, @floatFromInt(keyv[k])) * (c.hi[k] - c.lo[k]) / c.max_val;
                    space.normalise(c.comps[0..n], &v);
                    const rgb = t.lookup(v[0..n]);
                    o.* = .{ rgb[0], rgb[1], rgb[2], 255 };
                    last = keyv;
                    last_px = o.*;
                }
            },
            .none => for (out, 0..) |*o, x| {
                var keyv: [color.max_components]u16 = undefined;
                for (0..n) |k| keyv[k] = @intCast(c.sample(row, x * n + k));
                if (c.cache_valid and std.mem.eql(u16, keyv[0..n], c.cache_key[0..n])) {
                    o.* = c.cache_rgb;
                    continue;
                }
                for (0..n) |k| {
                    const v: f32 = @floatFromInt(keyv[k]);
                    c.comps[k] = c.lo[k] + v * (c.hi[k] - c.lo[k]) / c.max_val;
                }
                const rgb = c.cs.toRgbIntent(c.comps[0..n], c.intent);
                o.* = .{ toByte(rgb[0]), toByte(rgb[1]), toByte(rgb[2]), 255 };
                c.cache_key = keyv;
                c.cache_rgb = o.*;
                c.cache_valid = true;
            },
        }
        if (key) |kr| {
            for (out, 0..) |*o, x| {
                var inside = true;
                for (0..n) |k| {
                    const s = c.sample(row, x * n + k);
                    if (s < kr[k][0] or s > kr[k][1]) {
                        inside = false;
                        break;
                    }
                }
                if (inside) o[3] = 0;
            }
        }
        _ = w;
    }

    fn cachedCmyk(c: *Converter, px: *const [4]u8) Rgba {
        const keyv: [4]u16 = .{ px[0], px[1], px[2], px[3] };
        if (c.cache_valid and std.mem.eql(u16, &keyv, c.cache_key[0..4])) return c.cache_rgb;
        const rgb = color.cmykToRgb(@as(f32, @floatFromInt(px[0])) / 255, @as(f32, @floatFromInt(px[1])) / 255, @as(f32, @floatFromInt(px[2])) / 255, @as(f32, @floatFromInt(px[3])) / 255);
        const out: Rgba = .{ toByte(rgb[0]), toByte(rgb[1]), toByte(rgb[2]), 255 };
        @memcpy(c.cache_key[0..4], &keyv);
        c.cache_rgb = out;
        c.cache_valid = true;
        return out;
    }
};

fn toByte(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v * 255 + 0.5, 0, 255));
}
