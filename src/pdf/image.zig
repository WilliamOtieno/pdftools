//! Raster images (PNG, JPEG, GIF, BMP, TIFF) -> PDF image XObjects and
//! image-only PDFs.
//!
//! PNG: every colour type and bit depth (1-16), palettes, tRNS (colour-key
//! /Mask or /SMask), Adam7 interlacing, alpha channels (/SMask, dropped, or
//! composited onto a background colour). Non-interlaced PNGs without an
//! alpha channel are embedded without re-encoding: the concatenated IDAT
//! data is a valid FlateDecode stream with a PNG predictor.
//!
//! JPEG: DCTDecode passthrough. SOFn gives size/components, JFIF/EXIF give
//! the resolution, an Adobe APP14 marker on a 4-component image means
//! inverted CMYK (/Decode [1 0 1 0 1 0 1 0]).
//!
//! GIF, BMP and TIFF are decoded by rasterdec.zig and written compactly:
//! palette images as /Indexed with as few bits as their colours need,
//! bilevel images as 1 bit, everything Flate-compressed; a transparent
//! palette entry as a colour-key /Mask, other alpha as an /SMask (or
//! dropped, or composited, as for PNG). A TIFF's single JPEG strip goes in
//! as DCTDecode and its single CCITT strip as CCITTFaxDecode; the PNG or
//! JPEG inside a BMP goes in as such.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const object = @import("object.zig");
const Object = object.Object;
const Dict = object.Dict;
const Ref = object.Ref;
const filters = @import("filters.zig");
const rasterdec = @import("rasterdec.zig");

pub const Error = error{ UnsupportedImageFormat, InvalidImage, ImageTooLarge } || document.Error;

/// Largest PNG accepted, in pixels (16384 x 16384).
pub const max_pixels: u64 = 1 << 28;

pub const Format = enum { png, jpeg, gif, bmp, tiff, unknown };

pub fn detectFormat(bytes: []const u8) Format {
    if (std.mem.startsWith(u8, bytes, png_signature)) return .png;
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return .jpeg;
    return switch (rasterdec.detect(bytes) orelse return .unknown) {
        .gif => .gif,
        .bmp => .bmp,
        .tiff => .tiff,
    };
}

pub const EmbedOptions = struct {
    /// Drop the alpha channel instead of emitting an /SMask (ImageMagick `-alpha off`).
    alpha_off: bool = false,
    /// Composite transparent pixels onto this colour instead of keeping
    /// transparency (ImageMagick `-alpha remove`, `-flatten`). Ignored when
    /// `alpha_off` is set.
    background: ?[3]u8 = null,
};

pub const EmbeddedImage = struct {
    /// Image XObject in `doc`.
    ref: Ref,
    width: u32,
    height: u32,
    /// Resolution from the file (PNG pHYs, JPEG JFIF, BMP, TIFF), 72 when
    /// unknown.
    dpi_x: f64 = 72,
    dpi_y: f64 = 72,
    format: Format = .unknown,

    /// Natural size in points at the file resolution (or `dpi` when given).
    pub fn sizePoints(img: EmbeddedImage, dpi: ?f64) [2]f64 {
        const dx = dpi orelse img.dpi_x;
        const dy = dpi orelse img.dpi_y;
        return .{
            @as(f64, @floatFromInt(img.width)) * 72.0 / dx,
            @as(f64, @floatFromInt(img.height)) * 72.0 / dy,
        };
    }
};

pub const ConvertOptions = struct {
    alpha_off: bool = false,
    /// Composite transparency onto this colour (see EmbedOptions.background).
    background: ?[3]u8 = null,
    /// Page size in points; null = size of the image at its resolution.
    page_size: ?[2]f64 = null,
    margin: f64 = 0,
    dpi: ?f64 = null,
    /// With `page_size`: scale the image to fit the page (up or down), or
    /// only shrink images that do not fit.
    fit: Fit = .fit,

    pub const Fit = enum { fit, shrink };
};

/// Embed a PNG, JPEG, GIF, BMP or TIFF image as an image XObject.
pub fn embedImage(doc: *Document, bytes: []const u8, opts: EmbedOptions) !EmbeddedImage {
    return switch (detectFormat(bytes)) {
        .png => embedPng(doc, bytes, opts),
        .jpeg => embedJpeg(doc, bytes),
        .gif, .bmp, .tiff => |f| embedDecoded(doc, bytes, opts, f),
        .unknown => error.UnsupportedImageFormat,
    };
}

/// One page per image, in order.
pub fn imagesToPdf(gpa: Allocator, images: []const []const u8, opts: ConvertOptions) !*Document {
    const doc = try Document.create(gpa);
    errdefer doc.deinit();
    doc.version = .{ .major = 1, .minor = 3 }; // raised by embedImage as needed
    var refs: std.ArrayList(Ref) = .empty;
    defer refs.deinit(gpa);
    for (images) |bytes| {
        const img = try embedImage(doc, bytes, .{ .alpha_off = opts.alpha_off, .background = opts.background });
        const size = img.sizePoints(opts.dpi);
        const m = @max(0, opts.margin);
        var media: [2]f64 = undefined;
        var place: [4]f64 = undefined;
        if (opts.page_size) |ps| {
            media = ps;
            place = fitRect(ps, m, size, opts.fit);
        } else {
            media = .{ size[0] + 2 * m, size[1] + 2 * m };
            place = .{ m, m, size[0], size[1] };
        }
        try refs.append(gpa, try addImagePage(doc, img, media, place));
    }
    try doc.setPages(refs.items);
    return doc;
}

/// Place an image of natural size `size` on a page of size `page`, inside
/// `margin`, preserving aspect ratio and centred. Returns [x, y, w, h].
pub fn fitRect(page: [2]f64, margin: f64, size: [2]f64, fit: ConvertOptions.Fit) [4]f64 {
    const aw = @max(1, page[0] - 2 * margin);
    const ah = @max(1, page[1] - 2 * margin);
    var s = @min(aw / size[0], ah / size[1]);
    if (fit == .shrink) s = @min(s, 1);
    const w = size[0] * s;
    const h = size[1] * s;
    return .{ (page[0] - w) / 2, (page[1] - h) / 2, w, h };
}

/// Create a page of size `media` (points) showing `img` at `place`
/// ([x, y, w, h] in points). The page is added as an indirect object but
/// not inserted into the page tree (use Document.setPages).
pub fn addImagePage(doc: *Document, img: EmbeddedImage, media: [2]f64, place: [4]f64) !Ref {
    const a = doc.allocator();
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    w.writeAll("q ") catch return error.OutOfMemory;
    for ([_]f64{ place[2], 0, 0, place[3], place[0], place[1] }) |v| {
        object.writeReal(w, v) catch return error.OutOfMemory;
        w.writeByte(' ') catch return error.OutOfMemory;
    }
    w.writeAll("cm /Im0 Do Q\n") catch return error.OutOfMemory;
    const content_ref = try doc.addStream(null, aw.written());

    const xobjects = try Dict.create(a);
    try xobjects.put(a, "Im0", .{ .ref = img.ref });
    const res = try Dict.create(a);
    try res.put(a, "XObject", .{ .dict = xobjects });

    const page = try Dict.create(a);
    try page.put(a, "Type", .{ .name = "Page" });
    try page.put(a, "MediaBox", try Object.rect(a, .{ 0, 0, media[0], media[1] }));
    try page.put(a, "Resources", .{ .dict = res });
    try page.put(a, "Contents", .{ .ref = content_ref });
    return doc.add(.{ .dict = page });
}

fn requireVersion(doc: *Document, minor: u8) void {
    if (!doc.version.atLeast(1, minor)) doc.version = .{ .major = 1, .minor = minor };
}

// JPEG

pub const JpegInfo = struct {
    width: u32,
    height: u32,
    components: u8,
    precision: u8,
    /// Adobe APP14 marker present.
    adobe: bool = false,
    dpi_x: f64 = 72,
    dpi_y: f64 = 72,
};

fn be16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .big);
}

fn be32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

pub fn parseJpeg(bytes: []const u8) Error!JpegInfo {
    if (detectFormat(bytes) != .jpeg) return error.InvalidImage;
    var info: ?JpegInfo = null;
    var adobe = false;
    var jfif_dpi: ?[2]f64 = null;
    var exif_dpi: ?[2]f64 = null;
    var pos: usize = 2;
    while (pos + 1 < bytes.len) {
        if (bytes[pos] != 0xFF) {
            pos += 1; // tolerate garbage between segments
            continue;
        }
        var m = bytes[pos + 1];
        pos += 2;
        while (m == 0xFF and pos < bytes.len) : (pos += 1) m = bytes[pos]; // fill bytes
        if (m == 0xD8 or m == 0x01 or (m >= 0xD0 and m <= 0xD7)) continue;
        if (m == 0xD9 or m == 0xDA) break;
        if (pos + 2 > bytes.len) break;
        const len = be16(bytes[pos..]);
        if (len < 2) return error.InvalidImage;
        const seg = bytes[@min(pos + 2, bytes.len)..@min(pos + len, bytes.len)];
        pos += len;
        switch (m) {
            0xC0...0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => {
                if (seg.len < 6) return error.InvalidImage;
                info = .{
                    .precision = seg[0],
                    .height = be16(seg[1..]),
                    .width = be16(seg[3..]),
                    .components = seg[5],
                };
            },
            0xE0 => if (seg.len >= 12 and std.mem.eql(u8, seg[0..5], "JFIF\x00")) {
                const units = seg[7];
                const xd: f64 = @floatFromInt(be16(seg[8..]));
                const yd: f64 = @floatFromInt(be16(seg[10..]));
                if (xd > 0 and yd > 0) {
                    if (units == 1) jfif_dpi = .{ xd, yd } else if (units == 2) jfif_dpi = .{ xd * 2.54, yd * 2.54 };
                }
            },
            0xE1 => if (seg.len > 14 and std.mem.eql(u8, seg[0..6], "Exif\x00\x00")) {
                exif_dpi = parseExifDpi(seg[6..]);
            },
            0xEE => if (seg.len >= 5 and std.mem.eql(u8, seg[0..5], "Adobe")) {
                adobe = true;
            },
            else => {},
        }
    }
    var out = info orelse return error.InvalidImage;
    if (out.width == 0 or out.height == 0) return error.InvalidImage;
    if (out.components != 1 and out.components != 3 and out.components != 4) return error.InvalidImage;
    out.adobe = adobe;
    if (jfif_dpi orelse exif_dpi) |d| {
        out.dpi_x = d[0];
        out.dpi_y = d[1];
    }
    return out;
}

/// XResolution/YResolution/ResolutionUnit from a TIFF header (EXIF IFD0).
fn parseExifDpi(tiff: []const u8) ?[2]f64 {
    if (tiff.len < 8) return null;
    const little = tiff[0] == 'I' and tiff[1] == 'I';
    if (!little and !(tiff[0] == 'M' and tiff[1] == 'M')) return null;
    const endian: std.builtin.Endian = if (little) .little else .big;
    const rd16 = struct {
        fn f(b: []const u8, off: usize, e: std.builtin.Endian) ?u16 {
            if (off + 2 > b.len) return null;
            return std.mem.readInt(u16, b[off..][0..2], e);
        }
    }.f;
    const rd32 = struct {
        fn f(b: []const u8, off: usize, e: std.builtin.Endian) ?u32 {
            if (off + 4 > b.len) return null;
            return std.mem.readInt(u32, b[off..][0..4], e);
        }
    }.f;
    const ifd = rd32(tiff, 4, endian) orelse return null;
    const n = rd16(tiff, ifd, endian) orelse return null;
    var xres: ?f64 = null;
    var yres: ?f64 = null;
    var unit: u16 = 2;
    for (0..n) |i| {
        const e = ifd + 2 + i * 12;
        const tag = rd16(tiff, e, endian) orelse break;
        switch (tag) {
            0x011A, 0x011B => {
                const off = rd32(tiff, e + 8, endian) orelse continue;
                const num = rd32(tiff, off, endian) orelse continue;
                const den = rd32(tiff, off + 4, endian) orelse continue;
                if (num == 0 or den == 0) continue;
                const v = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
                if (tag == 0x011A) xres = v else yres = v;
            },
            0x0128 => unit = rd16(tiff, e + 8, endian) orelse 2,
            else => {},
        }
    }
    const x = xres orelse return null;
    const y = yres orelse x;
    return switch (unit) {
        2 => .{ x, y },
        3 => .{ x * 2.54, y * 2.54 },
        else => null,
    };
}

fn embedJpeg(doc: *Document, bytes: []const u8) !EmbeddedImage {
    return embedJpegWith(doc, bytes, false);
}

/// `no_transform`: three components that are RGB, not YCbCr (/ColorTransform 0).
fn embedJpegWith(doc: *Document, bytes: []const u8, no_transform: bool) !EmbeddedImage {
    const info = try parseJpeg(bytes);
    const a = doc.allocator();
    const d = try Dict.create(a);
    try d.put(a, "Type", .{ .name = "XObject" });
    try d.put(a, "Subtype", .{ .name = "Image" });
    try d.put(a, "Width", Object.int(info.width));
    try d.put(a, "Height", Object.int(info.height));
    try d.put(a, "ColorSpace", .{ .name = switch (info.components) {
        1 => "DeviceGray",
        3 => "DeviceRGB",
        else => "DeviceCMYK",
    } });
    try d.put(a, "BitsPerComponent", Object.int(8));
    if (info.components == 4 and info.adobe) {
        try d.put(a, "Decode", try Object.newArray(a, &.{
            Object.int(1), Object.int(0), Object.int(1), Object.int(0),
            Object.int(1), Object.int(0), Object.int(1), Object.int(0),
        }));
    }
    try d.put(a, "Filter", .{ .name = "DCTDecode" });
    if (no_transform and info.components == 3) {
        const parms = try Dict.create(a);
        try parms.put(a, "ColorTransform", Object.int(0));
        try d.put(a, "DecodeParms", .{ .dict = parms });
    }
    const ref = try doc.addStream(d, try a.dupe(u8, bytes));
    if (info.precision != 8 or info.adobe) requireVersion(doc, 3);
    return .{
        .ref = ref,
        .width = info.width,
        .height = info.height,
        .dpi_x = sanitizeDpi(info.dpi_x),
        .dpi_y = sanitizeDpi(info.dpi_y),
        .format = .jpeg,
    };
}

fn sanitizeDpi(d: f64) f64 {
    if (!std.math.isFinite(d) or d < 1 or d > 100_000) return 72;
    return d;
}

// PNG

const png_signature = "\x89PNG\r\n\x1a\n";

pub const PngInfo = struct {
    width: u32,
    height: u32,
    depth: u8,
    color_type: u8,
    interlaced: bool,
    /// RGB triples.
    palette: []const u8 = &.{},
    trns: ?[]const u8 = null,
    /// Concatenated IDAT data (zlib stream).
    idat: []const u8 = &.{},
    dpi_x: f64 = 72,
    dpi_y: f64 = 72,

    pub fn channels(p: PngInfo) u8 {
        return switch (p.color_type) {
            0, 3 => 1,
            2 => 3,
            4 => 2,
            6 => 4,
            else => 1,
        };
    }

    /// Bits per pixel in the PNG data.
    pub fn bitsPerPixel(p: PngInfo) usize {
        return @as(usize, p.channels()) * p.depth;
    }

    pub fn rowBytes(p: PngInfo, width: usize) usize {
        return (width * p.bitsPerPixel() + 7) / 8;
    }
};

/// Parse PNG chunks. `idat` is allocated with `alloc` when the image has
/// more than one IDAT chunk, else it points into `bytes`.
pub fn parsePng(alloc: Allocator, bytes: []const u8) Error!PngInfo {
    if (!std.mem.startsWith(u8, bytes, png_signature)) return error.InvalidImage;
    var info: PngInfo = .{ .width = 0, .height = 0, .depth = 0, .color_type = 0, .interlaced = false };
    var have_ihdr = false;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(alloc);
    var total: usize = 0;
    var pos: usize = png_signature.len;
    while (pos + 8 <= bytes.len) {
        const len: usize = be32(bytes[pos..]);
        const typ = bytes[pos + 4 .. pos + 8];
        const body_start = pos + 8;
        const body_end = @min(body_start +| len, bytes.len);
        const body = bytes[body_start..body_end];
        pos = body_end +| 4;
        if (std.mem.eql(u8, typ, "IHDR")) {
            if (body.len < 13) return error.InvalidImage;
            info.width = be32(body[0..]);
            info.height = be32(body[4..]);
            info.depth = body[8];
            info.color_type = body[9];
            if (body[10] != 0 or body[11] != 0) return error.InvalidImage;
            info.interlaced = body[12] == 1;
            have_ihdr = true;
        } else if (std.mem.eql(u8, typ, "PLTE")) {
            info.palette = body[0 .. body.len - body.len % 3];
        } else if (std.mem.eql(u8, typ, "tRNS")) {
            info.trns = body;
        } else if (std.mem.eql(u8, typ, "pHYs")) {
            // Unit 0 only gives the aspect ratio: ignored (72 dpi).
            if (body.len >= 9 and body[8] == 1) {
                const px: f64 = @floatFromInt(be32(body[0..]));
                const py: f64 = @floatFromInt(be32(body[4..]));
                if (px > 0 and py > 0) {
                    // Like ImageMagick: pixels/cm, then dpi rounded to 2 decimals
                    // (3780 px/m -> 96.01 dpi, 11811 px/m -> 300 dpi).
                    info.dpi_x = sanitizeDpi(@floor(254.0 * (px / 100.0) + 0.5) / 100.0);
                    info.dpi_y = sanitizeDpi(@floor(254.0 * (py / 100.0) + 0.5) / 100.0);
                }
            }
        } else if (std.mem.eql(u8, typ, "IDAT")) {
            try parts.append(alloc, body);
            total += body.len;
        } else if (std.mem.eql(u8, typ, "IEND")) {
            break;
        }
    }
    if (!have_ihdr or parts.items.len == 0) return error.InvalidImage;
    if (info.width == 0 or info.height == 0) return error.InvalidImage;
    if (info.width > 1 << 24 or info.height > 1 << 24) return error.ImageTooLarge;
    const ok = switch (info.color_type) {
        0 => info.depth == 1 or info.depth == 2 or info.depth == 4 or info.depth == 8 or info.depth == 16,
        3 => info.depth == 1 or info.depth == 2 or info.depth == 4 or info.depth == 8,
        2, 4, 6 => info.depth == 8 or info.depth == 16,
        else => false,
    };
    if (!ok) return error.InvalidImage;
    if (info.color_type == 3 and info.palette.len == 0) return error.InvalidImage;
    // Resource limits for untrusted input: 2^28 pixels (16384 x 16384) and
    // 4 GiB of decoded samples.
    if (@as(u64, info.width) * info.height > max_pixels) return error.ImageTooLarge;
    const raw = (@as(u64, info.rowBytes(info.width)) + 1) * info.height;
    if (raw > 4 << 30) return error.ImageTooLarge;
    // Deflate cannot expand data more than ~1032:1, so a header whose
    // dimensions need far more than that is corrupt (or a decompression
    // amplification attempt): reject rather than fill gigabytes with zeros.
    if (raw > @as(u64, total) * 1032 + 64 * 1024) return error.InvalidImage;

    if (parts.items.len == 1) {
        info.idat = parts.items[0];
    } else {
        const buf = try alloc.alloc(u8, total);
        var o: usize = 0;
        for (parts.items) |p| {
            @memcpy(buf[o .. o + p.len], p);
            o += p.len;
        }
        info.idat = buf;
    }
    return info;
}

const Transparency = enum {
    none,
    /// /Mask [ranges] built from tRNS.
    color_key,
    /// /SMask from the alpha channel or palette alpha.
    smask,
    /// Blend onto the background colour.
    composite,
};

fn transparencyOf(p: PngInfo, opts: EmbedOptions) Transparency {
    const has_alpha = switch (p.color_type) {
        4, 6 => true,
        3 => if (p.trns) |t| blk: {
            const n = @min(t.len, p.palette.len / 3);
            for (t[0..n]) |v| if (v != 255) break :blk true;
            break :blk false;
        } else false,
        0 => p.trns != null and p.trns.?.len >= 2,
        2 => p.trns != null and p.trns.?.len >= 6,
        else => false,
    };
    if (!has_alpha or opts.alpha_off) return .none;
    if (opts.background != null) return .composite;
    return switch (p.color_type) {
        4, 6 => .smask,
        // 16-bit colour keys are mishandled by some renderers (Ghostscript).
        0, 2 => if (p.depth == 16) .smask else .color_key,
        3 => if (paletteKeyRange(p) != null) .color_key else .smask,
        else => .none,
    };
}

/// For a palette whose alpha values are all 0 or 255 with the transparent
/// entries forming one contiguous index range: that range.
fn paletteKeyRange(p: PngInfo) ?[2]u32 {
    const t = p.trns orelse return null;
    const n = @min(t.len, p.palette.len / 3);
    var lo: ?u32 = null;
    var hi: u32 = 0;
    for (t[0..n], 0..) |v, i| {
        if (v == 255) continue;
        if (v != 0) return null;
        if (lo == null) lo = @intCast(i) else if (hi + 1 != i) return null;
        hi = @intCast(i);
    }
    return .{ lo orelse return null, hi };
}

fn colorKeyMask(a: Allocator, p: PngInfo) !?Object {
    switch (p.color_type) {
        3 => {
            const r = paletteKeyRange(p) orelse return null;
            return try Object.newArray(a, &.{ Object.int(r[0]), Object.int(r[1]) });
        },
        0, 2 => {
            const t = p.trns.?;
            const n: usize = if (p.color_type == 0) 1 else 3;
            const max: u32 = (@as(u32, 1) << @intCast(p.depth)) - 1;
            var items: [6]Object = undefined;
            for (0..n) |i| {
                const v = @min(@as(u32, be16(t[i * 2 ..])), max);
                items[i * 2] = Object.int(v);
                items[i * 2 + 1] = Object.int(v);
            }
            return try Object.newArray(a, items[0 .. n * 2]);
        },
        else => return null,
    }
}

fn embedPng(doc: *Document, bytes: []const u8, opts: EmbedOptions) !EmbeddedImage {
    const gpa = doc.gpa;
    const a = doc.allocator();
    var tmp_state: std.heap.ArenaAllocator = .init(gpa);
    defer tmp_state.deinit();
    const tmp = tmp_state.allocator();

    const p = try parsePng(tmp, bytes);
    const mode = transparencyOf(p, opts);
    const w: usize = p.width;
    const h: usize = p.height;

    const dict = try Dict.create(a);
    try dict.put(a, "Type", .{ .name = "XObject" });
    try dict.put(a, "Subtype", .{ .name = "Image" });
    try dict.put(a, "Width", Object.int(w));
    try dict.put(a, "Height", Object.int(h));

    const result: EmbeddedImage = .{
        .ref = undefined,
        .width = p.width,
        .height = p.height,
        .dpi_x = p.dpi_x,
        .dpi_y = p.dpi_y,
        .format = .png,
    };

    // Fast path: reuse the IDAT stream as-is.
    if (!p.interlaced and (p.color_type == 0 or p.color_type == 2 or p.color_type == 3) and
        (mode == .none or mode == .color_key))
    {
        try putColorSpace(a, dict, p, p.color_type);
        try dict.put(a, "BitsPerComponent", Object.int(p.depth));
        if (mode == .color_key) if (try colorKeyMask(a, p)) |m| try dict.put(a, "Mask", m);
        try dict.put(a, "Filter", .{ .name = "FlateDecode" });
        try dict.put(a, "DecodeParms", try predictorParms(a, p.channels(), p.depth, w));
        var r = result;
        r.ref = try doc.addStream(dict, try a.dupe(u8, p.idat));
        if (p.depth == 16) requireVersion(doc, 5);
        return r;
    }

    // Slow path: decode the pixels.
    const raw = try decodePngPixels(tmp, p);
    const in_row = p.rowBytes(w);
    var main_ref: Ref = undefined;

    switch (mode) {
        .none, .color_key => {
            var out_ct = p.color_type;
            var data = raw;
            var out_row = in_row;
            if (p.color_type == 4 or p.color_type == 6) {
                // Drop the alpha channel.
                out_ct = if (p.color_type == 4) 0 else 2;
                const cc: usize = p.channels() - 1;
                const bps: usize = p.depth / 8;
                out_row = w * cc * bps;
                data = try tmp.alloc(u8, out_row * h);
                for (0..h) |y| {
                    const src = raw[y * in_row ..][0..in_row];
                    const dst = data[y * out_row ..][0..out_row];
                    for (0..w) |x| {
                        @memcpy(dst[x * cc * bps ..][0 .. cc * bps], src[x * (cc + 1) * bps ..][0 .. cc * bps]);
                    }
                }
            }
            try putColorSpace(a, dict, p, out_ct);
            try dict.put(a, "BitsPerComponent", Object.int(p.depth));
            if (mode == .color_key) if (try colorKeyMask(a, p)) |m| try dict.put(a, "Mask", m);
            const colors: usize = if (out_ct == 2) 3 else 1;
            main_ref = try putCompressedStream(doc, tmp, dict, data, out_row, h, colors, p.depth, w);
            if (p.depth == 16) requireVersion(doc, 5);
        },
        .smask => {
            const alpha = try tmp.alloc(u8, w * h);
            var color = raw;
            var out_ct = p.color_type;
            var out_row = in_row;
            if (p.color_type == 3) {
                const t = p.trns.?;
                for (0..h) |y| {
                    const src = raw[y * in_row ..][0..in_row];
                    for (0..w) |x| {
                        const idx = getPacked(src, x, p.depth);
                        alpha[y * w + x] = if (idx < t.len) t[idx] else 255;
                    }
                }
            } else if (p.color_type == 0 or p.color_type == 2) {
                for (0..h) |y| {
                    const src = raw[y * in_row ..][0..in_row];
                    for (0..w) |x| alpha[y * w + x] = rgba8(p, src, x)[3];
                }
            } else {
                out_ct = if (p.color_type == 4) 0 else 2;
                const cc: usize = p.channels() - 1;
                const bps: usize = p.depth / 8;
                out_row = w * cc * bps;
                color = try tmp.alloc(u8, out_row * h);
                for (0..h) |y| {
                    const src = raw[y * in_row ..][0..in_row];
                    const dst = color[y * out_row ..][0..out_row];
                    for (0..w) |x| {
                        const px = src[x * (cc + 1) * bps ..][0 .. (cc + 1) * bps];
                        @memcpy(dst[x * cc * bps ..][0 .. cc * bps], px[0 .. cc * bps]);
                        alpha[y * w + x] = px[cc * bps]; // high byte for 16-bit
                    }
                }
            }
            try putColorSpace(a, dict, p, out_ct);
            try dict.put(a, "BitsPerComponent", Object.int(p.depth));
            const colors: usize = if (out_ct == 2) 3 else 1;
            if (!allOpaque(alpha)) {
                const sm = try Dict.create(a);
                try sm.put(a, "Type", .{ .name = "XObject" });
                try sm.put(a, "Subtype", .{ .name = "Image" });
                try sm.put(a, "Width", Object.int(w));
                try sm.put(a, "Height", Object.int(h));
                try sm.put(a, "ColorSpace", .{ .name = "DeviceGray" });
                try sm.put(a, "BitsPerComponent", Object.int(8));
                const sm_ref = try putCompressedStream(doc, tmp, sm, alpha, w, h, 1, 8, w);
                try dict.put(a, "SMask", .{ .ref = sm_ref });
                requireVersion(doc, 4);
            }
            main_ref = try putCompressedStream(doc, tmp, dict, color, out_row, h, colors, p.depth, w);
            if (p.depth == 16) requireVersion(doc, 5);
        },
        .composite => {
            const bg = opts.background.?;
            const gray = (p.color_type == 0 or p.color_type == 4) and bg[0] == bg[1] and bg[1] == bg[2];
            const cc: usize = if (gray) 1 else 3;
            const out = try tmp.alloc(u8, w * h * cc);
            for (0..h) |y| {
                const src = raw[y * in_row ..][0..in_row];
                for (0..w) |x| {
                    const px = rgba8(p, src, x);
                    const al: u32 = px[3];
                    for (0..cc) |c| {
                        const v: u32 = (@as(u32, px[c]) * al + @as(u32, bg[c]) * (255 - al) + 127) / 255;
                        out[(y * w + x) * cc + c] = @intCast(v);
                    }
                }
            }
            try dict.put(a, "ColorSpace", .{ .name = if (gray) "DeviceGray" else "DeviceRGB" });
            try dict.put(a, "BitsPerComponent", Object.int(8));
            main_ref = try putCompressedStream(doc, tmp, dict, out, w * cc, h, cc, 8, w);
        },
    }
    var r = result;
    r.ref = main_ref;
    return r;
}

fn allOpaque(alpha: []const u8) bool {
    for (alpha) |v| if (v != 255) return false;
    return true;
}

fn putColorSpace(a: Allocator, dict: *Dict, p: PngInfo, ct: u8) !void {
    switch (ct) {
        0, 4 => try dict.put(a, "ColorSpace", .{ .name = "DeviceGray" }),
        2, 6 => try dict.put(a, "ColorSpace", .{ .name = "DeviceRGB" }),
        3 => {
            const entries: usize = @min(p.palette.len / 3, 256);
            const pal = try a.dupe(u8, p.palette[0 .. entries * 3]);
            try dict.put(a, "ColorSpace", try Object.newArray(a, &.{
                .{ .name = "Indexed" },
                .{ .name = "DeviceRGB" },
                Object.int(entries - 1),
                .{ .string = .{ .bytes = pal, .hex = true } },
            }));
        },
        else => unreachable,
    }
}

fn predictorParms(a: Allocator, colors: usize, bpc: usize, columns: usize) !Object {
    const parms = try Dict.create(a);
    try parms.put(a, "Predictor", Object.int(15));
    try parms.put(a, "Colors", Object.int(colors));
    try parms.put(a, "BitsPerComponent", Object.int(bpc));
    try parms.put(a, "Columns", Object.int(columns));
    return .{ .dict = parms };
}

/// Flate-compress `data` (rows of `row_bytes`) into the stream `dict` and add it to the document.
fn putCompressedStream(doc: *Document, tmp: Allocator, dict: *Dict, data: []const u8, row_bytes: usize, rows: usize, colors: usize, bpc: usize, columns: usize) !Ref {
    const a = doc.allocator();
    var payload = data;
    // PNG-style row filtering helps Flate a lot on continuous-tone images.
    const use_predictor = bpc >= 8 and rows > 1;
    if (use_predictor) payload = try pngFilter(tmp, data, row_bytes, rows, @max(1, colors * bpc / 8));
    const enc = try filters.flateEncode(tmp, payload, .default);
    try dict.put(a, "Filter", .{ .name = "FlateDecode" });
    if (use_predictor) try dict.put(a, "DecodeParms", try predictorParms(a, colors, bpc, columns));
    return doc.addStream(dict, try a.dupe(u8, enc));
}

/// Encode rows with PNG filters, choosing per row the filter with the
/// smallest sum of absolute (signed) residuals.
fn pngFilter(alloc: Allocator, data: []const u8, row_bytes: usize, rows: usize, bpp: usize) ![]u8 {
    const out = try alloc.alloc(u8, rows * (row_bytes + 1));
    const zero = try alloc.alloc(u8, row_bytes);
    defer alloc.free(zero);
    @memset(zero, 0);
    const cand = try alloc.alloc(u8, row_bytes * 5);
    defer alloc.free(cand);
    for (0..rows) |y| {
        const cur = data[y * row_bytes ..][0..row_bytes];
        const prev = if (y == 0) zero else data[(y - 1) * row_bytes ..][0..row_bytes];
        var best: usize = 0;
        var best_score: u64 = std.math.maxInt(u64);
        for (0..5) |f| {
            const c = cand[f * row_bytes ..][0..row_bytes];
            var score: u64 = 0;
            for (0..row_bytes) |i| {
                const left: u8 = if (i >= bpp) cur[i - bpp] else 0;
                const up = prev[i];
                const ul: u8 = if (i >= bpp) prev[i - bpp] else 0;
                const pred: u8 = switch (f) {
                    0 => 0,
                    1 => left,
                    2 => up,
                    3 => @intCast((@as(u16, left) + up) / 2),
                    else => paeth(left, up, ul),
                };
                const v = cur[i] -% pred;
                c[i] = v;
                const sv: i8 = @bitCast(v);
                score += @abs(sv);
            }
            if (score < best_score) {
                best_score = score;
                best = f;
            }
        }
        out[y * (row_bytes + 1)] = @intCast(best);
        @memcpy(out[y * (row_bytes + 1) + 1 ..][0..row_bytes], cand[best * row_bytes ..][0..row_bytes]);
    }
    return out;
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i16 = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Sample `x` of a packed row with `bits` bits per sample (1, 2, 4, 8).
fn getPacked(row: []const u8, x: usize, bits: u8) u8 {
    return switch (bits) {
        8 => row[x],
        1, 2, 4 => blk: {
            const bit = x * bits;
            const shift: u3 = @intCast(8 - bits - (bit % 8));
            const mask: u8 = @intCast((@as(u16, 1) << @intCast(bits)) - 1);
            break :blk (row[bit / 8] >> shift) & mask;
        },
        else => row[x * 2], // 16-bit: high byte
    };
}

fn setPacked(row: []u8, x: usize, bits: u8, v: u8) void {
    const bit = x * bits;
    const shift: u3 = @intCast(8 - bits - (bit % 8));
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bits)) - 1);
    row[bit / 8] = (row[bit / 8] & ~(mask << shift)) | ((v & mask) << shift);
}

/// Scale a sample of `depth` bits (already extracted) to 8 bits.
fn scaleTo8(v: u16, depth: u8) u8 {
    return switch (depth) {
        1 => if (v != 0) 255 else 0,
        2 => @intCast(v * 85),
        4 => @intCast(v * 17),
        8 => @intCast(v),
        else => @intCast(v >> 8),
    };
}

/// Pixel `x` of a decoded row as 8-bit RGBA (tRNS applied).
fn rgba8(p: PngInfo, row: []const u8, x: usize) [4]u8 {
    switch (p.color_type) {
        0 => {
            const raw: u16 = if (p.depth == 16) be16(row[x * 2 ..]) else getPacked(row, x, p.depth);
            const g = scaleTo8(raw, p.depth);
            var al: u8 = 255;
            if (p.trns) |t| if (t.len >= 2 and raw == be16(t)) {
                al = 0;
            };
            return .{ g, g, g, al };
        },
        2 => {
            var c: [3]u16 = undefined;
            for (0..3) |i| c[i] = if (p.depth == 16) be16(row[(x * 3 + i) * 2 ..]) else row[x * 3 + i];
            var al: u8 = 255;
            if (p.trns) |t| if (t.len >= 6 and c[0] == be16(t[0..]) and c[1] == be16(t[2..]) and c[2] == be16(t[4..])) {
                al = 0;
            };
            return .{ scaleTo8(c[0], p.depth), scaleTo8(c[1], p.depth), scaleTo8(c[2], p.depth), al };
        },
        3 => {
            const idx: usize = getPacked(row, x, p.depth);
            const n = p.palette.len / 3;
            if (idx >= n) return .{ 0, 0, 0, 255 };
            const al: u8 = if (p.trns) |t| (if (idx < t.len) t[idx] else 255) else 255;
            return .{ p.palette[idx * 3], p.palette[idx * 3 + 1], p.palette[idx * 3 + 2], al };
        },
        4 => {
            const bps: usize = p.depth / 8;
            const g = row[x * 2 * bps];
            return .{ g, g, g, row[(x * 2 + 1) * bps] };
        },
        else => {
            const bps: usize = p.depth / 8;
            return .{ row[x * 4 * bps], row[(x * 4 + 1) * bps], row[(x * 4 + 2) * bps], row[(x * 4 + 3) * bps] };
        },
    }
}

/// Adam7 passes: x0, y0, dx, dy.
const adam7 = [7][4]usize{
    .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 },
    .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 },
};

/// Inflate, unfilter and de-interlace. Returns packed rows of
/// `rowBytes(width)` bytes each, without filter bytes. Truncated or
/// corrupt data yields zero-filled pixels rather than an error.
pub fn decodePngPixels(alloc: Allocator, p: PngInfo) Error![]u8 {
    const w: usize = p.width;
    const h: usize = p.height;
    const row_bytes = p.rowBytes(w);
    const out = try alloc.alloc(u8, row_bytes * h);
    @memset(out, 0);
    // Only the filtered rows the image needs (parsePng checked that the
    // data can fill them): what inflates past them is never read.
    const inflated = try inflateUpTo(alloc, p.idat, pngDataSize(p));
    defer alloc.free(inflated);
    const bpp = @max(1, p.bitsPerPixel() / 8);

    if (!p.interlaced) {
        const prev = try alloc.alloc(u8, row_bytes);
        defer alloc.free(prev);
        @memset(prev, 0);
        for (0..h) |y| {
            const src_start = y * (row_bytes + 1);
            if (src_start >= inflated.len) break;
            const ftype = inflated[src_start];
            const src = inflated[src_start + 1 .. @min(src_start + 1 + row_bytes, inflated.len)];
            const dst = out[y * row_bytes ..][0..row_bytes];
            @memcpy(dst[0..src.len], src);
            filters.unfilterRow(ftype, dst, prev, bpp);
            @memcpy(prev, dst);
        }
        return out;
    }

    const bits = p.bitsPerPixel();
    const prev = try alloc.alloc(u8, row_bytes);
    defer alloc.free(prev);
    const cur = try alloc.alloc(u8, row_bytes);
    defer alloc.free(cur);
    var pos: usize = 0;
    for (adam7) |ps| {
        if (w <= ps[0] or h <= ps[1]) continue;
        const pw = (w - ps[0] + ps[2] - 1) / ps[2];
        const ph = (h - ps[1] + ps[3] - 1) / ps[3];
        const prow = p.rowBytes(pw);
        @memset(prev[0..prow], 0);
        for (0..ph) |py| {
            if (pos >= inflated.len) return out;
            const ftype = inflated[pos];
            const src = inflated[pos + 1 .. @min(pos + 1 + prow, inflated.len)];
            pos += 1 + prow;
            const row = cur[0..prow];
            @memset(row, 0);
            @memcpy(row[0..src.len], src);
            filters.unfilterRow(ftype, row, prev[0..prow], bpp);
            @memcpy(prev[0..prow], row);
            const y = ps[1] + py * ps[3];
            const dst = out[y * row_bytes ..][0..row_bytes];
            if (bits >= 8) {
                const bytes_pp = bits / 8;
                for (0..pw) |px| {
                    const x = ps[0] + px * ps[2];
                    @memcpy(dst[x * bytes_pp ..][0..bytes_pp], row[px * bytes_pp ..][0..bytes_pp]);
                }
            } else {
                const b: u8 = @intCast(bits);
                for (0..pw) |px| {
                    const x = ps[0] + px * ps[2];
                    setPacked(dst, x, b, getPacked(row, px, b));
                }
            }
        }
    }
    return out;
}

/// Bytes of filtered (and, interlaced, Adam7-ordered) rows a PNG's
/// image data inflates to.
fn pngDataSize(p: PngInfo) usize {
    const w: usize = p.width;
    const h: usize = p.height;
    if (!p.interlaced) return (p.rowBytes(w) + 1) * h;
    var n: usize = 0;
    for (adam7) |ps| {
        if (w <= ps[0] or h <= ps[1]) continue;
        const pw = (w - ps[0] + ps[2] - 1) / ps[2];
        const ph = (h - ps[1] + ps[3] - 1) / ps[3];
        n += (p.rowBytes(pw) + 1) * ph;
    }
    return n;
}

/// zlib data (or raw Deflate data, as flateDecode accepts) inflated to at
/// most `limit` bytes; whatever follows is ignored, so a few hundred
/// kilobytes of IDAT cannot inflate to gigabytes. Corrupt data keeps
/// what inflated before it; data that inflates to nothing is invalid.
fn inflateUpTo(alloc: Allocator, data: []const u8, limit: usize) Error![]u8 {
    for ([_]std.compress.flate.Container{ .zlib, .raw }) |container| {
        var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, @min(limit, @max(64, data.len *| 3)));
        errdefer aw.deinit();
        var in: std.Io.Reader = .fixed(data);
        var dec: std.compress.flate.Decompress = .init(&in, container, &.{});
        var ok = true;
        var left = limit;
        while (left > 0) {
            left -= dec.reader.stream(&aw.writer, .limited(left)) catch |err| switch (err) {
                error.EndOfStream => break,
                error.WriteFailed => return error.OutOfMemory,
                error.ReadFailed => {
                    ok = false;
                    break;
                },
            };
        }
        if (ok or aw.written().len > 0) return aw.toOwnedSlice();
        aw.deinit();
    }
    return error.InvalidImage;
}

// GIF, BMP, TIFF

fn embedDecoded(doc: *Document, bytes: []const u8, opts: EmbedOptions, format: Format) !EmbeddedImage {
    var tmp_state: std.heap.ArenaAllocator = .init(doc.gpa);
    defer tmp_state.deinit();
    const tmp = tmp_state.allocator();
    const dec = rasterdec.decode(tmp, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidImage => error.InvalidImage,
        error.UnsupportedImageFormat => error.UnsupportedImageFormat,
        error.ImageTooLarge => error.ImageTooLarge,
    };
    var img: EmbeddedImage = switch (dec.image) {
        .raster => |r| try embedRaster(doc, tmp, r, opts),
        .file => |f| switch (detectFormat(f)) {
            .png => try embedPng(doc, f, opts),
            .jpeg => try embedJpeg(doc, f),
            else => return error.InvalidImage,
        },
        .jpeg => |j| try embedJpegWith(doc, j.data, j.no_transform),
        .fax => |f| try embedFax(doc, f),
    };
    if (dec.dpi) |d| {
        // The container's resolution, unless an embedded PNG or JPEG has its own.
        if (dec.image != .file or (img.dpi_x == 72 and img.dpi_y == 72)) {
            img.dpi_x = sanitizeDpi(d[0]);
            img.dpi_y = sanitizeDpi(d[1]);
        }
    }
    img.format = format;
    return img;
}

fn embedFax(doc: *Document, f: rasterdec.Fax) !EmbeddedImage {
    const a = doc.allocator();
    const d = try Dict.create(a);
    try d.put(a, "Type", .{ .name = "XObject" });
    try d.put(a, "Subtype", .{ .name = "Image" });
    try d.put(a, "Width", Object.int(f.width));
    try d.put(a, "Height", Object.int(f.height));
    try d.put(a, "ColorSpace", .{ .name = "DeviceGray" });
    try d.put(a, "BitsPerComponent", Object.int(1));
    if (f.inverted) try d.put(a, "Decode", try Object.newArray(a, &.{ Object.int(1), Object.int(0) }));
    const parms = try Dict.create(a);
    try parms.put(a, "K", Object.int(f.k));
    try parms.put(a, "Columns", Object.int(f.width));
    try parms.put(a, "Rows", Object.int(f.height));
    if (f.byte_align) try parms.put(a, "EncodedByteAlign", .{ .boolean = true });
    try d.put(a, "Filter", .{ .name = "CCITTFaxDecode" });
    try d.put(a, "DecodeParms", .{ .dict = parms });
    const ref = try doc.addStream(d, try a.dupe(u8, f.data));
    return .{ .ref = ref, .width = f.width, .height = f.height };
}

/// RGB of a raster pixel (CMYK converted naively).
fn rasterRgb(r: *const rasterdec.Raster, row: []const u8, x: usize) [3]u8 {
    switch (r.space) {
        .gray => {
            const g = scaleTo8(rasterdec.getPacked(row, x, r.bits), r.bits);
            return .{ g, g, g };
        },
        .indexed => {
            const i: usize = rasterdec.getPacked(row, x, r.bits);
            if (i * 3 + 3 > r.palette.len) return .{ 0, 0, 0 };
            return r.palette[i * 3 ..][0..3].*;
        },
        .rgb => return row[x * 3 ..][0..3].*,
        .cmyk => {
            const p = row[x * 4 ..][0..4];
            var out: [3]u8 = undefined;
            for (0..3) |c| out[c] = 255 - @as(u8, @intCast(@min(255, @as(u16, p[c]) + p[3])));
            return out;
        },
    }
}

fn embedRaster(doc: *Document, tmp: Allocator, r: rasterdec.Raster, opts: EmbedOptions) !EmbeddedImage {
    const a = doc.allocator();
    const w: usize = r.width;
    const h: usize = r.height;
    const row_bytes = r.rowBytes();
    const dict = try Dict.create(a);
    try dict.put(a, "Type", .{ .name = "XObject" });
    try dict.put(a, "Subtype", .{ .name = "Image" });
    try dict.put(a, "Width", Object.int(w));
    try dict.put(a, "Height", Object.int(h));
    const result: EmbeddedImage = .{ .ref = undefined, .width = r.width, .height = r.height };

    // Alpha: an /SMask, a colour key, dropped, or composited.
    var alpha: ?[]const u8 = null;
    if (r.alpha) |al| {
        if (!allOpaque(al)) alpha = al;
    }
    const keyed = r.key != null and r.space == .indexed and alpha == null;
    if (opts.alpha_off) {
        alpha = null;
    } else if (opts.background) |bg| if (alpha != null or keyed) {
        const out = try tmp.alloc(u8, w * h * 3);
        for (0..h) |y| {
            const row = r.data[y * row_bytes ..][0..row_bytes];
            for (0..w) |x| {
                const px = rasterRgb(&r, row, x);
                const al: u32 = if (alpha) |am| am[y * w + x] else if (rasterdec.getPacked(row, x, r.bits) == r.key.?) 0 else 255;
                for (0..3) |c| {
                    const v: u32 = (@as(u32, px[c]) * al + @as(u32, bg[c]) * (255 - al) + 127) / 255;
                    out[(y * w + x) * 3 + c] = @intCast(v);
                }
            }
        }
        try dict.put(a, "ColorSpace", .{ .name = "DeviceRGB" });
        try dict.put(a, "BitsPerComponent", Object.int(8));
        var res = result;
        res.ref = try putCompressedStream(doc, tmp, dict, out, w * 3, h, 3, 8, w);
        return res;
    };

    switch (r.space) {
        .gray => try dict.put(a, "ColorSpace", .{ .name = "DeviceGray" }),
        .rgb => try dict.put(a, "ColorSpace", .{ .name = "DeviceRGB" }),
        .cmyk => try dict.put(a, "ColorSpace", .{ .name = "DeviceCMYK" }),
        .indexed => {
            const entries: usize = @max(1, @min(r.palette.len / 3, 256));
            const pal = try a.alloc(u8, entries * 3);
            @memset(pal, 0);
            @memcpy(pal[0..@min(pal.len, r.palette.len)], r.palette[0..@min(pal.len, r.palette.len)]);
            try dict.put(a, "ColorSpace", try Object.newArray(a, &.{
                .{ .name = "Indexed" },
                .{ .name = "DeviceRGB" },
                Object.int(entries - 1),
                .{ .string = .{ .bytes = pal, .hex = true } },
            }));
        },
    }
    try dict.put(a, "BitsPerComponent", Object.int(r.bits));
    if (keyed and !opts.alpha_off) {
        try dict.put(a, "Mask", try Object.newArray(a, &.{ Object.int(r.key.?), Object.int(r.key.?) }));
    }
    if (alpha) |al| {
        const sm = try Dict.create(a);
        try sm.put(a, "Type", .{ .name = "XObject" });
        try sm.put(a, "Subtype", .{ .name = "Image" });
        try sm.put(a, "Width", Object.int(w));
        try sm.put(a, "Height", Object.int(h));
        try sm.put(a, "ColorSpace", .{ .name = "DeviceGray" });
        try sm.put(a, "BitsPerComponent", Object.int(8));
        const sm_ref = try putCompressedStream(doc, tmp, sm, al, w, h, 1, 8, w);
        try dict.put(a, "SMask", .{ .ref = sm_ref });
        requireVersion(doc, 4);
    }
    var res = result;
    if (r.space == .indexed) {
        // Palette indexes: PNG predictors only get in Flate's way.
        try dict.put(a, "Filter", .{ .name = "FlateDecode" });
        res.ref = try doc.addStream(dict, try a.dupe(u8, try filters.flateEncode(tmp, r.data, .default)));
    } else {
        res.ref = try putCompressedStream(doc, tmp, dict, r.data, row_bytes, h, r.channels(), r.bits, w);
    }
    return res;
}

const testing = std.testing;

fn testChunk(out: *std.ArrayList(u8), alloc: Allocator, typ: []const u8, body: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(body.len), .big);
    try out.appendSlice(alloc, &len);
    try out.appendSlice(alloc, typ);
    try out.appendSlice(alloc, body);
    var crc = std.hash.Crc32.init();
    crc.update(typ);
    crc.update(body);
    var c: [4]u8 = undefined;
    std.mem.writeInt(u32, &c, crc.final(), .big);
    try out.appendSlice(alloc, &c);
}

/// Build a small PNG (filter type 0 on every row) for tests.
fn testPng(alloc: Allocator, w: u32, h: u32, depth: u8, ct: u8, rows: []const u8, extra: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, png_signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8] = depth;
    ihdr[9] = ct;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try testChunk(&out, alloc, "IHDR", &ihdr);
    var i: usize = 0;
    while (i + 1 < extra.len) : (i += 2) try testChunk(&out, alloc, extra[i], extra[i + 1]);
    const z = try filters.flateEncode(alloc, rows, .default);
    defer alloc.free(z);
    try testChunk(&out, alloc, "IDAT", z);
    try testChunk(&out, alloc, "IEND", "");
    return out.toOwnedSlice(alloc);
}

test {
    // The GIF, BMP and TIFF decoder's own tests.
    _ = rasterdec;
}

test "png rgba -> smask, alpha_off drops it, background composites" {
    const gpa = testing.allocator;
    // 2x1 RGBA: opaque red, transparent green.
    const rows = [_]u8{ 0, 255, 0, 0, 255, 0, 255, 0, 0 };
    const png = try testPng(gpa, 2, 1, 8, 6, &rows, &.{});
    defer gpa.free(png);

    {
        const doc = try imagesToPdf(gpa, &.{png}, .{});
        defer doc.deinit();
        const page = try doc.pageDict(0);
        const mb = try doc.pageMediaBox(page);
        try testing.expectEqual(@as(f64, 2), mb[2]);
        try testing.expectEqual(@as(f64, 1), mb[3]);
        const res = (try doc.getDict(page, "Resources")).?;
        const xo = (try doc.getDict(res, "XObject")).?;
        const im = (try doc.getStream(xo, "Im0")).?;
        try testing.expect(im.dict.get("SMask") != null);
        const color = try doc.decodeStream(im);
        try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 255, 0 }, color);
        const sm = (try doc.getStream(im.dict, "SMask")).?;
        try testing.expectEqualSlices(u8, &.{ 255, 0 }, try doc.decodeStream(sm));
    }
    {
        const doc = try imagesToPdf(gpa, &.{png}, .{ .alpha_off = true });
        defer doc.deinit();
        const page = try doc.pageDict(0);
        const res = (try doc.getDict(page, "Resources")).?;
        const im = (try doc.getStream((try doc.getDict(res, "XObject")).?, "Im0")).?;
        try testing.expect(im.dict.get("SMask") == null);
        try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 255, 0 }, try doc.decodeStream(im));
    }
    {
        const doc = try imagesToPdf(gpa, &.{png}, .{ .background = .{ 255, 255, 255 } });
        defer doc.deinit();
        const page = try doc.pageDict(0);
        const res = (try doc.getDict(page, "Resources")).?;
        const im = (try doc.getStream((try doc.getDict(res, "XObject")).?, "Im0")).?;
        try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 255, 255 }, try doc.decodeStream(im));
    }
}

test "png fast path keeps IDAT, palette with tRNS uses color key" {
    const gpa = testing.allocator;
    // 4x2 palette, 2 bits per pixel.
    const rows = [_]u8{ 0, 0b00011011, 0, 0b11100100 };
    const plte = [_]u8{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255 };
    const trns = [_]u8{ 255, 0 };
    const png = try testPng(gpa, 4, 2, 2, 3, &rows, &.{ "PLTE", &plte, "tRNS", &trns });
    defer gpa.free(png);
    const doc = try Document.create(gpa);
    defer doc.deinit();
    const img = try embedImage(doc, png, .{});
    const s = (try doc.get(img.ref)).asStream().?;
    try testing.expect(s.dict.get("DecodeParms") != null);
    const mask = s.dict.get("Mask").?.asArray().?;
    try testing.expectEqual(@as(i64, 1), mask.items[0].asInt().?);
    try testing.expectEqual(@as(i64, 1), mask.items[1].asInt().?);
    const data = try doc.decodeStream(s);
    try testing.expectEqualSlices(u8, &.{ 0b00011011, 0b11100100 }, data);
}

test "png with dimensions the data cannot fill is rejected" {
    const gpa = testing.allocator;
    const rows = [_]u8{ 0, 1, 2, 3, 4 };
    // 4x1 gray claims to be 4 x 16M: 64 MiB from a few bytes of IDAT.
    const lie = try testPng(gpa, 4, 1 << 24, 8, 0, &rows, &.{});
    defer gpa.free(lie);
    const doc = try Document.create(gpa);
    defer doc.deinit();
    try testing.expectError(error.InvalidImage, embedImage(doc, lie, .{}));
    const huge = try testPng(gpa, 1 << 15, 1 << 14, 1, 0, &rows, &.{});
    defer gpa.free(huge);
    try testing.expectError(error.ImageTooLarge, embedImage(doc, huge, .{}));
    // A legitimately compressible image (all zero) still passes.
    const zeros = try gpa.alloc(u8, (1 + 1024) * 1024);
    defer gpa.free(zeros);
    @memset(zeros, 0);
    const flat = try testPng(gpa, 1024, 1024, 8, 0, zeros, &.{});
    defer gpa.free(flat);
    _ = try embedImage(doc, flat, .{});
}

test "png image data inflates only as far as the image needs" {
    const gpa = testing.allocator;
    // A 1x1 RGBA image whose IDAT inflates to 4 MiB: its row, then zeros.
    // Inflating all of it (as a 600 KB file could, to 900 MB) fails with
    // allocations over 1 MiB refused.
    const rows = try gpa.alloc(u8, 4 << 20);
    defer gpa.free(rows);
    @memset(rows, 0);
    @memcpy(rows[0..5], &[_]u8{ 0, 10, 20, 30, 128 });
    const png = try testPng(gpa, 1, 1, 8, 6, rows, &.{});
    defer gpa.free(png);
    var refuse: rasterdec.TestRefuseBig = .{ .child = gpa, .max = 1 << 20 };
    const a = refuse.allocator();
    const p = try parsePng(a, png);
    const px = try decodePngPixels(a, p);
    defer a.free(px);
    try testing.expectEqualSlices(u8, &.{ 10, 20, 30, 128 }, px);
    // Interlaced: the passes of a 3x2 RGBA image (one-pixel rows in
    // passes 1, 4 and 6, a 3-pixel row in pass 7) and nothing more.
    try testing.expectEqual(@as(usize, 5 + 5 + 5 + 13), pngDataSize(.{ .width = 3, .height = 2, .depth = 8, .color_type = 6, .interlaced = true }));
}

test "png adam7 1-bit gray" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // 3x3 checkerboard, interlaced, 1 bit gray. Passes present for 3x3:
    // p1 (0,0) 1x1; p4 (2,0) 1x1; p5 (0,2) 2x1; p6 (1,0) 1x2; p7 (0,1) 3x1.
    // pixel(x,y) = (x+y)%2
    const px = struct {
        fn f(x: usize, y: usize) u8 {
            return @intCast((x + y) % 2);
        }
    }.f;
    var stream: std.ArrayList(u8) = .empty;
    try stream.appendSlice(a, &.{ 0, px(0, 0) << 7 }); // pass 1
    try stream.appendSlice(a, &.{ 0, px(2, 0) << 7 }); // pass 4
    try stream.appendSlice(a, &.{ 0, (px(0, 2) << 7) | (px(2, 2) << 6) }); // pass 5
    try stream.appendSlice(a, &.{ 0, px(1, 0) << 7, 0, px(1, 2) << 7 }); // pass 6
    try stream.appendSlice(a, &.{ 0, (px(0, 1) << 7) | (px(1, 1) << 6) | (px(2, 1) << 5) }); // pass 7
    const p: PngInfo = .{
        .width = 3,
        .height = 3,
        .depth = 1,
        .color_type = 0,
        .interlaced = true,
        .idat = try filters.flateEncode(a, stream.items, .default),
    };
    const out = try decodePngPixels(a, p);
    try testing.expectEqualSlices(u8, &.{ 0b01000000, 0b10100000, 0b01000000 }, out);
}

test "jpeg header parsing" {
    // SOI, APP0 JFIF 300 dpi, APP14 Adobe, SOF0 2x3 CMYK, EOI.
    const jpg = [_]u8{
        0xFF, 0xD8,
        0xFF, 0xE0,
        0x00, 0x10,
        'J',  'F',
        'I',  'F',
        0,    1,
        1,    1,
        0x01, 0x2C,
        0x01, 0x2C,
        0,    0,
        0xFF, 0xEE,
        0x00, 0x0E,
        'A',  'd',
        'o',  'b',
        'e',  0,
        100,  0,
        0,    0,
        0,    2,
        0xFF, 0xC0,
        0x00, 0x14,
        8,    0,
        3,    0,
        2,    4,
        1,    0x11,
        0,    2,
        0x11, 0,
        3,    0x11,
        0,    4,
        0x11, 0,
        0xFF, 0xD9,
    };
    const info = try parseJpeg(&jpg);
    try testing.expectEqual(@as(u32, 2), info.width);
    try testing.expectEqual(@as(u32, 3), info.height);
    try testing.expectEqual(@as(u8, 4), info.components);
    try testing.expect(info.adobe);
    try testing.expectEqual(@as(f64, 300), info.dpi_x);

    const gpa = testing.allocator;
    const doc = try imagesToPdf(gpa, &.{&jpg}, .{ .page_size = .{ 100, 100 }, .margin = 10 });
    defer doc.deinit();
    const page = try doc.pageDict(0);
    const content = try doc.pageContents(page);
    // 2x3 px at 300 dpi = 0.48 x 0.72 pt, fit into 80x80 -> 53.333 x 80
    try testing.expect(std.mem.startsWith(u8, content, "q 53.333333 0 0 80 23.333333 10 cm"));
}

fn readRasterFixture(name: []const u8) ![]u8 {
    var dir = std.Io.Dir.cwd().openDir(testing.io, "tests/fixtures/images/raster", .{}) catch return error.SkipZigTest;
    defer dir.close(testing.io);
    return dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
}

test "gif, bmp and tiff are detected" {
    try testing.expectEqual(Format.gif, detectFormat("GIF89a\x01\x00\x01\x00"));
    try testing.expectEqual(Format.bmp, detectFormat("BM\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"));
    try testing.expectEqual(Format.tiff, detectFormat("II*\x00\x08\x00\x00\x00"));
    try testing.expectEqual(Format.tiff, detectFormat("MM\x00+\x00\x08\x00\x00"));
    try testing.expectEqual(Format.unknown, detectFormat("GIF90a\x01\x00"));
}

test "gif transparent entry: colour key, dropped, or composited" {
    const gpa = testing.allocator;
    const gif = try readRasterFixture("g89_trans.gif");
    defer gpa.free(gif);
    {
        const doc = try Document.create(gpa);
        defer doc.deinit();
        const img = try embedImage(doc, gif, .{});
        try testing.expectEqual(Format.gif, img.format);
        try testing.expectEqual(@as(u32, 13), img.width);
        const s = (try doc.get(img.ref)).asStream().?;
        const cs = s.dict.get("ColorSpace").?.asArray().?;
        try testing.expectEqualStrings("Indexed", cs.items[0].asName().?);
        try testing.expectEqual(@as(i64, 15), cs.items[2].asInt().?);
        try testing.expectEqual(@as(i64, 4), s.dict.get("BitsPerComponent").?.asInt().?);
        const mask = s.dict.get("Mask").?.asArray().?;
        try testing.expectEqual(@as(i64, 2), mask.items[0].asInt().?);
        // Row 0 is indexes 0, 1, 2, ... packed two to a byte.
        const data = try doc.decodeStream(s);
        try testing.expectEqual(@as(usize, 7 * 19), data.len);
        try testing.expectEqual(@as(u8, 0x01), data[0]);
    }
    {
        const doc = try Document.create(gpa);
        defer doc.deinit();
        const s = (try doc.get((try embedImage(doc, gif, .{ .alpha_off = true })).ref)).asStream().?;
        try testing.expect(s.dict.get("Mask") == null);
    }
    {
        const doc = try Document.create(gpa);
        defer doc.deinit();
        const s = (try doc.get((try embedImage(doc, gif, .{ .background = .{ 1, 2, 3 } })).ref)).asStream().?;
        try testing.expectEqualStrings("DeviceRGB", s.dict.get("ColorSpace").?.asName().?);
        const data = try doc.decodeStream(s);
        // Pixel 2 of row 0 is the transparent entry: the background.
        try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, data[6..9]);
        try testing.expectEqualSlices(u8, &.{ 0, 255, 0 }, data[0..3]);
    }
}

test "bmp alpha becomes an smask; resolution and bilevel palettes" {
    const gpa = testing.allocator;
    const bmp = try readRasterFixture("b32_alpha.bmp");
    defer gpa.free(bmp);
    {
        const doc = try Document.create(gpa);
        defer doc.deinit();
        const s = (try doc.get((try embedImage(doc, bmp, .{})).ref)).asStream().?;
        try testing.expectEqualStrings("DeviceRGB", s.dict.get("ColorSpace").?.asName().?);
        const sm = (try doc.getStream(s.dict, "SMask")).?;
        const alpha = try doc.decodeStream(sm);
        try testing.expectEqual(@as(usize, 13 * 7), alpha.len);
        try testing.expectEqual(@as(u8, 20), alpha[1]);
    }
    {
        const doc = try Document.create(gpa);
        defer doc.deinit();
        const s = (try doc.get((try embedImage(doc, bmp, .{ .background = .{ 255, 255, 255 } })).ref)).asStream().?;
        try testing.expect(s.dict.get("SMask") == null);
        const data = try doc.decodeStream(s);
        // Pixel 0 has alpha 0: white.
        try testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, data[0..3]);
    }
    const b24 = try readRasterFixture("b24_topdown.bmp");
    defer gpa.free(b24);
    const b1 = try readRasterFixture("b1.bmp");
    defer gpa.free(b1);
    const doc = try Document.create(gpa);
    defer doc.deinit();
    const img = try embedImage(doc, b24, .{});
    try testing.expectApproxEqAbs(@as(f64, 300), img.dpi_x, 0.1);
    const one = try embedImage(doc, b1, .{});
    const s = (try doc.get(one.ref)).asStream().?;
    try testing.expectEqual(@as(i64, 1), s.dict.get("BitsPerComponent").?.asInt().?);
    try testing.expectEqual(@as(usize, 2 * 7), (try doc.decodeStream(s)).len);
}

test "tiff: one CCITT or JPEG strip is passed through" {
    const gpa = testing.allocator;
    const g4 = try readRasterFixture("t_g4.tif");
    defer gpa.free(g4);
    const g3 = try readRasterFixture("t_g3_fill2.tif");
    defer gpa.free(g3);
    const jp = try readRasterFixture("t_jpeg.tif");
    defer gpa.free(jp);
    const doc = try Document.create(gpa);
    defer doc.deinit();
    {
        const img = try embedImage(doc, g4, .{});
        try testing.expectEqual(@as(f64, 150), img.dpi_x);
        const s = (try doc.get(img.ref)).asStream().?;
        try testing.expectEqualStrings("CCITTFaxDecode", s.dict.get("Filter").?.asName().?);
        const parms = s.dict.get("DecodeParms").?.asDict().?;
        try testing.expectEqual(@as(i64, -1), parms.get("K").?.asInt().?);
        try testing.expectEqual(@as(i64, 203), parms.get("Columns").?.asInt().?);
        try testing.expect(s.dict.get("Decode") == null);
    }
    {
        const s = (try doc.get((try embedImage(doc, g3, .{})).ref)).asStream().?;
        const parms = s.dict.get("DecodeParms").?.asDict().?;
        try testing.expectEqual(@as(i64, 0), parms.get("K").?.asInt().?);
        // Fill bits before EOLs are not EncodedByteAlign data.
        try testing.expect(parms.get("EncodedByteAlign") == null);
        // BlackIsZero: the coded black runs are white.
        try testing.expect(s.dict.get("Decode") != null);
    }
    {
        const s = (try doc.get((try embedImage(doc, jp, .{})).ref)).asStream().?;
        try testing.expectEqualStrings("DCTDecode", s.dict.get("Filter").?.asName().?);
        try testing.expectEqual(@as(i64, 33), s.dict.get("Width").?.asInt().?);
        try testing.expect(s.dict.get("DecodeParms") == null);
    }
    {
        // RGB, not YCbCr: /ColorTransform 0 and an Adobe marker.
        const rgb = try readRasterFixture("t_jpeg_rgb.tif");
        defer gpa.free(rgb);
        const s = (try doc.get((try embedImage(doc, rgb, .{})).ref)).asStream().?;
        const parms = s.dict.get("DecodeParms").?.asDict().?;
        try testing.expectEqual(@as(i64, 0), parms.get("ColorTransform").?.asInt().?);
        try testing.expect(std.mem.startsWith(u8, s.data, "\xFF\xD8\xFF\xEE\x00\x0EAdobe"));
    }
}
