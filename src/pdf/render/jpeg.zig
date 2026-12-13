//! JPEG decoder for DCTDecode image streams (ISO/IEC 10918-1).
//!
//! Decodes baseline and extended sequential (SOF0, SOF1) and progressive
//! (SOF2) Huffman-coded images with 8-bit samples: 1, 3 or 4 components,
//! sampling factors 1 to 4, interleaved and non-interleaved scans,
//! successive approximation, restart intervals and DNL. Arithmetic coding,
//! lossless, hierarchical and 12-bit images return error.Unsupported.
//!
//! Pixels follow libjpeg's defaults: the accurate integer IDCT, smooth
//! ("fancy") triangular chroma upsampling and libjpeg's fixed-point YCbCr
//! conversion. Complete images come out identical to libjpeg-turbo's, and
//! so to ImageMagick's and most viewers'. Truncated progressive images
//! differ slightly, as libjpeg smooths blocks whose coefficients are still
//! coarse and this decoder does not.
//!
//! The input comes from untrusted PDFs, so decoding is lenient and
//! bounded. Junk before SOI, fill bytes and a missing EOI are accepted.
//! Once a valid frame header has been read, corrupt or truncated entropy
//! data and bad segments end decoding quietly: the image is returned as
//! decoded so far, with blocks that were never reached left mid-gray.
//! Scans whose header makes no sense are skipped. Scans that need Huffman
//! tables the file never defines use the standard tables of Annex K
//! (Motion JPEG frames omit them).
//!
//! Colour follows the PDF DCTDecode filter. Three components are converted
//! from YCbCr to RGB, and four from YCCK to CMYK, when the Adobe APP14
//! marker's transform code says so; without the marker the caller's
//! /ColorTransform decides, and without that three-component images are
//! converted unless their component ids are 'R', 'G', 'B'. CMYK is
//! returned as stored: Adobe applications store it inverted and their
//! PDFs carry a /Decode array that undoes that, so the caller applies
//! /Decode instead of this module guessing.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidJpeg, Unsupported, ImageTooLarge } || Allocator.Error;

pub const Options = struct {
    /// Frames with more pixels (width × height) return error.ImageTooLarge
    /// before anything large is allocated, and so do frames larger than
    /// their data could describe (see `samples_per_byte`). Decoding needs
    /// about 2 bytes per pixel and full-resolution component, 4 for
    /// progressive images.
    max_pixels: u64 = 1 << 28,
    /// PDF /DecodeParms /ColorTransform: null = automatic, 0 = keep the
    /// stored values, 1 = convert YCbCr to RGB or YCCK to CMYK. An Adobe
    /// APP14 marker in the data overrides it, as ISO 32000-1 7.4.8 requires.
    color_transform: ?u1 = null,
};

pub const Image = struct {
    width: u32,
    height: u32,
    /// 1 = gray, 3 = RGB (or untransformed 3-component), 4 = CMYK as
    /// stored (YCCK converted).
    components: u8,
    /// Interleaved 8-bit samples, width * height * components bytes, top
    /// row first.
    data: []u8,
    /// Adobe APP14 transform code, null without the marker.
    adobe_transform: ?u8 = null,

    pub fn deinit(img: *Image, gpa: Allocator) void {
        gpa.free(img.data);
        img.* = undefined;
    }
};

/// Frame size and component count from the header.
pub const Info = struct {
    width: u32,
    height: u32,
    components: u8,
};

/// Reads the frame header only, without decoding.
pub fn info(bytes: []const u8) Error!Info {
    var pos = try findSoi(bytes);
    while (nextMarker(bytes, &pos)) |m| {
        if (isStandalone(m)) {
            if (m == 0xD9) break;
            continue;
        }
        const body = segmentBody(bytes, &pos) orelse break;
        if (isFrame(m)) {
            const fh = try parseFrameHeader(m, body, bytes, pos);
            return .{ .width = fh.width, .height = fh.height, .components = fh.ncomp };
        }
        if (m == 0xDA) break;
    }
    return error.InvalidJpeg;
}

/// Decodes a JPEG image. The result owns `data`; free it with `deinit`.
pub fn decode(gpa: Allocator, bytes: []const u8, opts: Options) Error!Image {
    var d: Decoder = .{ .gpa = gpa, .bytes = bytes, .opts = opts };
    defer d.deinit();
    try d.readSegments();
    return d.render();
}

/// Natural (row-major) index of the k-th coefficient in zigzag order. The
/// 16 extra entries absorb run lengths that overshoot the block in corrupt
/// data, the way libjpeg does.
const zigzag = [80]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
    63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63,
};

/// Scans beyond this are ignored: each one may revisit every block, and
/// real progressive files use a few dozen at most.
const max_scans = 256;

/// Component samples (of all components, padded to whole MCUs) a frame
/// may have per byte of input, beyond `min_data_samples`. Every block a
/// scan reaches costs at least one bit of entropy-coded data (its DC code,
/// or a sequential block's DC and end-of-block codes), so n bytes reach at
/// most 8n blocks of 64 samples: 512 per byte, here with a margin. A
/// larger frame would be mostly the mid-gray of blocks never reached, yet
/// allocated in full: a few hundred bytes could ask for gigabytes.
const samples_per_byte = 1024;
/// Frames up to this many samples are accepted whatever the size of the
/// data.
const min_data_samples = 1 << 22;

// Markers

fn be16(b: []const u8, i: usize) u16 {
    return @as(u16, b[i]) << 8 | b[i + 1];
}

fn findSoi(bytes: []const u8) Error!usize {
    const i = std.mem.indexOf(u8, bytes, "\xFF\xD8") orelse return error.InvalidJpeg;
    return i + 2;
}

/// The next marker code at or after `pos.*`, skipping junk, fill bytes and
/// stuffed zeros; `pos.*` is left just after it. Null at the end of data.
fn nextMarker(bytes: []const u8, pos: *usize) ?u8 {
    var p = pos.*;
    while (p + 1 < bytes.len) : (p += 1) {
        if (bytes[p] != 0xFF) continue;
        const m = bytes[p + 1];
        if (m == 0xFF or m == 0x00) continue;
        pos.* = p + 2;
        return m;
    }
    pos.* = bytes.len;
    return null;
}

/// Markers without a length field: SOI, EOI, RSTn and TEM.
fn isStandalone(m: u8) bool {
    return m == 0xD8 or m == 0xD9 or m == 0x01 or (m >= 0xD0 and m <= 0xD7);
}

/// Start-of-frame markers of every coding process (not DHT, JPG or DAC).
fn isFrame(m: u8) bool {
    return switch (m) {
        0xC0...0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => true,
        else => false,
    };
}

/// The body of the segment whose length field is at `pos.*`, clipped to the
/// data, and advances `pos.*` past it. Null when the length is unreadable.
fn segmentBody(bytes: []const u8, pos: *usize) ?[]const u8 {
    const p = pos.*;
    if (p + 2 > bytes.len) return null;
    const len = be16(bytes, p);
    if (len < 2) return null;
    const end = @min(p + len, bytes.len);
    pos.* = end;
    return bytes[p + 2 .. end];
}

const FrameHeader = struct {
    progressive: bool,
    width: u32,
    height: u32,
    ncomp: u8,
    ids: [4]u8 = @splat(0),
    h: [4]u8 = @splat(1),
    v: [4]u8 = @splat(1),
    tq: [4]u8 = @splat(0),
};

/// Parses an SOFn body. `after` is where the segment ends, for the DNL
/// search when the height is given as 0.
fn parseFrameHeader(m: u8, body: []const u8, bytes: []const u8, after: usize) Error!FrameHeader {
    const progressive = switch (m) {
        0xC0, 0xC1 => false,
        0xC2 => true,
        else => return error.Unsupported, // lossless, hierarchical, arithmetic
    };
    if (body.len < 6) return error.InvalidJpeg;
    if (body[0] != 8) return if (body[0] == 12) error.Unsupported else error.InvalidJpeg;
    var fh: FrameHeader = .{
        .progressive = progressive,
        .height = be16(body, 1),
        .width = be16(body, 3),
        .ncomp = body[5],
    };
    if (fh.width == 0 or fh.ncomp == 0) return error.InvalidJpeg;
    if (fh.ncomp == 2 or fh.ncomp > 4) return error.Unsupported;
    if (body.len < 6 + 3 * @as(usize, fh.ncomp)) return error.InvalidJpeg;
    for (0..fh.ncomp) |i| {
        const c = body[6 + 3 * i ..][0..3];
        fh.ids[i] = c[0];
        fh.h[i] = c[1] >> 4;
        fh.v[i] = c[1] & 15;
        fh.tq[i] = c[2];
        if (fh.h[i] < 1 or fh.h[i] > 4 or fh.v[i] < 1 or fh.v[i] > 4 or fh.tq[i] > 3) return error.InvalidJpeg;
    }
    if (fh.height == 0) fh.height = findDnl(bytes, after) orelse return error.InvalidJpeg;
    return fh;
}

/// The height from a DNL segment (which follows the first scan) when the
/// frame header leaves it 0. Entropy-coded data never contains FF DC.
fn findDnl(bytes: []const u8, from: usize) ?u32 {
    var p = from;
    while (p + 6 <= bytes.len) : (p += 1) {
        if (bytes[p] == 0xFF and bytes[p + 1] == 0xDC and be16(bytes, p + 2) == 4) {
            const h = be16(bytes, p + 4);
            return if (h == 0) null else h;
        }
    }
    return null;
}

// Huffman decoding

const fast_bits = 9;

const Huffman = struct {
    /// For every 9-bit prefix that starts with a code of at most 9 bits:
    /// (code length << 8) | symbol. 0 sends longer codes to the slow path.
    fast: [1 << fast_bits]u16,
    /// Largest code of each length, -1 when there are none.
    maxcode: [17]i32,
    /// Added to a code of each length to index `vals`.
    valoff: [17]i32,
    vals: [256]u8,

    /// Builds the canonical code. Codes that would not fit in their length
    /// (a corrupt table) are left out rather than rejected.
    fn init(counts: *const [16]u8, symbols: []const u8) Huffman {
        var t: Huffman = .{ .fast = @splat(0), .maxcode = @splat(-1), .valoff = @splat(0), .vals = @splat(0) };
        @memcpy(t.vals[0..symbols.len], symbols);
        var code: u32 = 0;
        var k: u32 = 0;
        for (1..17) |l| {
            t.valoff[l] = @as(i32, @intCast(k)) - @as(i32, @intCast(code));
            var n: u32 = counts[l - 1];
            while (n > 0 and code < (@as(u32, 1) << @intCast(l)) and k < symbols.len) : (n -= 1) {
                if (l <= fast_bits) {
                    const shift: u5 = @intCast(fast_bits - l);
                    const start = code << shift;
                    const entry: u16 = @intCast(l << 8 | symbols[k]);
                    @memset(t.fast[start .. start + (@as(u32, 1) << shift)], entry);
                }
                t.maxcode[l] = @intCast(code);
                code += 1;
                k += 1;
            }
            code <<= 1;
        }
        return t;
    }
};

// The standard tables of Annex K.3, for scans that reference undefined ones.
const std_dc_counts = [2][16]u8{
    .{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 },
    .{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 },
};
const std_dc_symbols = [12]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };
const std_ac_counts = [2][16]u8{
    .{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d },
    .{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77 },
};
const std_ac_symbols = [2][162]u8{
    .{
        0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
        0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
        0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
        0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
        0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
        0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
        0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
        0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
        0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
        0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
        0xf9, 0xfa,
    },
    .{
        0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
        0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
        0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
        0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
        0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
        0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
        0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
        0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
        0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
        0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
        0xf9, 0xfa,
    },
};

/// Reads entropy-coded data MSB first, removing stuffed zeros. At a marker
/// or the end of data it supplies zero bits and counts them in `pad`, so a
/// scan that runs past its data can be detected and stopped.
const BitReader = struct {
    data: []const u8,
    pos: usize,
    /// Valid bits are the top `n` bits.
    acc: u64 = 0,
    n: u32 = 0,
    /// Zero bits appended after the data ended, at the bottom of `acc`.
    pad: u32 = 0,
    stopped: bool = false,

    fn fill(br: *BitReader) void {
        while (br.n <= 56) {
            var byte: u8 = 0;
            if (!br.stopped and br.pos < br.data.len) {
                byte = br.data[br.pos];
                if (byte != 0xFF) {
                    br.pos += 1;
                } else if (br.pos + 1 < br.data.len and br.data[br.pos + 1] == 0) {
                    br.pos += 2;
                } else {
                    br.stopped = true;
                    byte = 0;
                }
            } else br.stopped = true;
            if (br.stopped) br.pad += 8;
            br.acc |= @as(u64, byte) << @intCast(56 - br.n);
            br.n += 8;
        }
    }

    /// Makes at least 32 bits available: one Huffman code plus its extra bits.
    inline fn ensure(br: *BitReader) void {
        if (br.n < 32) br.fill();
    }

    inline fn skip(br: *BitReader, k: u32) void {
        br.acc <<= @intCast(k);
        br.n -= k;
    }

    /// `k` (1..16) bits as an unsigned number; needs `ensure` first.
    inline fn get(br: *BitReader, k: u32) u32 {
        const v: u32 = @intCast(br.acc >> @intCast(64 - k));
        br.skip(k);
        return v;
    }

    /// One bit, filling as needed.
    inline fn bit(br: *BitReader) u32 {
        if (br.n == 0) br.fill();
        return br.get(1);
    }

    /// `k` (1..16) bits as a signed coefficient value (F.2.2.1 EXTEND).
    inline fn extend(br: *BitReader, k: u32) i32 {
        const v = br.get(k);
        const vi: i32 = @intCast(v);
        return if (v < (@as(u32, 1) << @intCast(k - 1))) vi - (@as(i32, 1) << @intCast(k)) + 1 else vi;
    }

    /// Decodes one symbol; needs `ensure` first. An invalid code yields 0
    /// (DC difference 0 or end of block), as libjpeg does.
    fn decode(br: *BitReader, t: *const Huffman) u8 {
        const e = t.fast[@intCast(br.acc >> (64 - fast_bits))];
        if (e != 0) {
            br.skip(e >> 8);
            return @truncate(e);
        }
        var l: u32 = fast_bits + 1;
        while (l <= 16) : (l += 1) {
            const code: i32 = @intCast(br.acc >> @intCast(64 - l));
            if (code <= t.maxcode[l]) {
                br.skip(l);
                const i = code + t.valoff[l];
                return if (i >= 0 and i < 256) t.vals[@intCast(i)] else 0;
            }
        }
        br.skip(16);
        return 0;
    }

    /// True once the decoder has consumed bits that were not in the data.
    inline fn overrun(br: *const BitReader) bool {
        return br.n < br.pad;
    }

    /// Drops buffered bits and moves past the next RSTn marker, skipping
    /// junk before it. False when another marker or the end comes first.
    fn restart(br: *BitReader) bool {
        br.acc = 0;
        br.n = 0;
        br.pad = 0;
        br.stopped = false;
        var p = br.pos;
        while (p + 1 < br.data.len) : (p += 1) {
            if (br.data[p] != 0xFF) continue;
            const m = br.data[p + 1];
            if (m >= 0xD0 and m <= 0xD7) {
                br.pos = p + 2;
                return true;
            }
            if (m == 0x00 or m == 0xFF) continue;
            br.pos = p;
            return false;
        }
        br.pos = br.data.len;
        return false;
    }
};

// Frame and scans

const Component = struct {
    id: u8,
    h: u8,
    v: u8,
    tq: u8,
    /// Size of the downsampled component in samples.
    width: u32,
    height: u32,
    /// Blocks holding those samples (non-interleaved scans cover these).
    bw: u32,
    bh: u32,
    /// Plane geometry, padded to whole MCUs.
    stride: usize,
    rows: usize,
    plane: []u8 = &.{},
    /// Progressive only: 64 coefficients per block in zigzag order,
    /// stride / 8 blocks per row.
    coefs: []i16 = &.{},
    /// Dequantisation table in natural order, latched at the component's
    /// first scan.
    quant: [64]i32 = @splat(0),
    has_quant: bool = false,
    pred: i32 = 0,
};

const Frame = struct {
    progressive: bool,
    width: u32,
    height: u32,
    ncomp: u8,
    comps: [4]Component,
    hmax: u8,
    vmax: u8,
    mcux: u32,
    mcuy: u32,
};

const ScanComp = struct {
    ci: u8,
    td: u8,
    ta: u8,
};

const Kind = enum { sequential, dc_first, dc_refine, ac_first, ac_refine };

const ScanState = struct {
    br: *BitReader,
    ss: u32,
    se: u32,
    al: u4,
    eobrun: u32 = 0,
    /// ac_refine: coefficients Ss..Se of a zigzag-ordered block.
    band: @Vector(64, bool) = @splat(false),
};

const Decoder = struct {
    gpa: Allocator,
    bytes: []const u8,
    opts: Options,
    /// Quantisation tables in natural order.
    qt: [4][64]u16 = @splat(@splat(0)),
    qt_set: [4]bool = @splat(false),
    /// [0] DC tables, [1] AC tables.
    huff: [2][4]Huffman = undefined,
    huff_set: [2][4]bool = @splat(@splat(false)),
    frame: ?Frame = null,
    restart_interval: u16 = 0,
    adobe: ?u8 = null,
    scans: u32 = 0,

    fn deinit(d: *Decoder) void {
        const f = &(d.frame orelse return);
        for (f.comps[0..f.ncomp]) |*c| {
            d.gpa.free(c.plane);
            d.gpa.free(c.coefs);
        }
    }

    /// Walks the marker segments, decoding scans as they come. Problems
    /// after the frame header end decoding without an error.
    fn readSegments(d: *Decoder) Error!void {
        var pos = try findSoi(d.bytes);
        while (nextMarker(d.bytes, &pos)) |m| {
            if (isStandalone(m)) {
                if (m == 0xD9) break;
                continue;
            }
            const body = segmentBody(d.bytes, &pos) orelse break;
            d.segment(m, body, &pos) catch |err| switch (err) {
                error.InvalidJpeg => if (d.frame != null) break else return err,
                else => return err,
            };
        }
        if (d.frame == null) return error.InvalidJpeg;
    }

    fn segment(d: *Decoder, m: u8, body: []const u8, pos: *usize) Error!void {
        switch (m) {
            0xC4 => try d.readDht(body),
            0xDB => try d.readDqt(body),
            0xDD => {
                if (body.len < 2) return error.InvalidJpeg;
                d.restart_interval = be16(body, 0);
            },
            0xEE => if (body.len >= 12 and std.mem.eql(u8, body[0..5], "Adobe")) {
                d.adobe = body[11];
            },
            0xDA => try d.readScan(body, pos),
            else => if (isFrame(m)) try d.readFrame(m, body, pos.*),
        }
    }

    fn readDqt(d: *Decoder, body: []const u8) Error!void {
        var p: usize = 0;
        while (p < body.len) {
            const pq = body[p] >> 4;
            const tq = body[p] & 15;
            p += 1;
            if (tq > 3 or pq > 1) return error.InvalidJpeg;
            const n: usize = if (pq == 0) 64 else 128;
            if (body.len - p < n) return error.InvalidJpeg;
            for (0..64) |k| {
                d.qt[tq][zigzag[k]] = if (pq == 0) body[p + k] else be16(body, p + 2 * k);
            }
            d.qt_set[tq] = true;
            p += n;
        }
    }

    fn readDht(d: *Decoder, body: []const u8) Error!void {
        var p: usize = 0;
        while (p < body.len) {
            if (body.len - p < 17) return error.InvalidJpeg;
            const tc = body[p] >> 4;
            const th = body[p] & 15;
            if (tc > 1 or th > 3) return error.InvalidJpeg;
            const counts = body[p + 1 ..][0..16];
            var total: usize = 0;
            for (counts) |n| total += n;
            if (total > 256 or body.len - p - 17 < total) return error.InvalidJpeg;
            d.huff[tc][th] = .init(counts, body[p + 17 ..][0..total]);
            d.huff_set[tc][th] = true;
            p += 17 + total;
        }
    }

    /// Makes sure Huffman table `idx` of `class` (0 DC, 1 AC) exists,
    /// falling back to the standard luminance or chrominance table.
    fn ensureTable(d: *Decoder, class: u1, idx: u8) void {
        if (d.huff_set[class][idx]) return;
        const which = idx & 1;
        d.huff[class][idx] = if (class == 0)
            .init(&std_dc_counts[which], &std_dc_symbols)
        else
            .init(&std_ac_counts[which], &std_ac_symbols[which]);
        d.huff_set[class][idx] = true;
    }

    fn readFrame(d: *Decoder, m: u8, body: []const u8, after: usize) Error!void {
        if (d.frame != null) return error.InvalidJpeg; // a second frame ends the image
        const fh = try parseFrameHeader(m, body, d.bytes, after);
        if (@as(u64, fh.width) * fh.height > d.opts.max_pixels) return error.ImageTooLarge;
        var hmax: u8 = 1;
        var vmax: u8 = 1;
        for (0..fh.ncomp) |i| {
            hmax = @max(hmax, fh.h[i]);
            vmax = @max(vmax, fh.v[i]);
        }
        const mcux = std.math.divCeil(u32, fh.width, 8 * @as(u32, hmax)) catch unreachable;
        const mcuy = std.math.divCeil(u32, fh.height, 8 * @as(u32, vmax)) catch unreachable;
        var samples: u64 = 0;
        for (0..fh.ncomp) |i| samples += @as(u64, mcux) * fh.h[i] * 8 * (@as(u64, mcuy) * fh.v[i] * 8);
        if (samples > @max(min_data_samples, @as(u64, d.bytes.len) *| samples_per_byte)) return error.ImageTooLarge;
        d.frame = .{
            .progressive = fh.progressive,
            .width = fh.width,
            .height = fh.height,
            .ncomp = fh.ncomp,
            .comps = undefined,
            .hmax = hmax,
            .vmax = vmax,
            .mcux = mcux,
            .mcuy = mcuy,
        };
        const f = &d.frame.?;
        for (0..fh.ncomp) |i| {
            const cw = std.math.divCeil(u32, fh.width * @as(u32, fh.h[i]), hmax) catch unreachable;
            const ch = std.math.divCeil(u32, fh.height * @as(u32, fh.v[i]), vmax) catch unreachable;
            f.comps[i] = .{
                .id = fh.ids[i],
                .h = fh.h[i],
                .v = fh.v[i],
                .tq = fh.tq[i],
                .width = cw,
                .height = ch,
                .bw = (cw + 7) / 8,
                .bh = (ch + 7) / 8,
                .stride = @as(usize, mcux) * fh.h[i] * 8,
                .rows = @as(usize, mcuy) * fh.v[i] * 8,
            };
        }
        // The planes (sequential) or coefficients (progressive) of a
        // component are allocated at its first scan (`allocComponent`).
    }

    /// The buffer a component's scans decode into, allocated at its first
    /// scan: a component without scans costs nothing until `render`, which
    /// gives it a single mid-gray row.
    fn allocComponent(d: *Decoder, f: *const Frame, c: *Component) Allocator.Error!void {
        if (f.progressive) {
            if (c.coefs.len > 0) return;
            c.coefs = try d.gpa.alloc(i16, c.stride * c.rows);
            @memset(c.coefs, 0);
        } else {
            if (c.plane.len > 0) return;
            c.plane = try d.gpa.alloc(u8, c.stride * c.rows);
            @memset(c.plane, 128);
        }
    }

    /// Parses a scan header and decodes the entropy-coded data after it,
    /// leaving `pos.*` where the data ends.
    fn readScan(d: *Decoder, body: []const u8, pos: *usize) Error!void {
        const f = if (d.frame) |*f| f else return error.InvalidJpeg;
        d.scans += 1;
        if (d.scans > max_scans) return error.InvalidJpeg;
        if (body.len < 1) return;
        const ns = body[0];
        if (ns == 0 or ns > 4 or body.len < 4 + 2 * @as(usize, ns)) return;
        var comps: [4]ScanComp = undefined;
        var used: [4]bool = @splat(false);
        for (0..ns) |i| {
            const id = body[1 + 2 * i];
            const tables = body[2 + 2 * i];
            // The first unused component with that id, so duplicate ids
            // still map one to one.
            const ci = for (0..f.ncomp) |k| {
                if (!used[k] and f.comps[k].id == id) break k;
            } else return;
            used[ci] = true;
            comps[i] = .{ .ci = @intCast(ci), .td = tables >> 4, .ta = tables & 15 };
            if (comps[i].td > 3 or comps[i].ta > 3) return;
        }
        const p = 1 + 2 * @as(usize, ns);
        const ss = body[p];
        var se = body[p + 1];
        const ah = body[p + 2] >> 4;
        const al = body[p + 2] & 15;
        const kind: Kind = blk: {
            if (!f.progressive) break :blk .sequential;
            if (ah > 13 or al > 13) return;
            if (ss == 0) break :blk if (ah == 0) .dc_first else .dc_refine;
            se = @min(se, 63);
            if (ns != 1 or ss > se) return;
            break :blk if (ah == 0) .ac_first else .ac_refine;
        };
        for (comps[0..ns]) |s| {
            const c = &f.comps[s.ci];
            if (!c.has_quant) {
                if (!d.qt_set[c.tq]) return error.InvalidJpeg;
                for (0..64) |k| c.quant[k] = d.qt[c.tq][k];
                c.has_quant = true;
            }
            switch (kind) {
                .sequential => {
                    d.ensureTable(0, s.td);
                    d.ensureTable(1, s.ta);
                },
                .dc_first => d.ensureTable(0, s.td),
                .ac_first, .ac_refine => d.ensureTable(1, s.ta),
                .dc_refine => {},
            }
        }
        for (comps[0..ns]) |s| try d.allocComponent(f, &f.comps[s.ci]);
        var br: BitReader = .{ .data = d.bytes, .pos = pos.* };
        var st: ScanState = .{ .br = &br, .ss = ss, .se = se, .al = @intCast(al) };
        if (kind == .ac_refine) {
            var band: [64]bool = undefined;
            for (&band, 0..) |*b, k| b.* = k >= ss and k <= se;
            st.band = band;
        }
        switch (kind) {
            inline else => |k| d.decodeScan(f, comps[0..ns], &st, k),
        }
        pos.* = br.pos;
    }

    /// Runs the MCUs of one scan, handling restart intervals. Decoding
    /// stops at the first MCU that needed bits past the data (resuming at
    /// the next restart marker, if any); the blocks after it keep what
    /// earlier scans gave them.
    fn decodeScan(d: *Decoder, f: *Frame, sc: []const ScanComp, st: *ScanState, comptime kind: Kind) void {
        const br = st.br;
        const single = sc.len == 1;
        const first = &f.comps[sc[0].ci];
        // A single-component scan covers just that component's blocks.
        const mx: u32 = if (single) first.bw else f.mcux;
        const my: u32 = if (single) first.bh else f.mcuy;
        const total = @as(u64, mx) * my;
        const ri: u64 = d.restart_interval;
        for (sc) |s| f.comps[s.ci].pred = 0;
        var mcu: u64 = 0;
        while (true) {
            const end = if (ri != 0) @min(total, mcu + ri) else total;
            var x: u32 = @intCast(mcu % mx);
            var y: u32 = @intCast(mcu / mx);
            while (mcu < end) {
                if (single) {
                    d.block(kind, st, sc[0], first, x, y);
                } else {
                    for (sc) |s| {
                        const c = &f.comps[s.ci];
                        for (0..c.v) |v| {
                            for (0..c.h) |h| {
                                d.block(kind, st, s, c, x * c.h + @as(u32, @intCast(h)), y * c.v + @as(u32, @intCast(v)));
                            }
                        }
                    }
                }
                mcu += 1;
                x += 1;
                if (x == mx) {
                    x = 0;
                    y += 1;
                }
                if (br.overrun()) break;
            }
            if (ri == 0 or end >= total) break;
            mcu = end;
            if (!br.restart()) break;
            st.eobrun = 0;
            for (sc) |s| f.comps[s.ci].pred = 0;
        }
    }

    inline fn block(d: *Decoder, comptime kind: Kind, st: *ScanState, s: ScanComp, c: *Component, bx: u32, by: u32) void {
        if (kind == .sequential) {
            const off = @as(usize, by) * 8 * c.stride + @as(usize, bx) * 8;
            decodeSequential(st.br, c, &d.huff[0][s.td], &d.huff[1][s.ta], c.plane[off..], c.stride);
            return;
        }
        const off = (@as(usize, by) * (c.stride / 8) + bx) * 64;
        const coefs = c.coefs[off..][0..64];
        switch (kind) {
            .dc_first => dcFirst(st, c, &d.huff[0][s.td], coefs),
            .dc_refine => dcRefine(st, coefs),
            .ac_first => acFirst(st, &d.huff[1][s.ta], coefs),
            .ac_refine => acRefine(st, &d.huff[1][s.ta], coefs),
            .sequential => unreachable,
        }
    }

    fn render(d: *Decoder) Error!Image {
        const f = &d.frame.?;
        const gpa = d.gpa;
        for (f.comps[0..f.ncomp]) |*c| {
            if (f.progressive and c.coefs.len > 0) {
                c.plane = try gpa.alloc(u8, c.stride * c.rows);
                @memset(c.plane, 128);
                idctCoefficients(c);
                gpa.free(c.coefs);
                c.coefs = &.{};
            } else if (c.plane.len == 0) {
                // No scan reached this component: every row is the same
                // mid-gray row (stride 0), as wide as the widest row read.
                c.plane = try gpa.alloc(u8, f.width);
                @memset(c.plane, 128);
                c.stride = 0;
            }
        }
        const w: usize = f.width;
        const nc: usize = f.ncomp;
        const out = try gpa.alloc(u8, w * f.height * nc);
        errdefer gpa.free(out);

        var ups: [4]Upsampler = undefined;
        var max_cw: usize = 0;
        for (f.comps[0..nc], 0..) |*c, i| {
            ups[i] = .init(f, c);
            max_cw = @max(max_cw, c.width);
        }
        const rowbuf = try gpa.alloc(u8, (w + 2) * nc);
        defer gpa.free(rowbuf);
        const colsum = try gpa.alloc(u16, max_cw);
        defer gpa.free(colsum);
        var xmaps: [4][]u32 = @splat(&.{});
        defer for (xmaps) |m| gpa.free(m);
        for (ups[0..nc], 0..) |*u, i| {
            if (u.method != .generic) continue;
            xmaps[i] = try gpa.alloc(u32, w);
            for (xmaps[i], 0..) |*xm, x| xm.* = @intCast(x * u.comp.h / f.hmax);
            u.xmap = xmaps[i];
        }

        const transform = d.wantTransform(f);
        for (0..f.height) |y| {
            var rows: [4][]const u8 = undefined;
            for (ups[0..nc], 0..) |*u, i| rows[i] = u.row(f, y, rowbuf[i * (w + 2) ..][0 .. w + 2], colsum);
            convertRow(nc, transform, &rows, out[y * w * nc ..][0 .. w * nc]);
        }
        return .{
            .width = f.width,
            .height = f.height,
            .components = f.ncomp,
            .data = out,
            .adobe_transform = d.adobe,
        };
    }

    fn wantTransform(d: *const Decoder, f: *const Frame) bool {
        if (f.ncomp < 3) return false;
        if (d.adobe) |t| return t != 0;
        if (d.opts.color_transform) |ct| return ct == 1;
        if (f.ncomp == 4) return false;
        return !(f.comps[0].id == 'R' and f.comps[1].id == 'G' and f.comps[2].id == 'B');
    }
};

// Block decoding

/// Decodes one sequential block and writes its samples straight into the
/// component plane.
fn decodeSequential(br: *BitReader, c: *Component, dc: *const Huffman, ac: *const Huffman, out: []u8, stride: usize) void {
    var blk: [64]i32 = @splat(0);
    br.ensure();
    const t = br.decode(dc);
    if (t != 0) c.pred +%= br.extend(@min(t, 16));
    blk[0] = c.pred *% c.quant[0];
    var k: u32 = 1;
    var any_ac = false;
    while (k < 64) {
        br.ensure();
        const rs = br.decode(ac);
        const r = rs >> 4;
        const s = rs & 15;
        if (s == 0) {
            if (r != 15) break;
            k += 16;
            continue;
        }
        k += r;
        const z = zigzag[k];
        blk[z] = br.extend(s) *% c.quant[z];
        any_ac = true;
        k += 1;
    }
    if (any_ac) idct(&blk, out, stride) else idctDc(blk[0], out, stride);
}

fn dcFirst(st: *ScanState, c: *Component, dc: *const Huffman, coefs: *[64]i16) void {
    const br = st.br;
    br.ensure();
    const t = br.decode(dc);
    if (t != 0) c.pred +%= br.extend(@min(t, 16));
    coefs[0] = @truncate(c.pred *% (@as(i32, 1) << st.al));
}

fn dcRefine(st: *ScanState, coefs: *[64]i16) void {
    if (st.br.bit() != 0) coefs[0] |= @as(i16, 1) << st.al;
}

fn acFirst(st: *ScanState, ac: *const Huffman, coefs: *[64]i16) void {
    if (st.eobrun > 0) {
        st.eobrun -= 1;
        return;
    }
    const br = st.br;
    var k = st.ss;
    while (k <= st.se) {
        br.ensure();
        const rs = br.decode(ac);
        const r: u32 = rs >> 4;
        const s = rs & 15;
        if (s == 0) {
            if (r < 15) {
                st.eobrun = (@as(u32, 1) << @intCast(r)) - 1;
                if (r > 0) st.eobrun += br.get(r);
                break;
            }
            k += 16;
            continue;
        }
        k += r;
        coefs[@min(k, 63)] = @truncate(br.extend(s) *% (@as(i32, 1) << st.al));
        k += 1;
    }
}

fn acRefine(st: *ScanState, ac: *const Huffman, coefs: *[64]i16) void {
    const br = st.br;
    const p1: i16 = @as(i16, 1) << st.al;
    const m1: i16 = -p1;
    const se = st.se;
    var k = st.ss;
    if (st.eobrun == 0) {
        while (k <= se) : (k += 1) {
            br.ensure();
            const rs = br.decode(ac);
            var r: u32 = rs >> 4;
            const s = rs & 15;
            var value: i16 = 0;
            if (s != 0) {
                // The size of a newly nonzero coefficient is always 1.
                value = if (br.get(1) != 0) p1 else m1;
            } else if (r != 15) {
                st.eobrun = @as(u32, 1) << @intCast(r);
                if (r > 0) st.eobrun += br.get(r);
                break;
            }
            // Skip r zero coefficients, refining the nonzero ones passed.
            while (k <= se) : (k += 1) {
                const coef = &coefs[k];
                if (coef.* != 0) {
                    if (br.bit() != 0 and (coef.* & p1) == 0) coef.* +%= if (coef.* >= 0) p1 else m1;
                } else {
                    if (r == 0) break;
                    r -= 1;
                }
            }
            if (value != 0) coefs[@min(k, 63)] = value;
        }
    }
    if (st.eobrun > 0) {
        // Inside an end-of-band run: only refine the nonzero coefficients.
        const v: @Vector(64, i16) = coefs.*;
        const nonzero = v != @as(@Vector(64, i16), @splat(0));
        const none: @Vector(64, bool) = @splat(false);
        if (k > st.ss or @reduce(.Or, @select(bool, st.band, nonzero, none))) {
            while (k <= se) : (k += 1) {
                const coef = &coefs[k];
                if (coef.* != 0 and br.bit() != 0 and (coef.* & p1) == 0) coef.* +%= if (coef.* >= 0) p1 else m1;
            }
        }
        st.eobrun -= 1;
    }
}

/// Dequantises and transforms the stored coefficients of a progressive
/// component into its plane.
fn idctCoefficients(c: *Component) void {
    if (!c.has_quant) return;
    const bstride = c.stride / 8;
    for (0..c.bh) |by| {
        for (0..c.bw) |bx| {
            const src = c.coefs[(by * bstride + bx) * 64 ..][0..64];
            const out = c.plane[by * 8 * c.stride + bx * 8 ..];
            var any_ac = false;
            for (src[1..]) |v| any_ac = any_ac or v != 0;
            if (!any_ac) {
                idctDc(@as(i32, src[0]) *% c.quant[0], out, c.stride);
                continue;
            }
            var blk: [64]i32 = undefined;
            for (0..64) |k| {
                const z = zigzag[k];
                blk[z] = @as(i32, src[k]) *% c.quant[z];
            }
            idct(&blk, out, c.stride);
        }
    }
}

// The IDCT, upsampling and colour conversion work on 8 values at a time
// with @Vector, which compiles to SIMD. They do the same integer arithmetic
// as libjpeg, so the results are bit-identical to its scalar code.

const U8x8 = @Vector(8, u8);
const U16x8 = @Vector(8, u16);
const I32x8 = @Vector(8, i32);

fn splat16(v: u16) U16x8 {
    return @splat(v);
}

fn splat32(v: i32) I32x8 {
    return @splat(v);
}

// Inverse DCT: the accurate integer method of libjpeg (jidctint), a
// separable Loeffler-Ligtenberg-Moschytz transform with 13-bit fixed-point
// constants and 2 extra bits of precision between the passes. Arithmetic
// wraps so corrupt coefficients cannot trap; the results are clamped.

const fix_0_298631336: i32 = 2446;
const fix_0_390180644: i32 = 3196;
const fix_0_541196100: i32 = 4433;
const fix_0_765366865: i32 = 6270;
const fix_0_899976223: i32 = 7373;
const fix_1_175875602: i32 = 9633;
const fix_1_501321110: i32 = 12299;
const fix_1_847759065: i32 = 15137;
const fix_1_961570560: i32 = 16069;
const fix_2_053119869: i32 = 16819;
const fix_2_562915447: i32 = 20995;
const fix_3_072711026: i32 = 25172;

inline fn descale(x: i32, comptime n: u5) i32 {
    return (x +% (@as(i32, 1) << (n - 1))) >> n;
}

inline fn clampSample(x: i32) u8 {
    return @intCast(std.math.clamp(x, 0, 255));
}

/// Eight 8-point inverse transforms side by side: vector k holds input k
/// of each. The outputs still carry the fixed-point scale.
inline fn idct1(s: [8]I32x8) [8]I32x8 {
    // Even part.
    const z1 = (s[2] +% s[6]) *% splat32(fix_0_541196100);
    const tmp2 = z1 +% s[6] *% splat32(-fix_1_847759065);
    const tmp3 = z1 +% s[2] *% splat32(fix_0_765366865);
    const tmp0 = (s[0] +% s[4]) *% splat32(8192);
    const tmp1 = (s[0] -% s[4]) *% splat32(8192);
    const tmp10 = tmp0 +% tmp3;
    const tmp13 = tmp0 -% tmp3;
    const tmp11 = tmp1 +% tmp2;
    const tmp12 = tmp1 -% tmp2;
    // Odd part.
    var o0 = s[7];
    var o1 = s[5];
    var o2 = s[3];
    var o3 = s[1];
    var y1 = o0 +% o3;
    var y2 = o1 +% o2;
    var y3 = o0 +% o2;
    var y4 = o1 +% o3;
    const y5 = (y3 +% y4) *% splat32(fix_1_175875602);
    o0 *%= splat32(fix_0_298631336);
    o1 *%= splat32(fix_2_053119869);
    o2 *%= splat32(fix_3_072711026);
    o3 *%= splat32(fix_1_501321110);
    y1 *%= splat32(-fix_0_899976223);
    y2 *%= splat32(-fix_2_562915447);
    y3 *%= splat32(-fix_1_961570560);
    y4 *%= splat32(-fix_0_390180644);
    y3 +%= y5;
    y4 +%= y5;
    o0 +%= y1 +% y3;
    o1 +%= y2 +% y4;
    o2 +%= y2 +% y3;
    o3 +%= y1 +% y4;
    return .{
        tmp10 +% o3, tmp11 +% o2, tmp12 +% o1, tmp13 +% o0,
        tmp13 -% o0, tmp12 -% o1, tmp11 -% o2, tmp10 -% o3,
    };
}

inline fn transpose(m: [8]I32x8) [8]I32x8 {
    var a: [8][8]i32 = undefined;
    for (&a, m) |*row, v| row.* = v;
    var t: [8]I32x8 = undefined;
    for (&t, 0..) |*v, c| {
        var col: [8]i32 = undefined;
        for (&col, a) |*x, row| x.* = row[c];
        v.* = col;
    }
    return t;
}

/// Inverse-transforms a dequantised block (natural order) into 8×8
/// samples at `out` with the given row stride. libjpeg skips all-zero
/// columns and rows; the full computation gives the same values for them.
fn idct(blk: *const [64]i32, out: []u8, stride: usize) void {
    // Pass 1 transforms the columns: vector r holds row r. It keeps 2
    // extra fractional bits.
    var rows: [8]I32x8 = undefined;
    for (&rows, 0..) |*v, r| v.* = blk[r * 8 ..][0..8].*;
    const p1 = idct1(rows);
    var ws: [8]I32x8 = undefined;
    for (&ws, p1) |*w, v| w.* = (v +% splat32(1 << 10)) >> @splat(11);
    // Pass 2 transforms the rows (vector x holds column x), removes the
    // scale and the extra bits, and adds the level shift.
    const p2 = idct1(transpose(ws));
    var cols: [8]I32x8 = undefined;
    for (&cols, p2) |*c, v| {
        const s = ((v +% splat32(1 << 17)) >> @splat(18)) +% splat32(128);
        c.* = @min(@max(s, splat32(0)), splat32(255));
    }
    for (transpose(cols), 0..) |v, r| out[r * stride ..][0..8].* = @as(U8x8, @intCast(v));
}

/// The inverse transform of a block with only a DC coefficient.
fn idctDc(dc: i32, out: []u8, stride: usize) void {
    const v = clampSample(descale(dc *% 4, 5) +% 128);
    for (0..8) |r| @memset(out[r * stride ..][0..8], v);
}

// Upsampling and colour conversion

/// Produces full-resolution rows of one component the way libjpeg's
/// default upsampler does: triangular filters for 2:1 ratios, replication
/// otherwise (including ratios that are not whole numbers).
const Upsampler = struct {
    comp: *const Component,
    method: Method,
    xmap: []const u32 = &.{},

    const Method = enum { full, h2v1, h1v2, h2v2, generic };

    fn init(f: *const Frame, c: *const Component) Upsampler {
        const method: Method = if (c.h == f.hmax and c.v == f.vmax)
            .full
        else if (c.h * 2 == f.hmax and c.v == f.vmax and c.width > 2)
            .h2v1
        else if (c.h == f.hmax and c.v * 2 == f.vmax)
            .h1v2
        else if (c.h * 2 == f.hmax and c.v * 2 == f.vmax and c.width > 2)
            .h2v2
        else
            .generic;
        return .{ .comp = c, .method = method };
    }

    fn row(u: *const Upsampler, f: *const Frame, y: usize, buf: []u8, colsum: []u16) []const u8 {
        const c = u.comp;
        const w = f.width;
        switch (u.method) {
            .full => return c.plane[y * c.stride ..][0..w],
            .h2v1 => fancyH(c.plane[y * c.stride ..][0..c.width], buf),
            .h1v2 => {
                const near, const bias = verticalNeighbour(y, c.height);
                const a = c.plane[(y / 2) * c.stride ..][0..w];
                const b = c.plane[near * c.stride ..][0..w];
                for (buf[0..w], a, b) |*o, va, vb| o.* = @intCast((3 * @as(u16, va) + vb + bias) >> 2);
            },
            .h2v2 => {
                const near, _ = verticalNeighbour(y, c.height);
                const cw = c.width;
                const a = c.plane[(y / 2) * c.stride ..][0..cw];
                const b = c.plane[near * c.stride ..][0..cw];
                for (colsum[0..cw], a, b) |*o, va, vb| o.* = 3 * @as(u16, va) + vb;
                fancyHV(colsum[0..cw], buf);
            },
            .generic => {
                const cy = y * c.v / f.vmax;
                const src = c.plane[cy * c.stride ..][0..c.width];
                for (buf[0..w], u.xmap) |*o, sx| o.* = src[sx];
            },
        }
        return buf[0..w];
    }

    /// For output row y of a 2:1 vertical ratio: the input row that is the
    /// nearer neighbour of its source row (edges replicated) and the
    /// rounding bias libjpeg uses for that row.
    fn verticalNeighbour(y: usize, height: usize) struct { usize, u16 } {
        const cy = y / 2;
        if (y % 2 == 0) return .{ if (cy == 0) 0 else cy - 1, 1 };
        return .{ @min(cy + 1, height - 1), 2 };
    }
};

/// a0 b0 a1 b1 ...
fn interleave2(a: U8x8, b: U8x8) [16]u8 {
    return @shuffle(u8, a, b, [16]i32{ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 });
}

/// Horizontal 2:1 triangular upsampling of `in` (at least 2 samples) into
/// 2 * in.len samples.
fn fancyH(in: []const u8, out: []u8) void {
    const n = in.len;
    out[0] = in[0];
    out[1] = @intCast((3 * @as(u16, in[0]) + in[1] + 2) >> 2);
    var i: usize = 1;
    while (i + 9 <= n) : (i += 8) {
        const prev: U16x8 = @as(U8x8, in[i - 1 ..][0..8].*);
        const cur: U16x8 = @as(U8x8, in[i..][0..8].*);
        const next: U16x8 = @as(U8x8, in[i + 1 ..][0..8].*);
        const three = cur * splat16(3);
        const even = (three + prev + splat16(1)) >> @splat(2);
        const odd = (three + next + splat16(2)) >> @splat(2);
        out[2 * i ..][0..16].* = interleave2(@truncate(even), @truncate(odd));
    }
    while (i < n - 1) : (i += 1) {
        const v = 3 * @as(u16, in[i]);
        out[2 * i] = @intCast((v + in[i - 1] + 1) >> 2);
        out[2 * i + 1] = @intCast((v + in[i + 1] + 2) >> 2);
    }
    const v = 3 * @as(u16, in[n - 1]);
    out[2 * n - 2] = @intCast((v + in[n - 2] + 1) >> 2);
    out[2 * n - 1] = in[n - 1];
}

/// The horizontal step of 2:1 × 2:1 triangular upsampling, from column
/// sums 3 × nearer row + farther row (at least 2 of them).
fn fancyHV(cs: []const u16, out: []u8) void {
    const n = cs.len;
    out[0] = @intCast((cs[0] * 4 + 8) >> 4);
    out[1] = @intCast((cs[0] * 3 + cs[1] + 7) >> 4);
    var i: usize = 1;
    while (i + 9 <= n) : (i += 8) {
        const prev: U16x8 = cs[i - 1 ..][0..8].*;
        const cur: U16x8 = cs[i..][0..8].*;
        const next: U16x8 = cs[i + 1 ..][0..8].*;
        const three = cur * splat16(3);
        const even = (three + prev + splat16(8)) >> @splat(4);
        const odd = (three + next + splat16(7)) >> @splat(4);
        out[2 * i ..][0..16].* = interleave2(@truncate(even), @truncate(odd));
    }
    while (i < n - 1) : (i += 1) {
        const v = cs[i] * 3;
        out[2 * i] = @intCast((v + cs[i - 1] + 8) >> 4);
        out[2 * i + 1] = @intCast((v + cs[i + 1] + 7) >> 4);
    }
    out[2 * n - 2] = @intCast((cs[n - 1] * 3 + cs[n - 2] + 8) >> 4);
    out[2 * n - 1] = @intCast((cs[n - 1] * 4 + 7) >> 4);
}

/// Interleaves (and for `transform`, colour-converts) 8 pixels of `nc`
/// planar samples. The conversion is libjpeg's 16-bit fixed-point YCbCr to
/// RGB (its jdcolor.c tables hold exactly these products); YCCK becomes
/// CMYK by inverting the RGB, K passes through.
fn pixels8(comptime nc: usize, transform: bool, s: *const [4][8]u8) [8 * nc]u8 {
    var c: [nc]U8x8 = undefined;
    inline for (0..nc) |i| c[i] = s[i];
    if (transform) {
        const y: I32x8 = @as(U8x8, s[0]);
        const xb = @as(I32x8, @as(U8x8, s[1])) - splat32(128);
        const xr = @as(I32x8, @as(U8x8, s[2])) - splat32(128);
        const half = splat32(1 << 15);
        const rgb = [3]I32x8{
            y + ((xr * splat32(91881) + half) >> @splat(16)), // 1.40200
            y + ((xb * splat32(-22554) + xr * splat32(-46802) + half) >> @splat(16)), // 0.34414, 0.71414
            y + ((xb * splat32(116130) + half) >> @splat(16)), // 1.77200
        };
        inline for (0..3) |i| {
            const v = @min(@max(rgb[i], splat32(0)), splat32(255));
            c[i] = @intCast(if (nc == 4) splat32(255) - v else v);
        }
    }
    if (nc == 3) {
        const ab = @shuffle(u8, c[0], c[1], [16]i32{ 0, 1, 2, 3, 4, 5, 6, 7, -1, -2, -3, -4, -5, -6, -7, -8 });
        return @shuffle(u8, ab, c[2], [24]i32{
            0, 8,  -1, 1, 9,  -2, 2, 10, -3, 3, 11, -4,
            4, 12, -5, 5, 13, -6, 6, 14, -7, 7, 15, -8,
        });
    }
    const ab = interleave2(c[0], c[1]);
    const cd = interleave2(c[2], c[3]);
    return @shuffle(u8, @as(@Vector(16, u8), ab), @as(@Vector(16, u8), cd), [32]i32{
        0, 1, -1, -2,  2,  3,  -3,  -4,  4,  5,  -5,  -6,  6,  7,  -7,  -8,
        8, 9, -9, -10, 10, 11, -11, -12, 12, 13, -13, -14, 14, 15, -15, -16,
    });
}

/// Writes one output row from full-resolution component rows.
fn convertRow(nc: usize, transform: bool, rows: *const [4][]const u8, out: []u8) void {
    switch (nc) {
        1 => @memcpy(out, rows[0]),
        3 => convertRowN(3, transform, rows, out),
        else => convertRowN(4, transform, rows, out),
    }
}

fn convertRowN(comptime nc: usize, transform: bool, rows: *const [4][]const u8, out: []u8) void {
    const w = rows[0].len;
    var s: [4][8]u8 = @splat(@splat(0));
    var x: usize = 0;
    while (x + 8 <= w) : (x += 8) {
        inline for (0..nc) |i| s[i] = rows[i][x..][0..8].*;
        out[nc * x ..][0 .. 8 * nc].* = pixels8(nc, transform, &s);
    }
    if (x < w) {
        const n = w - x;
        inline for (0..nc) |i| @memcpy(s[i][0..n], rows[i][x..w]);
        const px = pixels8(nc, transform, &s);
        @memcpy(out[nc * x ..][0 .. nc * n], px[0 .. nc * n]);
    }
}

// Tests

const testing = std.testing;

const fixture_dir = "tests/fixtures/images/jpeg";

const Fixture = struct {
    name: []const u8,
    width: u32,
    height: u32,
    components: u8,
    adobe: ?u8 = null,

    /// ImageMagick's decoding, written by make_ref.sh next to the JPEG.
    fn reference(f: Fixture, buf: []u8) []const u8 {
        const ext = switch (f.components) {
            1 => "gray",
            3 => "rgb",
            else => "cmyk",
        };
        return std.fmt.bufPrint(buf, "{s}.{s}", .{ f.name[0 .. f.name.len - 4], ext }) catch unreachable;
    }
};

const fixtures = [_]Fixture{
    .{ .name = "cj_420_rst.jpg", .width = 33, .height = 17, .components = 3 },
    .{ .name = "cj_gray_2x2.jpg", .width = 35, .height = 19, .components = 1 },
    .{ .name = "cj_mixed_hv.jpg", .width = 41, .height = 27, .components = 3 },
    .{ .name = "cj_mixed_v4.jpg", .width = 26, .height = 37, .components = 3 },
    .{ .name = "cj_multiscan.jpg", .width = 39, .height = 25, .components = 3 },
    .{ .name = "cj_prog_420_rst.jpg", .width = 47, .height = 35, .components = 3 },
    .{ .name = "cj_rgb.jpg", .width = 30, .height = 22, .components = 3, .adobe = 0 },
    .{ .name = "exif_200dpi.jpg", .width = 37, .height = 23, .components = 3 },
    .{ .name = "gs_gray.jpg", .width = 37, .height = 23, .components = 1 },
    .{ .name = "gs_rgb.jpg", .width = 37, .height = 23, .components = 3 },
    .{ .name = "im_411.jpg", .width = 53, .height = 21, .components = 3 },
    .{ .name = "im_422.jpg", .width = 45, .height = 31, .components = 3 },
    .{ .name = "im_440.jpg", .width = 37, .height = 29, .components = 3 },
    .{ .name = "im_cmyk.jpg", .width = 60, .height = 30, .components = 4, .adobe = 2 },
    .{ .name = "im_cmyk_t0.jpg", .width = 40, .height = 24, .components = 4, .adobe = 0 },
    .{ .name = "im_dpcm.jpg", .width = 120, .height = 40, .components = 3 },
    .{ .name = "im_prog_gray.jpg", .width = 40, .height = 30, .components = 1 },
    .{ .name = "im_progressive_150dpi.jpg", .width = 37, .height = 23, .components = 3 },
    .{ .name = "sips_gray.jpg", .width = 37, .height = 23, .components = 1 },
    .{ .name = "sips_rgb.jpg", .width = 37, .height = 23, .components = 3 },
};

fn openFixtureDir() !std.Io.Dir {
    return std.Io.Dir.cwd().openDir(testing.io, fixture_dir, .{}) catch error.SkipZigTest;
}

fn readFixture(dir: std.Io.Dir, name: []const u8) ![]u8 {
    return dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
}

/// Fails unless `got` matches ImageMagick's reference. ImageMagick inverts
/// CMYK, so 4-component references are inverted back first. The decoder
/// reproduces libjpeg exactly; the slack only absorbs rounding differences
/// of other libjpeg builds that might regenerate the references.
fn expectMatchesReference(name: []const u8, got: []const u8, want: []const u8, cmyk: bool) !void {
    if (got.len != want.len) {
        std.debug.print("{s}: {d} samples, reference has {d}\n", .{ name, got.len, want.len });
        return error.TestUnexpectedResult;
    }
    var sum: u64 = 0;
    var max: u8 = 0;
    for (got, want) |g, w0| {
        const w = if (cmyk) 255 - w0 else w0;
        const diff = if (g > w) g - w else w - g;
        sum += diff;
        max = @max(max, diff);
    }
    const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(got.len));
    if (mean > 0.02 or max > 1) {
        std.debug.print("{s}: mean difference {d:.3}, max {d}\n", .{ name, mean, max });
        return error.TestUnexpectedResult;
    }
}

/// A marker segment of a well-formed test file: `start` is the offset of
/// its FF, `end` the offset after it.
const TestSegment = struct { marker: u8, start: usize, end: usize };

/// The segments from SOI up to and including the first SOS.
fn testSegments(bytes: []const u8, buf: []TestSegment) []TestSegment {
    var n: usize = 0;
    var p: usize = 2;
    while (p + 4 <= bytes.len and n < buf.len and bytes[p] == 0xFF) {
        const end = p + 2 + be16(bytes, p + 2);
        buf[n] = .{ .marker = bytes[p + 1], .start = p, .end = end };
        n += 1;
        if (bytes[p + 1] == 0xDA) break;
        p = end;
    }
    return buf[0..n];
}

fn findTestSegment(bytes: []const u8, marker: u8) ?TestSegment {
    var buf: [64]TestSegment = undefined;
    for (testSegments(bytes, &buf)) |s| {
        if (s.marker == marker) return s;
    }
    return null;
}

/// A copy of `bytes` without the header segments that have `marker`.
fn withoutSegments(bytes: []const u8, marker: u8) ![]u8 {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [64]TestSegment = undefined;
    const segs = testSegments(bytes, &buf);
    try out.appendSlice(gpa, bytes[0..2]);
    for (segs) |s| {
        if (s.marker != marker) try out.appendSlice(gpa, bytes[s.start..s.end]);
    }
    try out.appendSlice(gpa, bytes[segs[segs.len - 1].end..]);
    return out.toOwnedSlice(gpa);
}

fn decodeTest(bytes: []const u8, opts: Options) !Image {
    return decode(testing.allocator, bytes, opts);
}

test "fixtures match ImageMagick (tests/fixtures/images/jpeg)" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    for (fixtures) |f| {
        const bytes = try readFixture(dir, f.name);
        defer gpa.free(bytes);
        var buf: [64]u8 = undefined;
        const want = try readFixture(dir, f.reference(&buf));
        defer gpa.free(want);
        try testing.expectEqual(Info{ .width = f.width, .height = f.height, .components = f.components }, try info(bytes));
        var img = decodeTest(bytes, .{}) catch |err| {
            std.debug.print("{s}: {t}\n", .{ f.name, err });
            return err;
        };
        defer img.deinit(gpa);
        try testing.expectEqual(f.width, img.width);
        try testing.expectEqual(f.height, img.height);
        try testing.expectEqual(f.components, img.components);
        try testing.expectEqual(f.adobe, img.adobe_transform);
        try expectMatchesReference(f.name, img.data, want, f.components == 4);
    }
}

test "arithmetic, 12-bit and lossless JPEG are unsupported" {
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    for ([_][]const u8{ "cj_arith.jpg", "cj_12bit.jpg", "cj_lossless.jpg" }) |name| {
        const bytes = try readFixture(dir, name);
        defer testing.allocator.free(bytes);
        try testing.expectError(error.Unsupported, decodeTest(bytes, .{}));
        try testing.expectError(error.Unsupported, info(bytes));
    }
}

test "standard Huffman tables stand in for missing ones" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    // gs_rgb.jpg was written with the Annex K tables: compare them first.
    const bytes = try readFixture(dir, "gs_rgb.jpg");
    defer gpa.free(bytes);
    var buf: [64]TestSegment = undefined;
    var tables: usize = 0;
    for (testSegments(bytes, &buf)) |s| {
        if (s.marker != 0xC4) continue;
        const body = bytes[s.start + 4 .. s.end];
        const which = body[0] & 15;
        const counts = body[1..17];
        const symbols = body[17..];
        if (body[0] >> 4 == 0) {
            try testing.expectEqualSlices(u8, &std_dc_counts[which], counts);
            try testing.expectEqualSlices(u8, &std_dc_symbols, symbols);
        } else {
            try testing.expectEqualSlices(u8, &std_ac_counts[which], counts);
            try testing.expectEqualSlices(u8, &std_ac_symbols[which], symbols);
        }
        tables += 1;
    }
    try testing.expectEqual(4, tables);

    const stripped = try withoutSegments(bytes, 0xC4);
    defer gpa.free(stripped);
    try testing.expect(findTestSegment(stripped, 0xC4) == null);
    const want = try readFixture(dir, "gs_rgb.rgb");
    defer gpa.free(want);
    var img = try decodeTest(stripped, .{});
    defer img.deinit(gpa);
    try expectMatchesReference("gs_rgb.jpg without DHT", img.data, want, false);
}

test "junk before SOI, fill bytes and a missing EOI" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    for ([_][]const u8{ "gs_rgb.jpg", "cj_420_rst.jpg", "im_progressive_150dpi.jpg" }) |name| {
        const bytes = try readFixture(dir, name);
        defer gpa.free(bytes);
        var want = try decodeTest(bytes, .{});
        defer want.deinit(gpa);
        try testing.expectEqualSlices(u8, "\xFF\xD9", bytes[bytes.len - 2 ..]);

        const junk = try std.mem.concat(gpa, u8, &.{ "%PDF junk \x00\xFF\x00\xFF", bytes });
        defer gpa.free(junk);
        var a = try decodeTest(junk, .{});
        defer a.deinit(gpa);
        try testing.expectEqualSlices(u8, want.data, a.data);

        var b = try decodeTest(bytes[0 .. bytes.len - 2], .{});
        defer b.deinit(gpa);
        try testing.expectEqualSlices(u8, want.data, b.data);

        // Extra FF bytes before every header marker and before EOI.
        var filled: std.ArrayList(u8) = .empty;
        defer filled.deinit(gpa);
        var buf: [64]TestSegment = undefined;
        const segs = testSegments(bytes, &buf);
        try filled.appendSlice(gpa, bytes[0..segs[0].start]);
        for (segs) |s| {
            try filled.appendSlice(gpa, "\xFF\xFF\xFF");
            try filled.appendSlice(gpa, bytes[s.start..s.end]);
        }
        try filled.appendSlice(gpa, bytes[segs[segs.len - 1].end .. bytes.len - 2]);
        try filled.appendSlice(gpa, "\xFF\xFF\xFF\xD9");
        var c = try decodeTest(filled.items, .{});
        defer c.deinit(gpa);
        try testing.expectEqualSlices(u8, want.data, c.data);
    }
}

test "height from a DNL segment" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    const bytes = try readFixture(dir, "gs_gray.jpg");
    defer gpa.free(bytes);
    var want = try decodeTest(bytes, .{});
    defer want.deinit(gpa);

    // Height 0 in SOF0, the real height in a DNL segment after the scan.
    const dnl = "\xFF\xDC\x00\x04\x00\x17";
    const patched = try std.mem.concat(gpa, u8, &.{ bytes[0 .. bytes.len - 2], dnl, "\xFF\xD9" });
    defer gpa.free(patched);
    const sof = findTestSegment(patched, 0xC0).?;
    patched[sof.start + 5] = 0;
    patched[sof.start + 6] = 0;
    try testing.expectEqual(Info{ .width = 37, .height = 23, .components = 1 }, try info(patched));
    var img = try decodeTest(patched, .{});
    defer img.deinit(gpa);
    try testing.expectEqualSlices(u8, want.data, img.data);

    // Without the DNL segment the frame has no height.
    const no_dnl = try gpa.dupe(u8, bytes);
    defer gpa.free(no_dnl);
    no_dnl[sof.start + 5] = 0;
    no_dnl[sof.start + 6] = 0;
    try testing.expectError(error.InvalidJpeg, decodeTest(no_dnl, .{}));
}

test "colour transform rules" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);

    // Stored RGB is identified by its Adobe marker (transform 0) and, with
    // the marker removed, by the component ids 'R' 'G' 'B'.
    const rgb = try readFixture(dir, "cj_rgb.jpg");
    defer gpa.free(rgb);
    const rgb_ref = try readFixture(dir, "cj_rgb.rgb");
    defer gpa.free(rgb_ref);
    const no_adobe = try withoutSegments(rgb, 0xEE);
    defer gpa.free(no_adobe);
    var a = try decodeTest(no_adobe, .{});
    defer a.deinit(gpa);
    try testing.expectEqual(null, a.adobe_transform);
    try expectMatchesReference("cj_rgb.jpg without APP14", a.data, rgb_ref, false);
    // An explicit /ColorTransform 1 converts anyway...
    var b = try decodeTest(no_adobe, .{ .color_transform = 1 });
    defer b.deinit(gpa);
    try testing.expect(!std.mem.eql(u8, a.data, b.data));
    // ...unless the Adobe marker says otherwise: it overrides the option.
    var c = try decodeTest(rgb, .{ .color_transform = 1 });
    defer c.deinit(gpa);
    try expectMatchesReference("cj_rgb.jpg, ColorTransform 1", c.data, rgb_ref, false);

    // /ColorTransform 0 keeps YCbCr; converting it afterwards gives the
    // normal result (1x1 sampling, so upsampling does not interfere).
    const ycbcr = try readFixture(dir, "im_dpcm.jpg");
    defer gpa.free(ycbcr);
    var d = try decodeTest(ycbcr, .{});
    defer d.deinit(gpa);
    var e = try decodeTest(ycbcr, .{ .color_transform = 0 });
    defer e.deinit(gpa);
    try testing.expect(!std.mem.eql(u8, d.data, e.data));
    for (0..e.data.len / 3) |i| {
        const px = e.data[3 * i ..][0..3];
        const rows = [4][]const u8{ px[0..1], px[1..2], px[2..3], &.{} };
        var out: [3]u8 = undefined;
        convertRow(3, true, &rows, &out);
        try testing.expectEqualSlices(u8, d.data[3 * i ..][0..3], &out);
    }

    // YCCK is converted even when the caller asks for no transform, because
    // the Adobe marker says transform 2; CMYK marked transform 0 is kept.
    const ycck = try readFixture(dir, "im_cmyk.jpg");
    defer gpa.free(ycck);
    var g = try decodeTest(ycck, .{});
    defer g.deinit(gpa);
    var h = try decodeTest(ycck, .{ .color_transform = 0 });
    defer h.deinit(gpa);
    try testing.expectEqualSlices(u8, g.data, h.data);
    const cmyk = try readFixture(dir, "im_cmyk_t0.jpg");
    defer gpa.free(cmyk);
    var k = try decodeTest(cmyk, .{});
    defer k.deinit(gpa);
    var l = try decodeTest(cmyk, .{ .color_transform = 1 });
    defer l.deinit(gpa);
    try testing.expectEqualSlices(u8, k.data, l.data);
}

test "pixel limit" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    const bytes = try readFixture(dir, "gs_rgb.jpg");
    defer gpa.free(bytes);
    try testing.expectError(error.ImageTooLarge, decodeTest(bytes, .{ .max_pixels = 37 * 23 - 1 }));
    var img = try decodeTest(bytes, .{ .max_pixels = 37 * 23 });
    img.deinit(gpa);
}

/// Fails allocations once more than `cap` bytes would be live at once.
const CappedAllocator = struct {
    child: Allocator,
    cap: usize,
    live: usize = 0,

    fn allocator(c: *CappedAllocator) Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *CappedAllocator = @ptrCast(@alignCast(ctx));
        if (c.live + len > c.cap) return null;
        const p = c.child.rawAlloc(len, al, ra) orelse return null;
        c.live += len;
        return p;
    }

    fn resize(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const c: *CappedAllocator = @ptrCast(@alignCast(ctx));
        if (c.live - mem.len + new_len > c.cap or !c.child.rawResize(mem, al, new_len, ra)) return false;
        c.live = c.live - mem.len + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const c: *CappedAllocator = @ptrCast(@alignCast(ctx));
        if (c.live - mem.len + new_len > c.cap) return null;
        const p = c.child.rawRemap(mem, al, new_len, ra) orelse return null;
        c.live = c.live - mem.len + new_len;
        return p;
    }

    fn free(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, ra: usize) void {
        const c: *CappedAllocator = @ptrCast(@alignCast(ctx));
        c.child.rawFree(mem, al, ra);
        c.live -= mem.len;
    }
};

/// SOI, a quantisation table and a frame header (SOF0 or SOF2) of `nc`
/// components sampled 1x1, without any scan.
fn testFrame(comptime sof: u8, comptime w: u16, comptime h: u16, comptime nc: u8) []const u8 {
    var comps: []const u8 = "";
    for (1..nc + 1) |i| comps = comps ++ [_]u8{ @intCast(i), 0x11, 0 };
    return "\xFF\xD8\xFF\xDB\x00\x43\x00" ++ @as([64]u8, @splat(1)) ++
        [_]u8{ 0xFF, sof, 0, 8 + 3 * nc, 8, h >> 8, h & 0xFF, w >> 8, w & 0xFF, nc } ++ comps;
}

test "frames larger than their data could describe" {
    const gpa = testing.allocator;
    // A few hundred bytes asked for 65535 x 4096 pixels of four components:
    // over a gigabyte of planes and output.
    try testing.expectError(error.ImageTooLarge, decodeTest(comptime testFrame(0xC0, 65535, 4096, 4) ++ "\xFF\xD9", .{}));
    // Up to min_data_samples whatever the data: mid-gray.
    const small = comptime testFrame(0xC0, 2048, 2048, 1);
    var img = try decodeTest(small, .{});
    for (img.data) |v| try testing.expectEqual(128, v);
    img.deinit(gpa);
    // One more row of blocks needs some 4 KiB of data, which a comment
    // provides.
    const bigger = comptime testFrame(0xC0, 2048, 2049, 1);
    try testing.expectError(error.ImageTooLarge, decodeTest(bigger, .{}));
    const padded = try std.mem.concat(gpa, u8, &.{ bigger[0..2], "\xFF\xFE\x10\x02", &@as([0x1000]u8, @splat(0)), bigger[2..] });
    defer gpa.free(padded);
    img = try decodeTest(padded, .{});
    try testing.expectEqual(2049, img.height);
    img.deinit(gpa);
    // Samples of all components count: three components of 1024 x 2048
    // are too many for the floor.
    try testing.expectError(error.ImageTooLarge, decodeTest(comptime testFrame(0xC0, 1024, 2048, 3), .{}));
}

test "components without scans take no planes" {
    // Without scans only the output is allocated (3 MiB here), not the
    // planes (3 MiB more) or the coefficients of progressive frames
    // (6 MiB).
    inline for (.{ 0xC0, 0xC2 }) |sof| {
        var capped: CappedAllocator = .{ .child = testing.allocator, .cap = (3 << 20) + (64 << 10) };
        var img = try decode(capped.allocator(), comptime testFrame(sof, 1024, 1024, 3), .{});
        defer img.deinit(capped.allocator());
        try testing.expectEqual(1024 * 1024 * 3, img.data.len);
        for (img.data) |v| try testing.expectEqual(128, v);
    }
}

test "truncated data decodes what is there" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    for (fixtures) |f| {
        const bytes = try readFixture(dir, f.name);
        defer gpa.free(bytes);
        var buf: [64]TestSegment = undefined;
        const sof_end = for (testSegments(bytes, &buf)) |s| {
            if (isFrame(s.marker)) break s.end;
        } else unreachable;
        var cut: usize = 0;
        while (cut <= bytes.len) : (cut += if (cut < 64) 1 else @max(1, bytes.len / 97)) {
            for ([_]usize{ cut, sof_end - 1, sof_end, sof_end + 1 }) |n| {
                if (decodeTest(bytes[0..@min(n, bytes.len)], .{})) |img| {
                    var i = img;
                    try testing.expectEqual(@as(usize, f.width) * f.height * f.components, i.data.len);
                    i.deinit(gpa);
                } else |err| {
                    // Once the frame header is complete there is always an image.
                    if (n >= sof_end) {
                        std.debug.print("{s} cut at {d}: {t}\n", .{ f.name, n, err });
                        return err;
                    }
                }
            }
        }
    }

    // With no entropy-coded data at all, everything past the first MCU
    // (decoded from zero bits, as libjpeg does) stays mid-gray.
    for ([_][]const u8{ "gs_gray.jpg", "gs_rgb.jpg", "im_progressive_150dpi.jpg" }) |name| {
        const bytes = try readFixture(dir, name);
        defer gpa.free(bytes);
        const sos = findTestSegment(bytes, 0xDA).?;
        var img = try decodeTest(bytes[0..sos.end], .{});
        defer img.deinit(gpa);
        const row = img.width * img.components;
        for (img.data[(img.height - 1) * row ..]) |v| try testing.expectEqual(128, v);
    }
}

test "corrupted fixtures never crash" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    var prng = std.Random.DefaultPrng.init(0x6a706567);
    const rand = prng.random();
    // Keep corrupted frame sizes small so each attempt stays quick.
    const opts: Options = .{ .max_pixels = 1 << 16 };
    const special = [_]u8{ 0x00, 0x01, 0x02, 0x0F, 0x10, 0x11, 0x22, 0x33, 0x44, 0x3F, 0x40, 0x7F, 0x80, 0xD0, 0xD9, 0xDA, 0xFE, 0xFF };

    var files: [fixtures.len][]u8 = undefined;
    var header_ends: [fixtures.len]usize = undefined;
    for (fixtures, 0..) |f, i| {
        files[i] = try readFixture(dir, f.name);
        var buf: [64]TestSegment = undefined;
        const segs = testSegments(files[i], &buf);
        header_ends[i] = segs[segs.len - 1].end;
    }
    defer for (files) |b| gpa.free(b);

    const work = try gpa.alloc(u8, 1 << 15);
    defer gpa.free(work);
    for (0..3000) |iter| {
        const which = iter % fixtures.len;
        const src = files[which];
        var len = src.len;
        @memcpy(work[0..len], src);
        const edits = 1 + rand.uintLessThan(usize, 6);
        for (0..edits) |_| {
            // Half the edits hit the headers, where every byte matters.
            const pos = if (rand.boolean())
                rand.uintLessThan(usize, header_ends[which])
            else
                rand.uintLessThan(usize, len);
            work[pos] = if (rand.boolean()) special[rand.uintLessThan(usize, special.len)] else rand.int(u8);
        }
        if (rand.uintLessThan(u8, 4) == 0) len = rand.uintLessThan(usize, len + 1);
        var o = opts;
        o.color_transform = switch (rand.uintLessThan(u8, 3)) {
            0 => null,
            1 => 0,
            else => 1,
        };
        if (decode(gpa, work[0..len], o)) |img| {
            var i = img;
            try testing.expectEqual(@as(usize, i.width) * i.height * i.components, i.data.len);
            i.deinit(gpa);
        } else |_| {}
    }

    // Valid headers followed by random entropy-coded data.
    for (0..400) |iter| {
        const which = iter % fixtures.len;
        const head = files[which][0..header_ends[which]];
        @memcpy(work[0..head.len], head);
        const tail = rand.uintLessThan(usize, 3000);
        rand.bytes(work[head.len..][0..tail]);
        if (decode(gpa, work[0 .. head.len + tail], opts)) |img| {
            var i = img;
            i.deinit(gpa);
        } else |_| {}
    }
}

test "garbage input never crashes" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    const opts: Options = .{ .max_pixels = 1 << 16 };
    try testing.expectError(error.InvalidJpeg, decodeTest("", opts));
    try testing.expectError(error.InvalidJpeg, decodeTest("\xFF\xD8", opts));
    try testing.expectError(error.InvalidJpeg, decodeTest("\xFF\xD8\xFF\xD9", opts));
    const fill: [100]u8 = @splat(0xFF);
    try testing.expectError(error.InvalidJpeg, decodeTest(&fill, opts));

    // Random bytes, with and without SOI in front.
    var work: [2000]u8 = undefined;
    for (0..400) |iter| {
        const len = rand.uintLessThan(usize, work.len);
        rand.bytes(work[0..len]);
        if (iter % 2 == 0 and len >= 2) {
            work[0] = 0xFF;
            work[1] = 0xD8;
        }
        if (decodeTest(work[0..len], opts)) |img| {
            var i = img;
            i.deinit(gpa);
        } else |_| {}
        _ = info(work[0..len]) catch {};
    }

    // A valid 16x16 4:2:0 frame without Huffman tables (the standard ones
    // stand in), then scans of random entropy-coded data with stuffed
    // bytes and restart markers mixed in.
    var dqt: [69]u8 = undefined;
    @memcpy(dqt[0..5], "\xFF\xDB\x00\x43\x00");
    for (dqt[5..], 0..) |*q, i| q.* = @intCast(1 + i % 16);
    const frame = "\x00\x11\x08\x00\x10\x00\x10\x03\x01\x22\x00\x02\x11\x00\x03\x11\x00";
    const scans = [_][]const u8{
        "\xFF\xDA\x00\x0C\x03\x01\x00\x02\x11\x03\x11\x00\x3F\x00", // all components, 0..63
        "\xFF\xDA\x00\x0C\x03\x01\x00\x02\x11\x03\x11\x00\x00\x01", // DC first, Al 1
        "\xFF\xDA\x00\x0C\x03\x01\x00\x02\x11\x03\x11\x00\x00\x10", // DC refinement
        "\xFF\xDA\x00\x08\x01\x01\x00\x01\x3F\x01", // AC first, Y, Al 1
        "\xFF\xDA\x00\x08\x01\x02\x11\x01\x05\x10", // AC refinement, Cb 1..5
        "\xFF\xDA\x00\x08\x01\x03\x11\x06\x3F\x00", // AC first, Cr 6..63
    };
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(gpa);
    for (0..600) |iter| {
        file.clearRetainingCapacity();
        try file.appendSlice(gpa, "\xFF\xD8");
        try file.appendSlice(gpa, &dqt);
        try file.appendSlice(gpa, if (iter % 2 == 0) "\xFF\xC0" else "\xFF\xC2");
        try file.appendSlice(gpa, frame);
        if (rand.boolean()) try file.appendSlice(gpa, "\xFF\xDD\x00\x04\x00\x01");
        for (0..1 + rand.uintLessThan(usize, 5)) |_| {
            try file.appendSlice(gpa, scans[rand.uintLessThan(usize, scans.len)]);
            for (0..rand.uintLessThan(usize, 300)) |_| {
                const b = rand.int(u8);
                try file.append(gpa, b);
                if (b == 0xFF) try file.append(gpa, if (rand.uintLessThan(u8, 4) == 0) 0xD0 + @as(u8, rand.int(u3)) else 0);
            }
        }
        var img = try decodeTest(file.items, opts);
        try testing.expectEqual(16 * 16 * 3, img.data.len);
        img.deinit(gpa);
    }
}

test "integer IDCT is within 1 of the exact transform" {
    // Blocks as in IEEE 1180: random samples, exact forward DCT, rounded.
    var cosines: [8][8]f64 = undefined; // [x][u]: C(u)/2 cos((2x+1)uπ/16)
    for (&cosines, 0..) |*row, x| {
        for (row, 0..) |*c, u| {
            const scale: f64 = if (u == 0) @sqrt(0.5) else 1;
            c.* = scale / 2 * @cos(@as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16);
        }
    }
    var prng = std.Random.DefaultPrng.init(1180);
    const rand = prng.random();
    for (0..2000) |iter| {
        const limit: i32 = if (iter % 3 == 0) 5 else 128;
        var pixels: [8][8]f64 = undefined;
        for (&pixels) |*row| {
            for (row) |*p| p.* = @floatFromInt(rand.intRangeLessThan(i32, -limit, limit));
        }
        var tmp: [8][8]f64 = undefined;
        for (0..8) |y| {
            for (0..8) |u| {
                var s: f64 = 0;
                for (0..8) |x| s += cosines[x][u] * pixels[y][x];
                tmp[y][u] = s;
            }
        }
        var blk: [64]i32 = undefined;
        for (0..8) |v| {
            for (0..8) |u| {
                var s: f64 = 0;
                for (0..8) |y| s += cosines[y][v] * tmp[y][u];
                blk[v * 8 + u] = @intFromFloat(@round(s));
            }
        }
        var out: [64]u8 = undefined;
        idct(&blk, &out, 8);
        for (0..8) |v| {
            for (0..8) |x| {
                var s: f64 = 0;
                for (0..8) |u| s += cosines[x][u] * @as(f64, @floatFromInt(blk[v * 8 + u]));
                tmp[v][x] = s;
            }
        }
        for (0..8) |y| {
            for (0..8) |x| {
                var s: f64 = 0;
                for (0..8) |v| s += cosines[y][v] * tmp[v][x];
                const want = std.math.clamp(@round(s) + 128, 0, 255);
                const got: f64 = @floatFromInt(out[y * 8 + x]);
                try testing.expect(@abs(got - want) <= 1);
            }
        }
    }
    // A block with only a DC coefficient takes the shortcut; it must agree.
    for ([_]i32{ -1100, -1024, -9, -4, -3, 0, 3, 4, 5, 12, 1016, 1023, 5000 }) |dc| {
        var blk: [64]i32 = @splat(0);
        blk[0] = dc;
        var full: [64]u8 = undefined;
        var short: [64]u8 = undefined;
        idct(&blk, &full, 8);
        idctDc(dc, &short, 8);
        try testing.expectEqualSlices(u8, &full, &short);
    }
}

test "unusual sampling factors and scan components" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    const bytes = try readFixture(dir, "gs_rgb.jpg");
    defer gpa.free(bytes);
    const copy = try gpa.dupe(u8, bytes);
    defer gpa.free(copy);
    const sof = findTestSegment(bytes, 0xC0).?;
    // Every sampling factor pair for Y and Cb, including ratios that are
    // not whole numbers; the scan data then decodes to nonsense, but the
    // frame is valid, so an image comes back.
    for (0..256) |i| {
        copy[sof.start + 11] = @intCast(((i & 3) + 1) << 4 | ((i >> 2 & 3) + 1));
        copy[sof.start + 14] = @intCast(((i >> 4 & 3) + 1) << 4 | ((i >> 6 & 3) + 1));
        var img = try decodeTest(copy, .{});
        defer img.deinit(gpa);
        try testing.expectEqual(37 * 23 * 3, img.data.len);
    }
    // Factors outside 1..4 are invalid.
    @memcpy(copy, bytes);
    copy[sof.start + 11] = 0x51;
    try testing.expectError(error.InvalidJpeg, decodeTest(copy, .{}));
    copy[sof.start + 11] = 0x10;
    try testing.expectError(error.InvalidJpeg, decodeTest(copy, .{}));

    // A scan naming a component the frame does not have is skipped.
    @memcpy(copy, bytes);
    const sos = findTestSegment(bytes, 0xDA).?;
    copy[sos.start + 5] = 9;
    var img = try decodeTest(copy, .{});
    defer img.deinit(gpa);
    for (img.data) |v| try testing.expectEqual(128, v);
}
