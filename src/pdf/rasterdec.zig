//! GIF, BMP and TIFF decoders for image.zig: each file becomes a raster
//! (packed gray or palette samples, or 8-bit RGB or CMYK, with an alpha
//! plane or a transparent palette entry), or data image.zig embeds
//! without decoding: the PNG or JPEG inside a BMP, a TIFF's single JPEG
//! strip (DCTDecode) or single CCITT strip (CCITTFaxDecode).
//!
//! GIF: GIF87a and GIF89a, the first frame placed on the logical screen
//! (outside it: the transparent colour, or else the background colour),
//! global and local colour tables, interlacing, the graphic control
//! extension's transparent index. Truncated LZW data keeps what decodes.
//!
//! BMP: the core (OS/2 1.x), OS/2 2.x, INFO, V2-V5 headers; 1, 2, 4, 8,
//! 16, 24 and 32 bits; BI_RGB, BI_RLE8, BI_RLE4, BI_BITFIELDS and
//! BI_ALPHABITFIELDS; bottom-up and top-down rows; BI_JPEG and BI_PNG
//! hand their payload over. A 32-bit image has alpha when its masks give
//! one (BI_BITFIELDS, or the V4/V5 header's alpha mask), unless every
//! alpha value is 0 (written by programs that leave the byte unused).
//!
//! TIFF: classic and BigTIFF, either byte order, the first image; strips
//! and tiles, planar configuration 1 and 2; compression none, CCITT
//! modified Huffman, Group 3 (1D and 2D) and Group 4, LZW (and the old
//! LSB-first variant), JPEG (new style, with JPEGTables), Deflate and
//! PackBits; the horizontal predictor; WhiteIsZero, BlackIsZero, RGB,
//! palette, CMYK (Separated) and YCbCr (JPEG, or uncompressed with any
//! subsampling); 1, 2, 4, 8 and 16 bits per sample; associated and
//! unassociated alpha; FillOrder 2; Orientation; the resolution.
//!
//! Files are untrusted: sizes are bounded by `max_pixels`, decompressed
//! data by the size the image needs and by what its compression can
//! expand to, every read is bounds checked, and every loop consumes input
//! or ends. Malformed files give error.InvalidImage, real but unsupported
//! variants error.UnsupportedImageFormat.
const std = @import("std");
const Allocator = std.mem.Allocator;
const filters = @import("filters.zig");
const ccitt = @import("render/ccitt.zig");
const jpeg = @import("render/jpeg.zig");

pub const Error = error{ InvalidImage, UnsupportedImageFormat, ImageTooLarge, OutOfMemory };

/// Largest image accepted, in pixels (as image.max_pixels).
pub const max_pixels: u64 = 1 << 28;

pub const Space = enum { gray, rgb, cmyk, indexed };

pub const Raster = struct {
    width: u32,
    height: u32,
    space: Space,
    /// Bits per sample: 1, 2, 4 or 8 for gray and indexed, 8 otherwise.
    bits: u8 = 8,
    /// Rows of rowBytes() bytes, top row first; samples packed most
    /// significant bits first. Gray 0 is black.
    data: []u8,
    /// Indexed: RGB triples, at most 1 << bits of them.
    palette: []const u8 = &.{},
    /// Alpha per pixel (width x height, 255 opaque); null when opaque.
    alpha: ?[]u8 = null,
    /// Indexed: the palette entry that is transparent (GIF).
    key: ?u8 = null,

    pub fn channels(r: *const Raster) usize {
        return switch (r.space) {
            .gray, .indexed => 1,
            .rgb => 3,
            .cmyk => 4,
        };
    }

    pub fn rowBytes(r: *const Raster) usize {
        return (@as(usize, r.width) * r.channels() * r.bits + 7) / 8;
    }
};

/// A TIFF's single JPEG strip, tables merged in: a complete JPEG file.
pub const Jpeg = struct {
    data: []const u8,
    /// RGB samples stored without the YCbCr transform (/ColorTransform 0).
    no_transform: bool = false,
};

/// A TIFF's single CCITT strip, as /CCITTFaxDecode parameters.
pub const Fax = struct {
    data: []const u8,
    width: u32,
    height: u32,
    k: i32,
    byte_align: bool,
    /// The decoded 1 bits (black runs) are white (BlackIsZero).
    inverted: bool,
};

pub const Image = union(enum) {
    raster: Raster,
    /// A PNG or JPEG file (inside a BMP).
    file: []const u8,
    jpeg: Jpeg,
    fax: Fax,
};

pub const Decoded = struct {
    image: Image,
    /// Resolution from the file; null when it has none.
    dpi: ?[2]f64 = null,
};

pub const Format = enum { gif, bmp, tiff };

pub fn detect(b: []const u8) ?Format {
    if (b.len >= 6 and (std.mem.eql(u8, b[0..6], "GIF87a") or std.mem.eql(u8, b[0..6], "GIF89a"))) return .gif;
    if (b.len >= 18 and b[0] == 'B' and b[1] == 'M') return .bmp;
    if (b.len >= 8 and ((b[0] == 'I' and b[1] == 'I' and (b[2] == 42 or b[2] == 43) and b[3] == 0) or
        (b[0] == 'M' and b[1] == 'M' and b[2] == 0 and (b[3] == 42 or b[3] == 43)))) return .tiff;
    return null;
}

/// Decode a GIF, BMP or TIFF file. Memory comes from `a` (an arena: the
/// caller frees it all at once).
pub fn decode(a: Allocator, b: []const u8) Error!Decoded {
    return switch (detect(b) orelse return error.UnsupportedImageFormat) {
        .gif => decodeGif(a, b),
        .bmp => decodeBmp(a, b),
        .tiff => decodeTiff(a, b),
    };
}

fn le16(b: []const u8, off: usize) ?u16 {
    if (off > b.len or b.len - off < 2) return null;
    return std.mem.readInt(u16, b[off..][0..2], .little);
}

fn le32(b: []const u8, off: usize) ?u32 {
    if (off > b.len or b.len - off < 4) return null;
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

fn checkSize(w: u64, h: u64) Error!void {
    if (w == 0 or h == 0) return error.InvalidImage;
    if (w > 1 << 24 or h > 1 << 24 or w * h > max_pixels) return error.ImageTooLarge;
}

fn bitsFor(entries: usize) u8 {
    if (entries <= 2) return 1;
    if (entries <= 4) return 2;
    if (entries <= 16) return 4;
    return 8;
}

pub fn getPacked(row: []const u8, x: usize, bits: u8) u8 {
    return switch (bits) {
        8 => row[x],
        1, 2, 4 => blk: {
            const bit = x * bits;
            const shift: u3 = @intCast(8 - bits - (bit % 8));
            const mask: u8 = @intCast((@as(u16, 1) << @intCast(bits)) - 1);
            break :blk (row[bit / 8] >> shift) & mask;
        },
        else => unreachable,
    };
}

pub fn setPacked(row: []u8, x: usize, bits: u8, v: u8) void {
    if (bits == 8) {
        row[x] = v;
        return;
    }
    const bit = x * bits;
    const shift: u3 = @intCast(8 - bits - (bit % 8));
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bits)) - 1);
    row[bit / 8] = (row[bit / 8] & ~(mask << shift)) | ((v & mask) << shift);
}

/// A sample of `bits` bits (1 to 16) scaled to 8 bits.
fn scale8(v: u32, bits: u8) u8 {
    return switch (bits) {
        1 => if (v != 0) 255 else 0,
        2 => @intCast(v * 85),
        4 => @intCast(v * 17),
        8 => @intCast(v),
        16 => @intCast(v >> 8),
        else => @intCast((v * 255 + ((@as(u32, 1) << @intCast(bits - 1)))) / ((@as(u32, 1) << @intCast(bits)) - 1)),
    };
}

/// Pack 8-bit indexes into `bits`-bit samples (rows of width pixels).
fn packIndexes(a: Allocator, idx: []const u8, w: usize, h: usize, bits: u8) Error![]u8 {
    if (bits == 8) return @constCast(idx);
    const row = (w * bits + 7) / 8;
    const out = try a.alloc(u8, row * h);
    @memset(out, 0);
    for (0..h) |y| {
        const dst = out[y * row ..][0..row];
        for (0..w) |x| setPacked(dst, x, bits, idx[y * w + x]);
    }
    return out;
}

// LZW (GIF and TIFF)

const LzwOptions = struct {
    /// Literal code size: 8 for TIFF, the GIF's minimum code size.
    min_bits: u4,
    /// GIF and old-style TIFF pack codes least significant bit first.
    lsb_first: bool,
    /// TIFF widens codes one code early.
    early_change: bool,
};

/// Decode LZW codes into `out`; returns the bytes written. Stops at the
/// end code, at the end of the data, at a corrupt code, or when `out` is full.
fn lzwDecode(data: []const u8, out: []u8, opts: LzwOptions) usize {
    const clear: u16 = @as(u16, 1) << opts.min_bits;
    const eoi: u16 = clear + 1;
    const State = struct {
        prefix: [4096]u16,
        suffix: [4096]u8,
        len: [4096]u16,
    };
    var st: State = undefined;
    for (0..clear) |i| {
        st.prefix[i] = 0xFFFF;
        st.suffix[i] = @truncate(i);
        st.len[i] = 1;
    }
    var next: u16 = clear + 2;
    const base_width: u5 = @as(u5, opts.min_bits) + 1;
    var width: u5 = base_width;
    var prev: ?u16 = null;
    var bitbuf: u64 = 0;
    var nbits: u7 = 0;
    var pos: usize = 0;
    var o: usize = 0;
    while (o < out.len) {
        while (nbits < width) {
            if (pos >= data.len) return o;
            if (opts.lsb_first) {
                bitbuf |= @as(u64, data[pos]) << @intCast(nbits);
            } else {
                bitbuf = (bitbuf << 8) | data[pos];
            }
            pos += 1;
            nbits += 8;
        }
        const mask: u64 = (@as(u64, 1) << width) - 1;
        var code: u16 = undefined;
        if (opts.lsb_first) {
            code = @intCast(bitbuf & mask);
            bitbuf >>= width;
        } else {
            code = @intCast((bitbuf >> @intCast(nbits - width)) & mask);
        }
        nbits -= width;
        if (code == clear) {
            next = clear + 2;
            width = base_width;
            prev = null;
            continue;
        }
        if (code == eoi) return o;
        var first: u8 = undefined;
        if (code < next and code != clear and code != eoi) {
            // Write the string of `code` (back to front), clipped to `out`.
            const n = st.len[code];
            var c = code;
            var j: usize = n;
            while (j > 0) {
                j -= 1;
                if (o + j < out.len) out[o + j] = st.suffix[c];
                if (j == 0) first = st.suffix[c];
                c = st.prefix[c];
            }
            o += @min(n, out.len - o);
            if (prev) |p| if (next < 4096) {
                st.prefix[next] = p;
                st.suffix[next] = first;
                st.len[next] = st.len[p] + 1;
                next += 1;
            };
        } else if (code == next and prev != null and next < 4096) {
            // The code being defined: the previous string and its first byte.
            const p = prev.?;
            const n = st.len[p];
            var c = p;
            var j: usize = n;
            while (j > 0) {
                j -= 1;
                if (o + j < out.len) out[o + j] = st.suffix[c];
                if (j == 0) first = st.suffix[c];
                c = st.prefix[c];
            }
            if (o + n < out.len) out[o + n] = first;
            o += @min(@as(usize, n) + 1, out.len - o);
            st.prefix[next] = p;
            st.suffix[next] = first;
            st.len[next] = n + 1;
            next += 1;
        } else return o;
        prev = code;
        const threshold: u16 = if (opts.early_change) 1 else 0;
        if (width < 12 and next + threshold >= (@as(u16, 1) << @intCast(width))) width += 1;
    }
    return o;
}

// GIF

fn skipSubBlocks(b: []const u8, start: usize) usize {
    var pos = start;
    while (pos < b.len) {
        const n = b[pos];
        pos += 1;
        if (n == 0) return pos;
        pos +|= n;
    }
    return b.len;
}

/// Pixels of a GIF's logical screen that its first frame may leave
/// uncovered (16 MiB of indexes).
const max_gif_margin: u64 = 1 << 24;

fn decodeGif(a: Allocator, b: []const u8) Error!Decoded {
    if (b.len < 13) return error.InvalidImage;
    var sw: u32 = le16(b, 6).?;
    var sh: u32 = le16(b, 8).?;
    const flags = b[10];
    const bg = b[11];
    var pos: usize = 13;
    var global: []const u8 = &.{};
    if (flags & 0x80 != 0) {
        const n = 3 * (@as(usize, 2) << @intCast(flags & 7));
        global = b[pos..@min(pos + n, b.len)];
        global = global[0 .. global.len - global.len % 3];
        pos += n;
    }
    var transparent: ?u8 = null;
    while (pos < b.len) {
        switch (b[pos]) {
            0x21 => {
                if (pos + 2 > b.len) break;
                const label = b[pos + 1];
                pos += 2;
                if (label == 0xF9 and pos + 5 <= b.len and b[pos] >= 4) {
                    transparent = if (b[pos + 1] & 1 != 0) b[pos + 4] else null;
                }
                pos = skipSubBlocks(b, pos);
            },
            0x2C => {
                if (pos + 10 > b.len) return error.InvalidImage;
                const fx: u32 = le16(b, pos + 1).?;
                const fy: u32 = le16(b, pos + 3).?;
                const fw: u32 = le16(b, pos + 5).?;
                const fh: u32 = le16(b, pos + 7).?;
                const fflags = b[pos + 9];
                pos += 10;
                var table = global;
                if (fflags & 0x80 != 0) {
                    const n = 3 * (@as(usize, 2) << @intCast(fflags & 7));
                    table = b[@min(pos, b.len)..@min(pos + n, b.len)];
                    table = table[0 .. table.len - table.len % 3];
                    pos += n;
                }
                if (pos >= b.len) return error.InvalidImage;
                const min_bits = b[pos];
                pos += 1;
                if (min_bits < 1 or min_bits > 11) return error.InvalidImage;
                if (fw == 0 or fh == 0) return error.InvalidImage;
                if (sw == 0 or sh == 0) {
                    sw = fx + fw;
                    sh = fy + fh;
                }
                try checkSize(sw, sh);
                // An LZW code of at least 3 bits gives at most ~4096 pixels:
                // a screen far larger than the data could fill is bogus.
                if (@as(u64, sw) * sh > @as(u64, b.len) * 11000 + (1 << 20)) return error.InvalidImage;
                // The LZW data, sub-blocks joined.
                var lzw: std.ArrayList(u8) = .empty;
                try lzw.ensureTotalCapacity(a, @min(b.len - pos, 1 << 26));
                while (pos < b.len) {
                    const n = b[pos];
                    pos += 1;
                    if (n == 0) break;
                    const end = @min(pos + n, b.len);
                    try lzw.appendSlice(a, b[pos..end]);
                    pos = end;
                }
                const npix = @as(usize, fw) * fh;
                if (npix > max_pixels) return error.ImageTooLarge;
                if (npix > b.len * 11000 + (1 << 20)) return error.InvalidImage;
                // The screen around the frame is one colour, which takes no
                // data: a screen far larger than the frame is cut down to it.
                var at: [2]u32 = .{ fx, fy };
                if (@as(u64, sw) * sh > npix + max_gif_margin) {
                    sw = fw;
                    sh = fh;
                    at = .{ 0, 0 };
                }
                const frame = try a.alloc(u8, npix);
                // Pixels the data stops short of are transparent (or entry 0).
                @memset(frame, transparent orelse 0);
                _ = lzwDecode(lzw.items, frame, .{ .min_bits = @intCast(min_bits), .lsb_first = true, .early_change = false });
                return gifRaster(a, frame, .{ .x = at[0], .y = at[1], .w = fw, .h = fh, .interlaced = fflags & 0x40 != 0 }, sw, sh, table, transparent, bg);
            },
            0x3B => break,
            else => break,
        }
    }
    return error.InvalidImage;
}

const GifFrame = struct { x: u32, y: u32, w: u32, h: u32, interlaced: bool };

fn gifRaster(a: Allocator, frame: []const u8, f: GifFrame, sw: u32, sh: u32, table: []const u8, transparent: ?u8, bg: u8) Error!Decoded {
    const w: usize = sw;
    const h: usize = sh;
    const idx = try a.alloc(u8, w * h);
    const covers = f.x == 0 and f.y == 0 and f.w >= sw and f.h >= sh;
    if (!covers) @memset(idx, transparent orelse bg);
    // The order rows come in: interlaced GIFs send every 8th row from 0,
    // every 8th from 4, every 4th from 2, then the odd rows.
    var src_row: usize = 0;
    const passes = [_][2]usize{ .{ 0, 8 }, .{ 4, 8 }, .{ 2, 4 }, .{ 1, 2 } };
    for (passes, 0..) |p, pi| {
        if (!f.interlaced and pi > 0) break;
        var y: usize = if (f.interlaced) p[0] else 0;
        const step: usize = if (f.interlaced) p[1] else 1;
        while (y < f.h) : (y += step) {
            const src = frame[src_row * f.w ..][0..f.w];
            src_row += 1;
            const dy = f.y + y;
            if (dy >= h) continue;
            const n = @min(f.w, w -| f.x);
            if (n == 0) continue;
            @memcpy(idx[dy * w + f.x ..][0..n], src[0..n]);
        }
    }
    var entries = table.len / 3;
    var palette = table;
    if (entries == 0) {
        // No colour table: the indexes are gray levels.
        const ramp = try a.alloc(u8, 256 * 3);
        for (0..256) |i| @memset(ramp[i * 3 ..][0..3], @intCast(i));
        palette = ramp;
        entries = 256;
    }
    var max_idx: usize = 0;
    for (idx) |v| max_idx = @max(max_idx, v);
    if (transparent) |t| max_idx = @max(max_idx, t);
    if (max_idx >= entries) {
        // Indexes past the table are black.
        const ext = try a.alloc(u8, (max_idx + 1) * 3);
        @memset(ext, 0);
        @memcpy(ext[0..palette.len], palette);
        palette = ext;
        entries = max_idx + 1;
    }
    entries = @min(entries, 256);
    const bits = bitsFor(entries);
    var key: ?u8 = null;
    if (transparent) |t| {
        for (idx) |v| if (v == t) {
            key = t;
            break;
        };
    }
    return .{ .image = .{ .raster = .{
        .width = sw,
        .height = sh,
        .space = .indexed,
        .bits = bits,
        .data = try packIndexes(a, idx, w, h, bits),
        .palette = palette[0 .. entries * 3],
        .key = key,
    } } };
}

// BMP

fn maskShift(m: u32) u5 {
    if (m == 0) return 0;
    return @intCast(@ctz(m));
}

/// Bits from the mask's lowest set bit to its highest (masks with holes
/// are treated as that span).
fn maskBits(m: u32) u8 {
    if (m == 0) return 0;
    return @intCast(32 - @clz(m >> maskShift(m)));
}

/// The value of mask `m` in pixel `px`, scaled to 8 bits.
fn maskValue(px: u32, m: u32) u8 {
    if (m == 0) return 0;
    const shift = maskShift(m);
    const v: u64 = (px & m) >> shift;
    const bits = maskBits(m);
    if (bits >= 8) return @intCast((v >> @intCast(bits - 8)) & 0xFF);
    const max: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
    return @intCast((v * 255 + max / 2) / max);
}

fn decodeBmp(a: Allocator, b: []const u8) Error!Decoded {
    const data_off: usize = le32(b, 10) orelse return error.InvalidImage;
    const hs: usize = le32(b, 14) orelse return error.InvalidImage;
    if (hs < 12 or hs > 1024 or 14 + hs > b.len) return error.InvalidImage;
    const hdr = b[14..][0..hs];
    var w: i64 = undefined;
    var h: i64 = undefined;
    var bpp: u16 = undefined;
    var comp: u32 = 0;
    var size_image: u32 = 0;
    var ppm: [2]i64 = .{ 0, 0 };
    var clr_used: u32 = 0;
    var masks: [4]u32 = .{ 0, 0, 0, 0 };
    var pal_entry: usize = 4;
    var after_header: usize = 14 + hs;
    const os2 = hs == 16 or hs == 64;
    if (hs == 12) {
        w = le16(hdr, 4).?;
        h = le16(hdr, 6).?;
        bpp = le16(hdr, 10).?;
        pal_entry = 3;
    } else {
        if (hs < 16) return error.InvalidImage;
        w = @as(i32, @bitCast(le32(hdr, 4).?));
        h = @as(i32, @bitCast(le32(hdr, 8).?));
        bpp = le16(hdr, 14).?;
        if (hs >= 20) comp = le32(hdr, 16).?;
        if (hs >= 24) size_image = le32(hdr, 20).?;
        if (hs >= 32) ppm = .{ @as(i32, @bitCast(le32(hdr, 24).?)), @as(i32, @bitCast(le32(hdr, 28).?)) };
        if (hs >= 36) clr_used = le32(hdr, 32).?;
        if (os2 and (comp == 3 or comp == 4)) return error.UnsupportedImageFormat; // Huffman 1D, RLE24
        if (!os2 and hs >= 52) {
            masks[0] = le32(hdr, 40).?;
            masks[1] = le32(hdr, 44).?;
            masks[2] = le32(hdr, 48).?;
        }
        if (!os2 and hs >= 56) masks[3] = le32(hdr, 52).?;
        if (hs == 40 and (comp == 3 or comp == 6)) {
            // INFO header: the masks follow it.
            const n: usize = if (comp == 6) 4 else 3;
            for (0..n) |i| masks[i] = le32(b, after_header + i * 4) orelse return error.InvalidImage;
            after_header += n * 4;
        }
    }
    const top_down = h < 0;
    const width: u64 = if (w > 0) @intCast(w) else return error.InvalidImage;
    const height: u64 = @abs(h);
    try checkSize(width, height);
    var dpi: ?[2]f64 = null;
    if (ppm[0] > 0 and ppm[1] > 0) dpi = .{ @as(f64, @floatFromInt(ppm[0])) * 0.0254, @as(f64, @floatFromInt(ppm[1])) * 0.0254 };

    if (comp == 4 or comp == 5) {
        // BI_JPEG, BI_PNG: a whole JPEG or PNG file.
        if (data_off >= b.len) return error.InvalidImage;
        const end = if (size_image > 0) @min(b.len, data_off + size_image) else b.len;
        return .{ .image = .{ .file = b[data_off..end] }, .dpi = dpi };
    }
    const wz: usize = @intCast(width);
    const hz: usize = @intCast(height);
    switch (bpp) {
        1, 2, 4, 8 => {},
        16, 24, 32 => {},
        else => return error.UnsupportedImageFormat,
    }
    if (comp == 1 and bpp != 8) return error.InvalidImage;
    if (comp == 2 and bpp != 4) return error.InvalidImage;
    if ((comp == 3 or comp == 6) and bpp != 16 and bpp != 32) return error.InvalidImage;
    if (comp > 6) return error.UnsupportedImageFormat;
    if (data_off > b.len) return error.InvalidImage;
    const pixels = b[data_off..];

    if (bpp <= 8) {
        // The palette sits between the header (and masks) and the pixels.
        const max_entries: usize = @as(usize, 1) << @intCast(bpp);
        var entries: usize = if (clr_used > 0 and clr_used < max_entries) clr_used else max_entries;
        const pal = try a.alloc(u8, max_entries * 3);
        @memset(pal, 0);
        const pal_end = @max(after_header, @min(data_off, b.len));
        const avail = (pal_end - @min(after_header, pal_end)) / pal_entry;
        for (0..@min(entries, avail)) |i| {
            const e = b[after_header + i * pal_entry ..][0..3];
            pal[i * 3] = e[2];
            pal[i * 3 + 1] = e[1];
            pal[i * 3 + 2] = e[0];
        }
        // The data must be able to fill the image before it is allocated.
        const rle = comp == 1 or comp == 2;
        const stride = (wz * bpp + 31) / 32 * 4;
        const last = (wz * bpp + 7) / 8;
        if (rle) {
            if (wz * hz > pixels.len * 16_000 + (1 << 20)) return error.InvalidImage;
        } else if (pixels.len < stride * (hz - 1) + last) return error.InvalidImage;
        const idx = try a.alloc(u8, wz * hz);
        @memset(idx, 0);
        if (rle) {
            bmpRle(pixels, idx, wz, hz, comp == 2);
        } else {
            const bits: u8 = @intCast(bpp);
            for (0..hz) |r| {
                const row = pixels[r * stride ..][0..last];
                const y = if (top_down) r else hz - 1 - r;
                for (0..wz) |x| idx[y * wz + x] = getPacked(row, x, bits);
            }
        }
        // Indexes past the palette (corrupt files) are black.
        var used: usize = entries;
        for (idx) |v| used = @max(used, @as(usize, v) + 1);
        entries = @min(used, max_entries);
        const bits = bitsFor(entries);
        return .{ .image = .{ .raster = .{
            .width = @intCast(width),
            .height = @intCast(height),
            .space = .indexed,
            .bits = bits,
            .data = try packIndexes(a, idx, wz, hz, bits),
            .palette = pal[0 .. entries * 3],
        } }, .dpi = dpi };
    }

    if (comp == 0) {
        masks = switch (bpp) {
            16 => .{ 0x7C00, 0x03E0, 0x001F, 0 },
            24 => .{ 0xFF0000, 0x00FF00, 0x0000FF, 0 },
            // V4 and V5 headers may give 32-bit pixels an alpha mask.
            else => .{ 0xFF0000, 0x00FF00, 0x0000FF, if (hs >= 108) masks[3] else 0 },
        };
    }
    const stride = (wz * bpp + 31) / 32 * 4;
    const bpx: usize = bpp / 8;
    const last = wz * bpx;
    if (pixels.len < stride * (hz - 1) + last) return error.InvalidImage;
    const rgb = try a.alloc(u8, wz * hz * 3);
    var alpha: ?[]u8 = if (masks[3] != 0) try a.alloc(u8, wz * hz) else null;
    var any_alpha = false;
    for (0..hz) |r| {
        const row = pixels[r * stride ..][0..last];
        const y = if (top_down) r else hz - 1 - r;
        for (0..wz) |x| {
            const p = row[x * bpx ..][0..bpx];
            const px: u32 = switch (bpx) {
                2 => @as(u32, p[0]) | @as(u32, p[1]) << 8,
                3 => @as(u32, p[0]) | @as(u32, p[1]) << 8 | @as(u32, p[2]) << 16,
                else => std.mem.readInt(u32, p[0..4], .little),
            };
            const o = (y * wz + x) * 3;
            rgb[o] = maskValue(px, masks[0]);
            rgb[o + 1] = maskValue(px, masks[1]);
            rgb[o + 2] = maskValue(px, masks[2]);
            if (alpha) |al| {
                al[y * wz + x] = maskValue(px, masks[3]);
                if (px & masks[3] != 0) any_alpha = true;
            }
        }
    }
    // Writers that leave the alpha byte at 0 mean an opaque image.
    if (!any_alpha) alpha = null;
    return .{ .image = .{ .raster = .{
        .width = @intCast(width),
        .height = @intCast(height),
        .space = .rgb,
        .data = rgb,
        .alpha = alpha,
    } }, .dpi = dpi };
}

/// BI_RLE8 / BI_RLE4 into `idx` (rows top first; the data is bottom-up).
fn bmpRle(data: []const u8, idx: []u8, w: usize, h: usize, four: bool) void {
    var x: usize = 0;
    var y: usize = 0; // rows from the bottom
    var pos: usize = 0;
    const put = struct {
        fn f(out: []u8, ww: usize, hh: usize, xx: usize, yy: usize, v: u8) void {
            if (xx < ww and yy < hh) out[(hh - 1 - yy) * ww + xx] = v;
        }
    }.f;
    while (pos + 1 < data.len and y < h) {
        const n = data[pos];
        const v = data[pos + 1];
        pos += 2;
        if (n > 0) {
            for (0..n) |i| {
                const c = if (four) (if (i % 2 == 0) v >> 4 else v & 15) else v;
                put(idx, w, h, x, y, c);
                x += 1;
            }
            continue;
        }
        switch (v) {
            0 => {
                x = 0;
                y += 1;
            },
            1 => return,
            2 => {
                if (pos + 1 >= data.len) return;
                x += data[pos];
                y += data[pos + 1];
                pos += 2;
            },
            else => {
                // Absolute mode: v pixels, padded to a 16-bit boundary.
                const bytes: usize = if (four) (@as(usize, v) + 1) / 2 else v;
                for (0..v) |i| {
                    const bi = pos + (if (four) i / 2 else i);
                    if (bi >= data.len) return;
                    const c = if (four) (if (i % 2 == 0) data[bi] >> 4 else data[bi] & 15) else data[bi];
                    put(idx, w, h, x, y, c);
                    x += 1;
                }
                pos += bytes + (bytes & 1);
            },
        }
    }
}

// TIFF

const Tag = struct {
    const width = 256;
    const height = 257;
    const bits = 258;
    const compression = 259;
    const photometric = 262;
    const fill_order = 266;
    const strip_offsets = 273;
    const orientation = 274;
    const samples = 277;
    const rows_per_strip = 278;
    const strip_counts = 279;
    const x_res = 282;
    const y_res = 283;
    const planar = 284;
    const t4_options = 292;
    const res_unit = 296;
    const predictor = 317;
    const color_map = 320;
    const tile_width = 322;
    const tile_length = 323;
    const tile_offsets = 324;
    const tile_counts = 325;
    const ink_set = 332;
    const extra_samples = 338;
    const sample_format = 339;
    const jpeg_tables = 347;
    const ycbcr_coefficients = 529;
    const ycbcr_subsampling = 530;
    const reference_bw = 532;
};

const Field = struct {
    typ: u16,
    count: u64,
    /// Offset of the values in the file.
    off: usize,
};

const Tiff = struct {
    b: []const u8,
    endian: std.builtin.Endian,
    big: bool,
    fields: std.AutoHashMapUnmanaged(u16, Field) = .empty,

    fn int(t: *const Tiff, comptime T: type, off: usize) ?T {
        const n = @sizeOf(T);
        if (off > t.b.len or t.b.len - off < n) return null;
        return std.mem.readInt(T, t.b[off..][0..n], t.endian);
    }

    fn typeSize(typ: u16) usize {
        return switch (typ) {
            1, 2, 6, 7 => 1,
            3, 8 => 2,
            4, 9, 11, 13 => 4,
            5, 10, 12, 16, 17, 18 => 8,
            else => 0,
        };
    }

    /// Read IFD0's entries.
    fn readIfd(t: *Tiff, a: Allocator) Error!void {
        const ifd: u64 = if (t.big) t.int(u64, 8) orelse return error.InvalidImage else t.int(u32, 4) orelse return error.InvalidImage;
        if (ifd >= t.b.len) return error.InvalidImage;
        const at: usize = @intCast(ifd);
        const n: u64 = if (t.big) t.int(u64, at) orelse return error.InvalidImage else t.int(u16, at) orelse return error.InvalidImage;
        const entry: usize = if (t.big) 20 else 12;
        const first = at + (if (t.big) @as(usize, 8) else 2);
        var i: u64 = 0;
        while (i < @min(n, 4096)) : (i += 1) {
            const e = first + @as(usize, @intCast(i)) * entry;
            const tag = t.int(u16, e) orelse break;
            const typ = t.int(u16, e + 2) orelse break;
            const n_vals: u64 = if (t.big) t.int(u64, e + 4) orelse break else t.int(u32, e + 4) orelse break;
            const size = typeSize(typ);
            if (size == 0) continue;
            const inline_room: usize = if (t.big) 8 else 4;
            const total = std.math.mul(u64, n_vals, size) catch continue;
            var off: usize = e + (if (t.big) @as(usize, 12) else 8);
            if (total > inline_room) {
                const o: u64 = if (t.big) t.int(u64, off) orelse continue else t.int(u32, off) orelse continue;
                if (o > t.b.len) continue;
                off = @intCast(o);
            }
            if (total > t.b.len - @min(off, t.b.len)) continue;
            if (!t.fields.contains(tag)) try t.fields.put(a, tag, .{ .typ = typ, .count = n_vals, .off = off });
        }
    }

    fn valueOf(t: *const Tiff, f: Field, i: u64) ?u64 {
        if (i >= f.count) return null;
        const off = f.off + @as(usize, @intCast(i)) * typeSize(f.typ);
        return switch (f.typ) {
            1, 2, 6, 7 => if (off < t.b.len) t.b[off] else null,
            3, 8 => if (t.int(u16, off)) |v| v else null,
            4, 9, 13 => if (t.int(u32, off)) |v| v else null,
            16, 17, 18 => t.int(u64, off),
            else => null,
        };
    }

    fn get(t: *const Tiff, tag: u16, i: u64) ?u64 {
        const f = t.fields.get(tag) orelse return null;
        return t.valueOf(f, i);
    }

    fn count(t: *const Tiff, tag: u16) u64 {
        return if (t.fields.get(tag)) |f| f.count else 0;
    }

    fn rational(t: *const Tiff, tag: u16) ?f64 {
        const f = t.fields.get(tag) orelse return null;
        if (f.typ != 5 and f.typ != 10) return if (t.valueOf(f, 0)) |v| @floatFromInt(v) else null;
        const num = t.int(u32, f.off) orelse return null;
        const den = t.int(u32, f.off + 4) orelse return null;
        if (den == 0) return null;
        return @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
    }

    fn bytes(t: *const Tiff, tag: u16) ?[]const u8 {
        const f = t.fields.get(tag) orelse return null;
        if (Tiff.typeSize(f.typ) != 1) return null;
        const n: usize = @intCast(@min(f.count, t.b.len - f.off));
        return t.b[f.off..][0..n];
    }
};

const Compression = enum { none, mh, g3, g4, lzw, jpeg, deflate, packbits };

fn compressionOf(v: u64) Error!Compression {
    return switch (v) {
        1 => .none,
        2 => .mh,
        3 => .g3,
        4 => .g4,
        5 => .lzw,
        7 => .jpeg,
        8, 32946 => .deflate,
        32773 => .packbits,
        else => error.UnsupportedImageFormat,
    };
}

/// How much each compression can expand its data at most (rounded up):
/// a header asking for more than that is bogus.
fn maxRatio(c: Compression) u64 {
    return switch (c) {
        .none => 1,
        .packbits => 64,
        .deflate => 1032,
        .lzw => 4096,
        .jpeg => 4096,
        .mh, .g3, .g4 => 1 << 16,
    };
}

const Layout = struct {
    width: usize,
    height: usize,
    spp: usize,
    bps: u8,
    planar: bool,
    /// Chunk (strip or tile) size in pixels.
    cw: usize,
    ch: usize,
    across: usize,
    down: usize,
    tiled: bool,
    compression: Compression,
    predictor: u64,
    fill_reversed: bool,
    t4: u64,
    /// YCbCr subsampling of uncompressed data (1, 1 when none).
    sub: [2]usize = .{ 1, 1 },

    fn planes(l: Layout) usize {
        return if (l.planar) l.spp else 1;
    }

    fn chunkSamples(l: Layout) usize {
        return if (l.planar) 1 else l.spp;
    }

    /// Bytes of one row of the whole image (of one plane when planar).
    fn fullRow(l: Layout) usize {
        return (l.width * l.chunkSamples() * l.bps + 7) / 8;
    }

    fn chunkRow(l: Layout) usize {
        return (l.cw * l.chunkSamples() * l.bps + 7) / 8;
    }
};

fn reverseBits(a: Allocator, data: []const u8) Error![]u8 {
    const out = try a.alloc(u8, data.len);
    for (data, out) |v, *o| o.* = @bitReverse(v);
    return out;
}

fn packBits(data: []const u8, out: []u8) void {
    var pos: usize = 0;
    var o: usize = 0;
    while (pos < data.len and o < out.len) {
        const n: i8 = @bitCast(data[pos]);
        pos += 1;
        if (n >= 0) {
            const len: usize = @as(usize, @intCast(n)) + 1;
            const take = @min(len, data.len - pos, out.len - o);
            @memcpy(out[o..][0..take], data[pos..][0..take]);
            pos += len;
            o += take;
        } else if (n != -128) {
            if (pos >= data.len) return;
            const len: usize = @as(usize, @intCast(-@as(i16, n))) + 1;
            const take = @min(len, out.len - o);
            @memset(out[o..][0..take], data[pos]);
            pos += 1;
            o += take;
        }
    }
}

/// Decompress one chunk into `out` (zero-filled where the data runs short).
/// `limit` bounds Deflate output (a last strip may hold more rows than the image has left).
fn decompress(a: Allocator, l: Layout, data: []const u8, out: []u8, cw: usize, ch: usize, limit: usize) Error!void {
    @memset(out, 0);
    switch (l.compression) {
        .none => @memcpy(out[0..@min(out.len, data.len)], data[0..@min(out.len, data.len)]),
        .packbits => packBits(data, out),
        .lzw => {
            // Old-style LZW (before TIFF 6) starts with a clear code written LSB first.
            const old = data.len >= 2 and data[0] == 0 and data[1] & 1 != 0;
            _ = lzwDecode(data, out, .{ .min_bits = 8, .lsb_first = old, .early_change = !old });
        },
        .deflate => {
            const raw = filters.flateDecodeLimited(a, data, @max(limit, out.len)) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return,
            };
            @memcpy(out[0..@min(out.len, raw.len)], raw[0..@min(out.len, raw.len)]);
        },
        .mh, .g3, .g4 => {
            var p: ccitt.Params = .{
                .columns = @intCast(cw),
                .rows = @intCast(ch),
                .black_is_1 = true,
                .end_of_block = l.compression == .g4,
            };
            switch (l.compression) {
                .mh => {
                    p.k = 0;
                    p.encoded_byte_align = true;
                },
                .g3 => {
                    p.k = if (l.t4 & 1 != 0) 1 else 0;
                    p.encoded_byte_align = l.t4 & 4 != 0;
                    p.end_of_line = true;
                },
                else => p.k = -1,
            }
            const r = ccitt.decode(a, data, p) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return,
            };
            @memcpy(out[0..@min(out.len, r.data.len)], r.data[0..@min(out.len, r.data.len)]);
        },
        .jpeg => unreachable,
    }
}

/// Undo the horizontal predictor in a chunk's rows.
fn unpredict(l: Layout, buf: []u8, row_bytes: usize, rows: usize, endian: std.builtin.Endian) void {
    const s = l.chunkSamples();
    for (0..rows) |r| {
        const row = buf[r * row_bytes ..][0..row_bytes];
        if (l.bps == 8) {
            var i: usize = s;
            while (i < row.len) : (i += 1) row[i] +%= row[i - s];
        } else if (l.bps == 16) {
            var i: usize = s * 2;
            while (i + 1 < row.len) : (i += 2) {
                const prev = std.mem.readInt(u16, row[i - s * 2 ..][0..2], endian);
                const cur = std.mem.readInt(u16, row[i..][0..2], endian);
                std.mem.writeInt(u16, row[i..][0..2], cur +% prev, endian);
            }
        }
    }
}

/// Copy `n` bits from `src` (at bit 0) into `dst` at bit offset `at`.
fn copyBits(dst: []u8, at: usize, src: []const u8, n: usize) void {
    if (at % 8 == 0) {
        const full = n / 8;
        @memcpy(dst[at / 8 ..][0..full], src[0..full]);
        const rest = n % 8;
        if (rest > 0) {
            const mask: u8 = @truncate(@as(u16, 0xFF00) >> @intCast(rest));
            const d = &dst[at / 8 + full];
            d.* = (d.* & ~mask) | (src[full] & mask);
        }
        return;
    }
    for (0..n) |i| {
        const bit = (src[i / 8] >> @intCast(7 - i % 8)) & 1;
        const di = at + i;
        const shift: u3 = @intCast(7 - di % 8);
        dst[di / 8] = (dst[di / 8] & ~(@as(u8, 1) << shift)) | (bit << shift);
    }
}

/// Bytes of strips or tiles a TIFF may have decoded beyond 16 times its
/// size, when they overlap.
const max_chunk_reads: u64 = 64 << 20;

fn decodeTiff(a: Allocator, b: []const u8) Error!Decoded {
    var t: Tiff = .{ .b = b, .endian = if (b[0] == 'I') .little else .big, .big = false };
    const version = t.int(u16, 2).?;
    if (version == 43) {
        if ((t.int(u16, 4) orelse 0) != 8) return error.InvalidImage;
        t.big = true;
    }
    try t.readIfd(a);
    const width = t.get(Tag.width, 0) orelse return error.InvalidImage;
    const height = t.get(Tag.height, 0) orelse return error.InvalidImage;
    try checkSize(width, height);
    const spp = t.get(Tag.samples, 0) orelse 1;
    if (spp == 0 or spp > 16) return error.UnsupportedImageFormat;
    const bps = t.get(Tag.bits, 0) orelse 1;
    var bi: u64 = 1;
    while (bi < @min(t.count(Tag.bits), spp)) : (bi += 1) if (t.get(Tag.bits, bi) != bps) return error.UnsupportedImageFormat;
    if (bps != 1 and bps != 2 and bps != 4 and bps != 8 and bps != 16) return error.UnsupportedImageFormat;
    if ((t.get(Tag.sample_format, 0) orelse 1) != 1) return error.UnsupportedImageFormat;
    const compression = try compressionOf(t.get(Tag.compression, 0) orelse 1);
    const photometric: u64 = t.get(Tag.photometric, 0) orelse switch (compression) {
        .mh, .g3, .g4 => 0,
        else => if (spp >= 3) 2 else 1,
    };
    const predictor = t.get(Tag.predictor, 0) orelse 1;
    if (predictor == 3) return error.UnsupportedImageFormat;

    var dpi: ?[2]f64 = null;
    if (t.rational(Tag.x_res)) |xr| {
        const yr = t.rational(Tag.y_res) orelse xr;
        const unit = t.get(Tag.res_unit, 0) orelse 2;
        if (xr > 0 and yr > 0) {
            if (unit == 2) dpi = .{ xr, yr } else if (unit == 3) dpi = .{ xr * 2.54, yr * 2.54 };
        }
    }

    var l: Layout = .{
        .width = @intCast(width),
        .height = @intCast(height),
        .spp = @intCast(spp),
        .bps = @intCast(bps),
        .planar = (t.get(Tag.planar, 0) orelse 1) == 2 and spp > 1,
        .cw = @intCast(width),
        .ch = undefined,
        .across = 1,
        .down = undefined,
        .tiled = false,
        .compression = compression,
        .predictor = predictor,
        .fill_reversed = (t.get(Tag.fill_order, 0) orelse 1) == 2,
        .t4 = t.get(Tag.t4_options, 0) orelse 0,
    };
    var offsets_tag: u16 = Tag.strip_offsets;
    var counts_tag: u16 = Tag.strip_counts;
    if (t.get(Tag.tile_width, 0)) |tw| {
        const tl = t.get(Tag.tile_length, 0) orelse return error.InvalidImage;
        if (tw == 0 or tl == 0 or tw > 1 << 16 or tl > 1 << 16 or tw * tl > max_pixels) return error.InvalidImage;
        l.tiled = true;
        l.cw = @intCast(tw);
        l.ch = @intCast(tl);
        offsets_tag = Tag.tile_offsets;
        counts_tag = Tag.tile_counts;
    } else {
        const rps = t.get(Tag.rows_per_strip, 0) orelse height;
        l.ch = @intCast(@max(1, @min(rps, height)));
    }
    l.across = (l.width + l.cw - 1) / l.cw;
    l.down = (l.height + l.ch - 1) / l.ch;
    const nchunks = l.across * l.down * l.planes();
    if (nchunks > 1 << 20) return error.UnsupportedImageFormat;
    const noffsets = t.count(offsets_tag);
    if (noffsets == 0) return error.InvalidImage;

    // The data of each chunk (empty where the file lacks it).
    const chunks = try a.alloc([]const u8, nchunks);
    var total: u64 = 0;
    for (chunks, 0..) |*c, i| {
        c.* = &.{};
        const off = t.get(offsets_tag, i) orelse continue;
        if (off >= b.len) continue;
        const len = t.get(counts_tag, i) orelse if (noffsets == 1) b.len - off else 0;
        c.* = b[@intCast(off)..][0..@intCast(@min(len, b.len - off))];
        total += c.len;
    }
    // Chunks may share bytes (all of them may point at the same data).
    // Each is decoded on its own, so what they add up to is read, and
    // bounded; but the data they hold together, which the expansion
    // checks below count, is no more than the file.
    if (total > @as(u64, b.len) * 16 + max_chunk_reads) return error.InvalidImage;
    total = @min(total, b.len);
    // FillOrder 2 reverses the bits of each byte, except (as in libtiff)
    // of JPEG data.
    if (l.fill_reversed and compression != .jpeg) for (chunks) |*c| {
        c.* = try reverseBits(a, c.*);
    };

    const color: usize = switch (photometric) {
        0, 1, 3 => 1,
        2, 6 => 3,
        5 => blk: {
            if ((t.get(Tag.ink_set, 0) orelse 1) != 1) return error.UnsupportedImageFormat;
            break :blk 4;
        },
        else => return error.UnsupportedImageFormat,
    };
    if (l.spp < color) return error.InvalidImage;
    if (photometric == 3 and l.bps > 8) return error.UnsupportedImageFormat;
    if ((compression == .mh or compression == .g3 or compression == .g4) and (l.bps != 1 or l.spp != 1)) return error.InvalidImage;

    // Single-strip JPEG and CCITT data is embedded as it is.
    if (nchunks == 1 and !l.tiled and chunks[0].len > 0) {
        if (compression == .jpeg and !l.planar) if (try singleJpeg(a, &t, chunks[0], l, photometric)) |j|
            return .{ .image = .{ .jpeg = j }, .dpi = dpi };
        const orient = t.get(Tag.orientation, 0) orelse 1;
        if ((compression == .g4 or compression == .g3 or compression == .mh) and orient == 1 and (photometric == 0 or photometric == 1)) {
            // Modified Huffman rows start on byte boundaries. Group 3 fill
            // bits before EOLs need no parameter: readers skip zeros before
            // an EOL anyway, and some misread them as EncodedByteAlign data.
            const byte_align = compression == .mh;
            return .{ .image = .{ .fax = .{
                .data = chunks[0],
                .width = @intCast(width),
                .height = @intCast(height),
                .k = switch (compression) {
                    .g4 => -1,
                    .g3 => if (l.t4 & 1 != 0) 1 else 0,
                    else => 0,
                },
                .byte_align = byte_align,
                .inverted = photometric == 1,
            } }, .dpi = dpi };
        }
    }

    var sub: [2]usize = .{ 1, 1 };
    if (photometric == 6 and compression != .jpeg) {
        if (l.bps != 8 or l.planar or l.spp != 3) return error.UnsupportedImageFormat;
        const sh = t.get(Tag.ycbcr_subsampling, 0) orelse 2;
        const sv = t.get(Tag.ycbcr_subsampling, 1) orelse 2;
        if ((sh != 1 and sh != 2 and sh != 4) or (sv != 1 and sv != 2 and sv != 4)) return error.InvalidImage;
        sub = .{ @intCast(sh), @intCast(sv) };
    }
    l.sub = sub;

    // Decode every chunk into the whole image (plane by plane when planar).
    const jpeg_c = compression == .jpeg;
    const ycc = photometric == 6 and !jpeg_c;
    const samples8 = jpeg_c or ycc; // chunks come out as 8-bit interleaved samples
    if (jpeg_c and (l.planar or l.bps != 8)) return error.UnsupportedImageFormat;
    const full_row = if (ycc) l.width * 3 else l.fullRow();
    const plane_size = std.math.mul(usize, full_row, l.height) catch return error.ImageTooLarge;
    const raw_total = std.math.mul(u64, plane_size, l.planes()) catch return error.ImageTooLarge;
    if (raw_total > 4 << 30) return error.ImageTooLarge;
    if (raw_total > total *| maxRatio(compression) + (1 << 20)) return error.InvalidImage;
    const img = try a.alloc(u8, @intCast(raw_total));
    @memset(img, 0);
    const tables = if (jpeg_c) t.bytes(Tag.jpeg_tables) else null;
    const chunk_row = if (ycc) blk: {
        // Uncompressed YCbCr: data units of sub[0] x sub[1] luma samples and two chroma.
        break :blk (l.cw + sub[0] - 1) / sub[0] * (sub[0] * sub[1] + 2);
    } else l.chunkRow();
    const chunk_rows = if (ycc) (l.ch + sub[1] - 1) / sub[1] else l.ch;
    const chunk_size = std.math.mul(usize, chunk_row, chunk_rows) catch return error.ImageTooLarge;
    if (!jpeg_c and chunk_size > total *| maxRatio(compression) + (1 << 20)) return error.InvalidImage;
    const scratch = try a.alloc(u8, if (jpeg_c) 0 else chunk_size);
    for (0..l.planes()) |plane| for (0..l.down) |cy| for (0..l.across) |cx| {
        const ci = (plane * l.down + cy) * l.across + cx;
        const data = chunks[ci];
        const x0 = cx * l.cw;
        const y0 = cy * l.ch;
        const cw = @min(l.cw, l.width - x0);
        const rows = @min(l.ch, l.height - y0);
        const dst = img[plane * plane_size ..][0..plane_size];
        if (data.len == 0) continue;
        if (jpeg_c) {
            try jpegChunk(a, data, tables, photometric, color, l, dst, full_row, x0, y0, cw, rows);
            continue;
        }
        // Strips at the bottom may be short; tiles are always whole.
        const crow_n = if (l.tiled) chunk_rows else if (ycc) (rows + sub[1] - 1) / sub[1] else rows;
        const buf = scratch[0 .. chunk_row * crow_n];
        try decompress(a, l, data, buf, if (l.tiled) l.cw else cw, if (l.tiled) l.ch else rows, scratch.len + 4096);
        if (l.predictor == 2 and !ycc) unpredict(l, buf, chunk_row, crow_n, t.endian);
        if (ycc) {
            yccChunk(&t, buf, chunk_row, l, dst, x0, y0, cw, rows);
            continue;
        }
        const bits_per_px = l.chunkSamples() * l.bps;
        for (0..rows) |r| {
            const src = buf[r * chunk_row ..][0..chunk_row];
            const drow = dst[(y0 + r) * full_row ..][0..full_row];
            copyBits(drow, x0 * bits_per_px, src, cw * bits_per_px);
        }
    };

    var r = try toRaster(a, &t, img, l, plane_size, full_row, photometric, color, samples8);
    const orient = t.get(Tag.orientation, 0) orelse 1;
    if (orient >= 2 and orient <= 8) {
        r = try orientRaster(a, r, @intCast(orient));
        if (orient >= 5) if (dpi) |d| {
            dpi = .{ d[1], d[0] };
        };
    }
    return .{ .image = .{ .raster = r }, .dpi = dpi };
}

/// The JPEG of a strip or tile with the JPEGTables merged in.
fn mergeTables(a: Allocator, tables: ?[]const u8, data: []const u8) Error![]const u8 {
    const tb = tables orelse return data;
    if (tb.len < 4 or data.len < 2 or tb[0] != 0xFF or tb[1] != 0xD8) return data;
    var head = tb;
    if (head.len >= 2 and head[head.len - 2] == 0xFF and head[head.len - 1] == 0xD9) head = head[0 .. head.len - 2];
    const body = if (data[0] == 0xFF and data[1] == 0xD8) data[2..] else data;
    const out = try a.alloc(u8, head.len + body.len);
    @memcpy(out[0..head.len], head);
    @memcpy(out[head.len..], body);
    return out;
}

fn singleJpeg(a: Allocator, t: *const Tiff, data: []const u8, l: Layout, photometric: u64) Error!?Jpeg {
    if (l.bps != 8) return null;
    if ((t.get(Tag.orientation, 0) orelse 1) != 1) return null;
    const merged = try mergeTables(a, t.bytes(Tag.jpeg_tables), data);
    const info = jpeg.info(merged) catch return null;
    if (info.width != l.width or info.height != l.height) return null;
    const want: u8 = switch (photometric) {
        0, 1 => 1,
        2, 6 => 3,
        5 => 4,
        else => return null,
    };
    if (info.components != want or l.spp != want or photometric == 0) return null;
    // Embedded with the DCTDecode filter, which converts three components
    // from YCbCr unless told not to: RGB gets /ColorTransform 0 and an
    // Adobe marker saying the same, which every JPEG decoder reads.
    if (photometric == 2) return .{ .data = (try adobeRgb(a, merged)) orelse return null, .no_transform = true };
    return .{ .data = merged };
}

/// `jpg` with an Adobe APP14 marker for untransformed RGB, or null when
/// its markers say YCbCr (JFIF, or an Adobe marker with a transform).
fn adobeRgb(a: Allocator, jpg: []const u8) Error!?[]const u8 {
    var pos: usize = 2;
    while (pos + 4 <= jpg.len and jpg[pos] == 0xFF) {
        const m = jpg[pos + 1];
        if (m == 0xFF) {
            pos += 1;
            continue;
        }
        if (m == 0xDA) break;
        if (m == 0x01 or (m >= 0xD0 and m <= 0xD7)) {
            pos += 2;
            continue;
        }
        const len = std.mem.readInt(u16, jpg[pos + 2 ..][0..2], .big);
        if (len < 2 or pos + 2 + len > jpg.len) return null;
        const body = jpg[pos + 4 .. pos + 2 + len];
        if (m == 0xE0 and std.mem.startsWith(u8, body, "JFIF")) return null;
        if (m == 0xEE and std.mem.startsWith(u8, body, "Adobe")) return if (body.len >= 12 and body[11] == 0) jpg else null;
        pos += 2 + len;
    }
    const app14 = "\xFF\xEE\x00\x0EAdobe\x00\x64\x00\x00\x00\x00\x00";
    const out = try a.alloc(u8, jpg.len + app14.len);
    @memcpy(out[0..2], jpg[0..2]);
    @memcpy(out[2..][0..app14.len], app14);
    @memcpy(out[2 + app14.len ..], jpg[2..]);
    return out;
}

fn jpegChunk(a: Allocator, data: []const u8, tables: ?[]const u8, photometric: u64, color: usize, l: Layout, dst: []u8, full_row: usize, x0: usize, y0: usize, cw: usize, rows: usize) Error!void {
    const merged = try mergeTables(a, tables, data);
    // A strip or tile's JPEG is no larger than the strip or tile, nor than
    // its data can fill (as for the whole image, maxRatio).
    const fill = (@as(u64, data.len) *| maxRatio(.jpeg)) / @max(1, l.spp) + (1 << 20);
    const max_px = @max(1, @min(@as(u64, l.cw) * l.ch, fill));
    var im = jpeg.decode(a, merged, .{ .max_pixels = max_px, .color_transform = if (photometric == 2) 0 else if (photometric == 6) 1 else null }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer im.deinit(a);
    const comps: usize = im.components;
    if (comps != l.spp or comps < color) return;
    const n = @min(cw, im.width);
    for (0..@min(rows, im.height)) |r| {
        const src = im.data[r * im.width * comps ..][0 .. n * comps];
        @memcpy(dst[(y0 + r) * full_row + x0 * comps ..][0 .. n * comps], src);
    }
}

/// Uncompressed YCbCr data units to RGB.
fn yccChunk(t: *const Tiff, buf: []const u8, chunk_row: usize, l: Layout, dst: []u8, x0: usize, y0: usize, cw: usize, rows: usize) void {
    var coef: [3]f64 = .{ 0.299, 0.587, 0.114 };
    if (t.fields.get(Tag.ycbcr_coefficients)) |f| if (f.typ == 5 and f.count >= 3) {
        for (0..3) |i| {
            const num = t.int(u32, f.off + i * 8) orelse break;
            const den = t.int(u32, f.off + i * 8 + 4) orelse break;
            if (den != 0) coef[i] = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
        }
    };
    var rbw: [6]f64 = .{ 0, 255, 128, 255, 128, 255 };
    if (t.fields.get(Tag.reference_bw)) |f| if (f.typ == 5 and f.count >= 6) {
        for (0..6) |i| {
            const num = t.int(u32, f.off + i * 8) orelse break;
            const den = t.int(u32, f.off + i * 8 + 4) orelse break;
            if (den != 0) rbw[i] = @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
        }
    };
    const sh = l.sub[0];
    const sv = l.sub[1];
    const unit = sh * sv + 2;
    const units_across = (l.cw + sh - 1) / sh;
    for (0..(rows + sv - 1) / sv) |uy| {
        const row = buf[uy * chunk_row ..][0..chunk_row];
        for (0..units_across) |ux| {
            const u = row[ux * unit ..][0..unit];
            const cb = (@as(f64, @floatFromInt(u[sh * sv])) - rbw[2]) * 127 / @max(1, rbw[3] - rbw[2]);
            const cr = (@as(f64, @floatFromInt(u[sh * sv + 1])) - rbw[4]) * 127 / @max(1, rbw[5] - rbw[4]);
            for (0..sv) |j| for (0..sh) |i| {
                const x = ux * sh + i;
                const y = uy * sv + j;
                if (x >= cw or y >= rows) continue;
                const yv = (@as(f64, @floatFromInt(u[j * sh + i])) - rbw[0]) * 255 / @max(1, rbw[1] - rbw[0]);
                const rr = yv + (2 - 2 * coef[0]) * cr;
                const bb = yv + (2 - 2 * coef[2]) * cb;
                const gg = (yv - coef[2] * bb - coef[0] * rr) / coef[1];
                const o = ((y0 + y) * l.width + x0 + x) * 3;
                dst[o] = clamp8(rr);
                dst[o + 1] = clamp8(gg);
                dst[o + 2] = clamp8(bb);
            };
        }
    }
}

fn clamp8(v: f64) u8 {
    if (!(v > 0)) return 0;
    if (v >= 255) return 255;
    return @intFromFloat(@round(v));
}

/// Sample `s` of pixel `x` in row `row` (a whole image row of one plane).
fn sampleAt(row: []const u8, x: usize, s: usize, spp: usize, bps: u8, endian: std.builtin.Endian) u32 {
    const i = x * spp + s;
    return switch (bps) {
        8 => row[i],
        16 => std.mem.readInt(u16, row[i * 2 ..][0..2], endian),
        else => getPacked(row, i, bps),
    };
}

fn toRaster(a: Allocator, t: *const Tiff, img: []u8, l: Layout, plane_size: usize, full_row: usize, photometric: u64, color: usize, samples8: bool) Error!Raster {
    const w = l.width;
    const h = l.height;
    const bps: u8 = if (samples8) 8 else l.bps;
    const spp = l.spp;
    // The extra sample that is alpha, if any (1 associated, 2 unassociated).
    var alpha_kind: u64 = 0;
    if (spp > color and !(samples8 and photometric == 6)) {
        alpha_kind = t.get(Tag.extra_samples, 0) orelse 0;
        if (alpha_kind != 1 and alpha_kind != 2) alpha_kind = 0;
    }
    const base: Raster = .{ .width = @intCast(w), .height = @intCast(h), .space = .gray, .data = &.{} };

    // Gray and palette images without alpha keep their packed samples.
    if (color == 1 and spp == 1 and bps <= 8) {
        var r = base;
        r.bits = bps;
        r.data = img[0 .. full_row * h];
        if (photometric == 0) {
            for (r.data) |*v| v.* = ~v.*;
            // Inverting flips the padding bits too; they are never read.
        }
        if (photometric == 3) {
            r.space = .indexed;
            r.palette = try tiffPalette(a, t, bps);
        }
        return r;
    }

    const out_ch: usize = if (photometric == 3) 3 else color;
    const out = try a.alloc(u8, w * h * out_ch);
    var alpha: ?[]u8 = if (alpha_kind != 0) try a.alloc(u8, w * h) else null;
    const pal = if (photometric == 3) try tiffPalette(a, t, bps) else &[_]u8{};
    const row_spp = if (l.planar) 1 else spp;
    for (0..h) |y| {
        for (0..w) |x| {
            var px: [16]u8 = undefined;
            for (0..@min(spp, 16)) |s| {
                const plane = if (l.planar) s else 0;
                const row = img[plane * plane_size + y * full_row ..][0..full_row];
                const v = sampleAt(row, x, if (l.planar) 0 else s, row_spp, bps, t.endian);
                px[s] = scale8(v, bps);
            }
            const o = (y * w + x) * out_ch;
            if (photometric == 3) {
                // Palette with alpha: the index is the first sample (unscaled).
                const plane_row = img[y * full_row ..][0..full_row];
                const idx = sampleAt(plane_row, x, 0, row_spp, bps, t.endian);
                const e = @min(@as(usize, idx), pal.len / 3 - 1);
                @memcpy(out[o..][0..3], pal[e * 3 ..][0..3]);
            } else {
                for (0..color) |c| out[o + c] = if (photometric == 0) 255 - px[c] else px[c];
            }
            if (alpha) |al| {
                const av = px[color];
                al[y * w + x] = av;
                if (alpha_kind == 1 and av != 0 and av != 255 and photometric != 3) {
                    // Associated alpha: undo the premultiplication.
                    for (0..color) |c| {
                        const v = @as(u32, out[o + c]) * 255 / av;
                        out[o + c] = @intCast(@min(v, 255));
                    }
                }
            }
        }
    }
    if (alpha) |al| {
        var opaque_ = true;
        for (al) |v| if (v != 255) {
            opaque_ = false;
            break;
        };
        if (opaque_) alpha = null;
    }
    var r = base;
    r.space = switch (out_ch) {
        1 => .gray,
        3 => .rgb,
        else => .cmyk,
    };
    r.data = out;
    r.alpha = alpha;
    return r;
}

fn tiffPalette(a: Allocator, t: *const Tiff, bps: u8) Error![]const u8 {
    const n = @as(usize, 1) << @intCast(bps);
    const pal = try a.alloc(u8, n * 3);
    @memset(pal, 0);
    const f = t.fields.get(Tag.color_map) orelse return error.InvalidImage;
    if (f.count < n * 3) return error.InvalidImage;
    for (0..n) |i| for (0..3) |c| {
        // The values are SHORTs; a file may store them as LONG or LONG8.
        const v = t.valueOf(f, c * n + i) orelse 0;
        pal[i * 3 + c] = @intCast(@min(v, 0xFFFF) >> 8);
    };
    return pal;
}

/// Apply a TIFF/EXIF orientation (2-8) to a raster.
fn orientRaster(a: Allocator, r: Raster, o: u8) Error!Raster {
    const w: usize = r.width;
    const h: usize = r.height;
    const swap = o >= 5;
    const nw = if (swap) h else w;
    const nh = if (swap) w else h;
    var out = r;
    out.width = @intCast(nw);
    out.height = @intCast(nh);
    const ch = r.channels();
    const in_row = r.rowBytes();
    const out_row = (nw * ch * r.bits + 7) / 8;
    out.data = try a.alloc(u8, out_row * nh);
    @memset(out.data, 0);
    if (r.alpha != null) out.alpha = try a.alloc(u8, nw * nh);
    for (0..nh) |y| for (0..nw) |x| {
        // The source pixel of (x, y).
        var sx: usize = undefined;
        var sy: usize = undefined;
        switch (o) {
            2 => {
                sx = w - 1 - x;
                sy = y;
            },
            3 => {
                sx = w - 1 - x;
                sy = h - 1 - y;
            },
            4 => {
                sx = x;
                sy = h - 1 - y;
            },
            5 => {
                sx = y;
                sy = x;
            },
            6 => {
                sx = y;
                sy = h - 1 - x;
            },
            7 => {
                sx = w - 1 - y;
                sy = h - 1 - x;
            },
            else => {
                sx = w - 1 - y;
                sy = x;
            },
        }
        const src = r.data[sy * in_row ..][0..in_row];
        const dst = out.data[y * out_row ..][0..out_row];
        if (r.bits == 8) {
            @memcpy(dst[x * ch ..][0..ch], src[sx * ch ..][0..ch]);
        } else {
            setPacked(dst, x, r.bits, getPacked(src, sx, r.bits));
        }
        if (r.alpha) |al| out.alpha.?[y * nw + x] = al[sy * w + sx];
    };
    return out;
}

// Tests

const testing = std.testing;

test "lzw: GIF and TIFF code streams" {
    // "ABABABA" in TIFF LZW (MSB first, early change), as libtiff writes it:
    // clear, A, B, AB, ABA, end.
    var codes = [_]u16{ 256, 'A', 'B', 258, 260, 257 };
    var bytes: [16]u8 = @splat(0);
    var bit: usize = 0;
    for (&codes) |c| {
        for (0..9) |i| {
            if ((c >> @intCast(8 - i)) & 1 != 0) bytes[(bit + i) / 8] |= @as(u8, 0x80) >> @intCast((bit + i) % 8);
        }
        bit += 9;
    }
    var out: [16]u8 = undefined;
    const n = lzwDecode(bytes[0 .. (bit + 7) / 8], &out, .{ .min_bits = 8, .lsb_first = false, .early_change = true });
    try testing.expectEqualStrings("ABABABA", out[0..n]);
    // A short output buffer is filled and decoding stops.
    var short: [3]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), lzwDecode(bytes[0 .. (bit + 7) / 8], &short, .{ .min_bits = 8, .lsb_first = false, .early_change = true }));
    // Garbage ends quietly.
    _ = lzwDecode(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x13, 0x37 }, &out, .{ .min_bits = 2, .lsb_first = true, .early_change = false });
}

test "packbits" {
    var out: [10]u8 = undefined;
    packBits(&.{ 2, 'a', 'b', 'c', 0xFE, 'z', 0x80, 0 }, &out);
    try testing.expectEqualStrings("abczzz", out[0..6]);
}

test "hostile headers fail cleanly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][]const u8{
        "GIF89a",
        "GIF89a\xff\xff\xff\xff\x80\x00\x00",
        "GIF89a\x01\x00\x01\x00\x00\x00\x00,\x00\x00\x00\x00\xff\xff\xff\xff\x00\x02",
        "GIF89a\x01\x00\x01\x00\x00\x00\x00,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x0c\x01\x00\x00",
        "BM\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x28\x00\x00\x00",
        "BM\x00\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00\x28\x00\x00\x00\xff\xff\xff\x7f\xff\xff\xff\x7f\x01\x00\x18\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
        "II*\x00\x08\x00\x00\x00\x00\x00",
        "II*\x00\xff\xff\xff\xff",
        "MM\x00*\x00\x00\x00\x08\x00\x02\x01\x00\x00\x04\x00\x00\x00\x01\xff\xff\xff\xff\x01\x01\x00\x04\x00\x00\x00\x01\xff\xff\xff\xff",
        "II+\x00\x08\x00\x00\x00\x10\x00\x00\x00\x00\x00\x00\x00",
    };
    for (cases) |c| {
        if (decode(a, c)) |_| {} else |err| switch (err) {
            error.InvalidImage, error.UnsupportedImageFormat, error.ImageTooLarge => {},
            else => return err,
        }
    }
}

test "frames and tiles larger than their data are rejected before allocating" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A 1x1 screen with a 16000x16000 frame of four bytes.
    try testing.expectError(error.InvalidImage, decode(a, "GIF89a\x01\x00\x01\x00\x00\x00\x00,\x00\x00\x00\x00\x80\x3e\x80\x3e\x00\x02\x02\x4c\x01\x00;"));
    // A 1x1 TIFF with 16384x16384 tiles and ten bytes of data.
    var tif: [210]u8 = @splat(0);
    const head = "II*\x00\x08\x00\x00\x00\x0a\x00" ++
        "\x00\x01\x04\x00\x01\x00\x00\x00\x01\x00\x00\x00" ++
        "\x01\x01\x04\x00\x01\x00\x00\x00\x01\x00\x00\x00" ++
        "\x02\x01\x03\x00\x01\x00\x00\x00\x08\x00\x00\x00" ++
        "\x03\x01\x03\x00\x01\x00\x00\x00\x01\x00\x00\x00" ++
        "\x06\x01\x03\x00\x01\x00\x00\x00\x01\x00\x00\x00" ++
        "\x15\x01\x03\x00\x01\x00\x00\x00\x01\x00\x00\x00" ++
        "\x42\x01\x03\x00\x01\x00\x00\x00\x00\x40\x00\x00" ++
        "\x43\x01\x03\x00\x01\x00\x00\x00\x00\x40\x00\x00" ++
        "\x44\x01\x04\x00\x01\x00\x00\x00\xc8\x00\x00\x00" ++
        "\x45\x01\x04\x00\x01\x00\x00\x00\x0a\x00\x00\x00";
    @memcpy(tif[0..head.len], head);
    try testing.expectError(error.InvalidImage, decode(a, &tif));
}

/// For tests: an allocator that refuses any single allocation over `max`
/// bytes, to check that a decoder rejects a file before allocating what
/// its header asks for.
pub const TestRefuseBig = struct {
    child: Allocator,
    max: usize,

    pub fn allocator(r: *TestRefuseBig) Allocator {
        return .{ .ptr = r, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const r: *TestRefuseBig = @ptrCast(@alignCast(ctx));
        if (len > r.max) return null;
        return r.child.rawAlloc(len, al, ra);
    }

    fn resize(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const r: *TestRefuseBig = @ptrCast(@alignCast(ctx));
        return new_len <= r.max and r.child.rawResize(mem, al, new_len, ra);
    }

    fn remap(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const r: *TestRefuseBig = @ptrCast(@alignCast(ctx));
        if (new_len > r.max) return null;
        return r.child.rawRemap(mem, al, new_len, ra);
    }

    fn free(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, ra: usize) void {
        const r: *TestRefuseBig = @ptrCast(@alignCast(ctx));
        r.child.rawFree(mem, al, ra);
    }
};

const TestEntry = struct { tag: u16, typ: u16, count: u32, value: u32 = 0, data: []const u8 = &.{} };

/// A little-endian TIFF: `pixels` at offset 8, then IFD0 with `entries`
/// (in tag order), then the values of the entries that give `data`.
fn testTiff(a: Allocator, pixels: []const u8, entries: []const TestEntry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const put = struct {
        fn f(al: Allocator, o: *std.ArrayList(u8), comptime T: type, v: T) !void {
            var buf: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &buf, v, .little);
            try o.appendSlice(al, &buf);
        }
    }.f;
    const ifd: u32 = @intCast(8 + pixels.len + pixels.len % 2);
    try out.appendSlice(a, "II*\x00");
    try put(a, &out, u32, ifd);
    try out.appendSlice(a, pixels);
    if (pixels.len % 2 != 0) try out.append(a, 0);
    try put(a, &out, u16, @intCast(entries.len));
    var extra: u32 = @intCast(ifd + 2 + 12 * entries.len + 4);
    for (entries) |e| {
        try put(a, &out, u16, e.tag);
        try put(a, &out, u16, e.typ);
        try put(a, &out, u32, e.count);
        if (e.data.len > 0) {
            try put(a, &out, u32, extra);
            extra += @intCast(e.data.len);
        } else try put(a, &out, u32, e.value);
    }
    try put(a, &out, u32, 0);
    for (entries) |e| try out.appendSlice(a, e.data);
    return out.toOwnedSlice(a);
}

test "TIFF ColorMap stored as LONG or LONG8" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A 2x1 8-bit palette image whose ColorMap holds values past 16 bits
    // (the @intCast of the high byte used to panic).
    for ([_]u16{ 4, 16 }) |typ| {
        const size: usize = if (typ == 4) 4 else 8;
        const map = try a.alloc(u8, 768 * size);
        @memset(map, 0);
        const put = struct {
            fn f(m: []u8, sz: usize, i: usize, v: u64) void {
                if (sz == 4) std.mem.writeInt(u32, m[i * 4 ..][0..4], @intCast(v), .little) else std.mem.writeInt(u64, m[i * 8 ..][0..8], v, .little);
            }
        }.f;
        put(map, size, 0, 0x12345678); // red of entry 0
        put(map, size, 1, 0xFFFF); // red of entry 1
        put(map, size, 512 + 1, 0x8000); // blue of entry 1
        const tif = try testTiff(a, "\x00\x01", &.{
            .{ .tag = Tag.width, .typ = 3, .count = 1, .value = 2 },
            .{ .tag = Tag.height, .typ = 3, .count = 1, .value = 1 },
            .{ .tag = Tag.bits, .typ = 3, .count = 1, .value = 8 },
            .{ .tag = Tag.compression, .typ = 3, .count = 1, .value = 1 },
            .{ .tag = Tag.photometric, .typ = 3, .count = 1, .value = 3 },
            .{ .tag = Tag.strip_offsets, .typ = 4, .count = 1, .value = 8 },
            .{ .tag = Tag.samples, .typ = 3, .count = 1, .value = 1 },
            .{ .tag = Tag.rows_per_strip, .typ = 3, .count = 1, .value = 1 },
            .{ .tag = Tag.strip_counts, .typ = 4, .count = 1, .value = 2 },
            .{ .tag = Tag.color_map, .typ = typ, .count = 768, .data = map },
        });
        const r = (try decode(a, tif)).image.raster;
        try testing.expectEqual(Space.indexed, r.space);
        try testing.expectEqualSlices(u8, &.{ 0xFF, 0, 0, 0xFF, 0, 0x80 }, r.palette[0..6]);
    }
}

test "overlapping TIFF strips count once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `strips` Deflate strips of 16384 one-byte pixels, all pointing at the
    // same `blob` bytes. Added up they could expand to the image, but the
    // file cannot: the header is bogus.
    const cases = [_]struct { strips: u32, blob: usize }{
        // 8 MiB of pixels from a 6 KiB file (it used to be decoded).
        .{ .strips = 512, .blob = 2048 },
        // 4096 strips reading 17000 bytes each: 70 MB of reads.
        .{ .strips = 4096, .blob = 17000 },
    };
    for (cases) |c| {
        const blob = try a.alloc(u8, c.blob);
        @memset(blob, 0);
        const offsets = try a.alloc(u8, c.strips * 4);
        const counts = try a.alloc(u8, c.strips * 4);
        for (0..c.strips) |i| {
            std.mem.writeInt(u32, offsets[i * 4 ..][0..4], 8, .little);
            std.mem.writeInt(u32, counts[i * 4 ..][0..4], @intCast(c.blob), .little);
        }
        const tif = try testTiff(a, blob, &.{
            .{ .tag = Tag.width, .typ = 4, .count = 1, .value = 16384 },
            .{ .tag = Tag.height, .typ = 4, .count = 1, .value = c.strips },
            .{ .tag = Tag.bits, .typ = 3, .count = 1, .value = 8 },
            .{ .tag = Tag.compression, .typ = 3, .count = 1, .value = 8 },
            .{ .tag = Tag.photometric, .typ = 3, .count = 1, .value = 1 },
            .{ .tag = Tag.strip_offsets, .typ = 4, .count = c.strips, .data = offsets },
            .{ .tag = Tag.samples, .typ = 3, .count = 1, .value = 1 },
            .{ .tag = Tag.rows_per_strip, .typ = 3, .count = 1, .value = 1 },
            .{ .tag = Tag.strip_counts, .typ = 4, .count = c.strips, .data = counts },
        });
        try testing.expectError(error.InvalidImage, decode(a, tif));
    }
}

test "headers the data cannot fill are rejected before allocating" {
    var refuse: TestRefuseBig = .{ .child = testing.allocator, .max = 1 << 20 };
    var arena: std.heap.ArenaAllocator = .init(refuse.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    // A 16384x16384 8-bit BMP with its palette and no pixels: it used to
    // allocate 256 MiB of indexes first.
    var bmp: [14 + 40 + 1024]u8 = @splat(0);
    @memcpy(bmp[0..2], "BM");
    std.mem.writeInt(u32, bmp[10..14], bmp.len, .little);
    std.mem.writeInt(u32, bmp[14..18], 40, .little);
    std.mem.writeInt(i32, bmp[18..22], 16384, .little);
    std.mem.writeInt(i32, bmp[22..26], 16384, .little);
    std.mem.writeInt(u16, bmp[26..28], 1, .little);
    std.mem.writeInt(u16, bmp[28..30], 8, .little);
    try testing.expectError(error.InvalidImage, decode(a, &bmp));
    // The same as BI_RLE8 with two bytes of data.
    var rle: [bmp.len + 2]u8 = undefined;
    @memcpy(rle[0..bmp.len], &bmp);
    rle[bmp.len] = 0;
    rle[bmp.len + 1] = 1;
    std.mem.writeInt(u32, rle[30..34], 1, .little);
    try testing.expectError(error.InvalidImage, decode(a, &rle));

    // A GIF whose 1x1 frame sits on a 16000x16000 screen (with enough
    // file to pass the data check): the screen is cut down to the frame.
    var gif: std.ArrayList(u8) = .empty;
    try gif.appendSlice(a, "GIF89a\x80\x3e\x80\x3e\x80\x00\x00" ++ "\x00\x00\x00\xff\xff\xff");
    try gif.appendSlice(a, "\x21\xfe");
    for (0..100) |_| {
        try gif.append(a, 255);
        try gif.appendNTimes(a, 'x', 255);
    }
    try gif.append(a, 0);
    try gif.appendSlice(a, ",\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x4c\x01\x00;");
    const r = (try decode(a, gif.items)).image.raster;
    try testing.expectEqual(@as(u32, 1), r.width);
    try testing.expectEqual(@as(u32, 1), r.height);
}

test "a TIFF's JPEG tile is no larger than its data can fill" {
    var refuse: TestRefuseBig = .{ .child = testing.allocator, .max = 16 << 20 };
    var arena: std.heap.ArenaAllocator = .init(refuse.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    // A 1x1 image in a 65535x4096 tile whose JPEG (a frame header and no
    // data) declares the whole tile: 256 MiB were allocated for it.
    const jpg = "\xff\xd8\xff\xc0\x00\x0b\x08\x10\x00\xff\xff\x01\x01\x11\x00\xff\xd9";
    const tif = try testTiff(a, jpg, &.{
        .{ .tag = Tag.width, .typ = 3, .count = 1, .value = 1 },
        .{ .tag = Tag.height, .typ = 3, .count = 1, .value = 1 },
        .{ .tag = Tag.bits, .typ = 3, .count = 1, .value = 8 },
        .{ .tag = Tag.compression, .typ = 3, .count = 1, .value = 7 },
        .{ .tag = Tag.photometric, .typ = 3, .count = 1, .value = 1 },
        .{ .tag = Tag.samples, .typ = 3, .count = 1, .value = 1 },
        .{ .tag = Tag.tile_width, .typ = 4, .count = 1, .value = 65535 },
        .{ .tag = Tag.tile_length, .typ = 4, .count = 1, .value = 4096 },
        .{ .tag = Tag.tile_offsets, .typ = 4, .count = 1, .value = 8 },
        .{ .tag = Tag.tile_counts, .typ = 4, .count = 1, .value = jpg.len },
    });
    const r = (try decode(a, tif)).image.raster;
    try testing.expectEqual(@as(u32, 1), r.width);
}

const fixture_dir = "tests/fixtures/images/raster";

/// RGBA of a decoded fixture (CMYK converted naively; transparent pixels
/// 0,0,0,0), or null for an embedded PNG or JPEG file.
fn testRgba(gpa: Allocator, d: Decoded) !?[]u8 {
    switch (d.image) {
        .file => return null,
        .jpeg => |j| {
            var img = try jpeg.decode(gpa, j.data, .{ .color_transform = if (j.no_transform) 0 else null });
            defer img.deinit(gpa);
            const n: usize = @as(usize, img.width) * img.height;
            const out = try gpa.alloc(u8, n * 4);
            for (0..n) |i| {
                for (0..3) |c| out[i * 4 + c] = if (img.components == 1) img.data[i] else img.data[i * 3 + c];
                out[i * 4 + 3] = 255;
            }
            return out;
        },
        .fax => |f| {
            const res = try ccitt.decode(gpa, f.data, .{ .k = f.k, .columns = f.width, .rows = f.height, .black_is_1 = true, .encoded_byte_align = f.byte_align });
            defer gpa.free(res.data);
            const n: usize = @as(usize, f.width) * f.height;
            const out = try gpa.alloc(u8, n * 4);
            const row = (@as(usize, f.width) + 7) / 8;
            for (0..f.height) |y| for (0..f.width) |x| {
                const black = (getPacked(res.data[y * row ..][0..row], x, 1) == 1) != f.inverted;
                @memset(out[(y * f.width + x) * 4 ..][0..3], if (black) 0 else 255);
                out[(y * f.width + x) * 4 + 3] = 255;
            };
            return out;
        },
        .raster => |r| {
            const w: usize = r.width;
            const out = try gpa.alloc(u8, w * r.height * 4);
            const rb = r.rowBytes();
            for (0..r.height) |y| {
                const row = r.data[y * rb ..][0..rb];
                for (0..w) |x| {
                    const px = out[(y * w + x) * 4 ..][0..4];
                    px[3] = 255;
                    switch (r.space) {
                        .gray => @memset(px[0..3], scale8(getPacked(row, x, r.bits), r.bits)),
                        .indexed => {
                            const i = getPacked(row, x, r.bits);
                            @memcpy(px[0..3], r.palette[@as(usize, i) * 3 ..][0..3]);
                            if (r.key == i) px[3] = 0;
                        },
                        .rgb => @memcpy(px[0..3], row[x * 3 ..][0..3]),
                        .cmyk => for (0..3) |c| {
                            px[c] = 255 - @as(u8, @intCast(@min(255, @as(u16, row[x * 4 + c]) + row[x * 4 + 3])));
                        },
                    }
                    if (r.alpha) |al| px[3] = al[y * w + x];
                    if (px[3] == 0) @memset(px, 0);
                }
            }
            return out;
        },
    }
}

/// The expected pixels: NAME.rgba, or NAME.pbm (1 bits black) as RGBA.
fn testExpected(gpa: Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const base = name[0..std.mem.lastIndexOfScalar(u8, name, '.').?];
    var buf: [64]u8 = undefined;
    if (dir.readFileAlloc(testing.io, try std.fmt.bufPrint(&buf, "{s}.rgba", .{base}), gpa, .unlimited)) |b| return b else |_| {}
    const pbm = try dir.readFileAlloc(testing.io, try std.fmt.bufPrint(&buf, "{s}.pbm", .{base}), gpa, .unlimited);
    defer gpa.free(pbm);
    var it = std.mem.tokenizeAny(u8, pbm, " \n");
    _ = it.next();
    const w = try std.fmt.parseInt(usize, it.next().?, 10);
    const h = try std.fmt.parseInt(usize, it.next().?, 10);
    const bits = pbm[it.index + 1 ..];
    const out = try gpa.alloc(u8, w * h * 4);
    const row = (w + 7) / 8;
    for (0..h) |y| for (0..w) |x| {
        const v: u8 = if (getPacked(bits[y * row ..][0..row], x, 1) == 1) 0 else 255;
        @memset(out[(y * w + x) * 4 ..][0..3], v);
        out[(y * w + x) * 4 + 3] = 255;
    };
    return out;
}

test "fixtures decode to their pixels" {
    const gpa = testing.allocator;
    var dir = std.Io.Dir.cwd().openDir(testing.io, fixture_dir, .{}) catch return error.SkipZigTest;
    defer dir.close(testing.io);
    const manifest = try dir.readFileAlloc(testing.io, "manifest.txt", gpa, .unlimited);
    defer gpa.free(manifest);
    var lines = std.mem.tokenizeScalar(u8, manifest, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const name = f.next().?;
        const w = try std.fmt.parseInt(u32, f.next().?, 10);
        const h = try std.fmt.parseInt(u32, f.next().?, 10);
        const tol = try std.fmt.parseInt(u8, f.next().?, 10);
        const bytes = try dir.readFileAlloc(testing.io, name, gpa, .unlimited);
        defer gpa.free(bytes);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const d = decode(arena.allocator(), bytes) catch |err| {
            std.debug.print("{s}: {t}\n", .{ name, err });
            return err;
        };
        const got = (try testRgba(gpa, d)) orelse {
            try testing.expect(std.mem.startsWith(u8, d.image.file, "\x89PNG"));
            continue;
        };
        defer gpa.free(got);
        const want = try testExpected(gpa, dir, name);
        defer gpa.free(want);
        if (got.len != want.len) {
            std.debug.print("{s}: {d} RGBA bytes, want {d} ({d}x{d})\n", .{ name, got.len, want.len, w, h });
            return error.TestUnexpectedResult;
        }
        var max: u8 = 0;
        var at: usize = 0;
        var i: usize = 0;
        while (i < got.len) : (i += 4) {
            if (got[i + 3] == 0 and want[i + 3] == 0) continue;
            for (0..4) |c| {
                const diff = if (got[i + c] > want[i + c]) got[i + c] - want[i + c] else want[i + c] - got[i + c];
                if (diff > max) {
                    max = diff;
                    at = i / 4;
                }
            }
        }
        if (max > tol) {
            std.debug.print("{s}: max difference {d} at ({d},{d}): got {any}, want {any}\n", .{ name, max, at % w, at / w, got[at * 4 ..][0..4], want[at * 4 ..][0..4] });
            return error.TestUnexpectedResult;
        }
        count += 1;
    }
    try testing.expect(count >= 30);
}

test "fixtures: compact forms, passthrough and resolution" {
    const gpa = testing.allocator;
    var dir = std.Io.Dir.cwd().openDir(testing.io, fixture_dir, .{}) catch return error.SkipZigTest;
    defer dir.close(testing.io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Want = struct { name: []const u8, tag: std.meta.Tag(Image), space: Space = .gray, bits: u8 = 8, dpi: ?f64 = null, key: bool = false, alpha: bool = false };
    const wants = [_]Want{
        .{ .name = "g87.gif", .tag = .raster, .space = .indexed, .bits = 2 },
        .{ .name = "g89_trans.gif", .tag = .raster, .space = .indexed, .bits = 4, .key = true },
        .{ .name = "g_noise.gif", .tag = .raster, .space = .indexed, .bits = 8 },
        .{ .name = "b1.bmp", .tag = .raster, .space = .indexed, .bits = 1, .dpi = 72 },
        .{ .name = "b4_rle.bmp", .tag = .raster, .space = .indexed, .bits = 4 },
        .{ .name = "b24_topdown.bmp", .tag = .raster, .space = .rgb, .dpi = 300 },
        .{ .name = "b32_bgrx.bmp", .tag = .raster, .space = .rgb },
        .{ .name = "b32_alpha.bmp", .tag = .raster, .space = .rgb, .alpha = true },
        .{ .name = "b_png.bmp", .tag = .file },
        .{ .name = "t_pal4.tif", .tag = .raster, .space = .indexed, .bits = 4, .dpi = 150 },
        .{ .name = "t_wiz_big.tif", .tag = .raster, .space = .gray },
        .{ .name = "t_cmyk.tif", .tag = .raster, .space = .cmyk },
        .{ .name = "t_tiles_rgba.tif", .tag = .raster, .space = .rgb, .alpha = true },
        .{ .name = "t_g4.tif", .tag = .fax },
        .{ .name = "t_g3_fill2.tif", .tag = .fax },
        .{ .name = "t_g4_rot180.tif", .tag = .raster, .space = .gray, .bits = 1 },
        .{ .name = "t_jpeg.tif", .tag = .jpeg },
        .{ .name = "t_jpeg_strips.tif", .tag = .raster, .space = .gray },
    };
    for (wants) |want| {
        errdefer std.debug.print("{s}\n", .{want.name});
        const bytes = try dir.readFileAlloc(testing.io, want.name, a, .unlimited);
        const d = try decode(a, bytes);
        try testing.expectEqual(want.tag, std.meta.activeTag(d.image));
        if (want.dpi) |dpi| try testing.expectApproxEqAbs(dpi, d.dpi.?[0], 0.1);
        if (d.image != .raster) continue;
        const r = d.image.raster;
        try testing.expectEqual(want.space, r.space);
        try testing.expectEqual(want.bits, r.bits);
        try testing.expectEqual(want.key, r.key != null);
        try testing.expectEqual(want.alpha, r.alpha != null);
    }
}

test "truncated and corrupted fixtures fail cleanly or decode" {
    const gpa = testing.allocator;
    var dir = std.Io.Dir.cwd().openDir(testing.io, fixture_dir, .{}) catch return error.SkipZigTest;
    defer dir.close(testing.io);
    const manifest = try dir.readFileAlloc(testing.io, "manifest.txt", gpa, .unlimited);
    defer gpa.free(manifest);
    var lines = std.mem.tokenizeScalar(u8, manifest, '\n');
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    while (lines.next()) |line| {
        const name = line[0..std.mem.indexOfScalar(u8, line, ' ').?];
        const bytes = try dir.readFileAlloc(testing.io, name, gpa, .unlimited);
        defer gpa.free(bytes);
        const copy = try gpa.dupe(u8, bytes);
        defer gpa.free(copy);
        // Every 7th length, then random bytes changed.
        var n: usize = 0;
        while (n < bytes.len) : (n += 7) try expectClean(bytes[0..n]);
        for (0..64) |_| {
            @memcpy(copy, bytes);
            for (0..1 + rand.uintLessThan(usize, 4)) |_| copy[rand.uintLessThan(usize, copy.len)] = rand.int(u8);
            try expectClean(copy);
        }
    }
}

fn expectClean(bytes: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    if (decode(arena.allocator(), bytes)) |_| {} else |err| switch (err) {
        error.InvalidImage, error.UnsupportedImageFormat, error.ImageTooLarge => {},
        error.OutOfMemory => return err,
    }
}
