//! JBIG2 decoder for JBIG2Decode image streams: ITU-T T.88 (2018, which
//! takes in amendments 2 and 3 of the 2000 edition) as embedded in PDF
//! (ISO 32000-2 7.4.7), the usual compression of scanned black and white
//! pages besides CCITT Group 4.
//!
//! A PDF stream holds the segments of one page in sequential order, without
//! the file header and the end-of-page and end-of-file segments. The
//! optional /JBIG2Globals stream holds segments shared by several pages
//! (usually symbol dictionaries) and is decoded first. A complete JBIG2 file
//! (with its header, sequential or random-access) is accepted as well; only
//! its first page is decoded, and an end of page or end of file segment
//! ends it.
//!
//! Every segment type that changes the page bitmap is decoded: page
//! information (unknown height and striping, the default pixel value, end
//! of stripe); generic regions (arithmetic templates 0 to 3 with adaptive
//! template pixels, the extended template, typical prediction, and MMR
//! through the T.6 decoder of ccitt.zig; immediate regions of unknown
//! length); generic refinement regions (templates 0 and 1, typical
//! prediction); symbol dictionaries (arithmetic and Huffman, refinement and
//! aggregate symbols, uncompressed and MMR collective bitmaps, exported
//! subsets, input symbols from referred dictionaries, retained coding
//! contexts); text regions (arithmetic and Huffman, all reference corners,
//! transposed, refinement, the standard Huffman tables B.1 to B.15 and
//! custom table segments); pattern dictionaries and halftone regions
//! (gray-scale bit planes, skipping, any grid vector); intermediate
//! regions; the five combination operators; and coloured regions (below).
//! The other types change no pixel and are skipped by their length:
//! profiles (52) only name the restrictions of T.88 Annex F that the data
//! keeps to, extensions (62) hold comments, colour palettes (54) hold only
//! colours, and the remaining type numbers are reserved.
//!
//! The extended template (EXTTEMPLATE, T.88 Amd.2): template 0 with twelve
//! adaptive pixels around four fixed ones (Figure 3(b), Table 5). Only
//! generic region segments have the flag; symbol dictionaries, pattern
//! dictionaries and halftone regions keep four adaptive pixels. Its
//! sixteen pixels make the context in raster order like template 0's, so
//! the typical prediction context is 0x9B25 for both (Figure 8), and with
//! all twelve at their nominal places it is template 0. Amd.2 calls the AT
//! field 32 bytes long but lists 24 (two per pixel): 24 are read.
//!
//! Colour (T.88 Amd.3). A JBIG2Decode filter delivers one bit per pixel
//! (ISO 32000-2 7.4.7, ISO 32000-1 7.4.7); the image's /ColorSpace and
//! /Decode, or the fill colour of an image mask, colour that bit, and
//! nothing in PDF carries a JBIG2 colour. So colours never reach the page:
//! the 1 pixels of a coloured region stay 1 and its colour (a palette
//! entry) is dropped, which is also all that other PDF readers can show
//! (pdfium, which pdf.js uses too, and poppler ignore COLEXTFLAG and the
//! palettes; jbig2dec gives up on pages marked coloured). What the
//! extension says about the pixels themselves is applied:
//!  - the colour ID at the end of a coloured generic region (6.2.7) and the
//!    colour section at the end of a coloured text region (6.4.12) are not
//!    coded bitmap data, so the region's decoder never reads them;
//!  - a coloured text region draws its instances with REPLACE (6.4.2,
//!    Table 9), whatever its SBCOMBOP field says;
//!  - a coloured region's background is transparent (6.2.7, 6.4.5): only
//!    its 1 pixels go onto the page (OR), whatever its combination
//!    operator (REPLACE, by 7.4.1.5);
//!  - a page that may hold coloured regions (bit 7 of its flags) has a
//!    transparent background whatever its default pixel value (7.4.8.5):
//!    it starts with 0 pixels, which an image mask leaves unpainted.
//! Amd.3 defines colour for generic and text regions only; the flag means
//! nothing to the other region types.
//!
//! The result is the page bitmap with 1 for black, as JBIG2 codes it. The
//! PDF filter delivers the inverse (0 = black, the DeviceGray convention),
//! which is up to the caller.
//!
//! The input is untrusted. Sizes and counts read from the data are checked
//! before anything is allocated: the page is bounded by
//! `Options.max_pixels`, and all decoding work (pixels decoded or drawn,
//! symbols, instances, height classes, coding contexts) by a budget
//! proportional to the image size, so nothing runs or allocates without
//! bound; no step recurses. A damaged or truncated segment keeps what was
//! decoded of it (past the end of its data the arithmetic decoder reads 1
//! bits and Huffman decoding stops) and decoding goes on with the next
//! segment; whatever is never decoded stays white.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const ccitt = @import("ccitt.zig");

pub const Error = error{ InvalidData, ImageTooLarge } || Allocator.Error;

pub const Options = struct {
    /// Pages with more pixels (width × height) return error.ImageTooLarge.
    max_pixels: u64 = 1 << 28,
    /// The size the image is expected to have (/Width and /Height in PDF),
    /// 0 when unknown. It is the page size when the data has no page
    /// information segment, and the decoding work budget grows with it.
    width: u32 = 0,
    height: u32 = 0,
};

pub const Image = struct {
    width: u32,
    height: u32,
    /// Packed rows of `(width + 7) / 8` bytes, most significant bit first,
    /// 1 = black. Bits right of the last column are 0.
    data: []u8,

    pub fn deinit(img: *Image, gpa: Allocator) void {
        gpa.free(img.data);
        img.* = undefined;
    }
};

/// Damage seen (in segments or parts of them), for the tests: the fixtures
/// have none.
var damaged_segments: if (builtin.is_test) u64 else void = if (builtin.is_test) 0 else {};

/// Decodes the page in `data`, after the segments in `globals` (empty when
/// there are none). Fails only when there is no page at all (InvalidData)
/// or the page is too large; the caller frees the result with `deinit`.
pub fn decode(gpa: Allocator, data: []const u8, globals: []const u8, opts: Options) Error!Image {
    return decodeBudget(gpa, data, globals, opts, workBudget(opts));
}

fn decodeBudget(gpa: Allocator, data: []const u8, globals: []const u8, opts: Options, budget: u64) Error!Image {
    var d: Decoder = .{
        .gpa = gpa,
        .opts = opts,
        .keep_arena = .init(gpa),
        .temp_arena = .init(gpa),
        .budget = budget,
    };
    defer d.deinit();
    try d.run(globals);
    try d.run(data);
    return d.finish();
}

// Limits

/// Symbols in one dictionary or available to one text region, and patterns
/// in one pattern dictionary.
const max_symbols = 1 << 20;
/// Lines of a custom Huffman table.
const max_table_lines = 1 << 16;
/// Widest or tallest bitmap of any kind.
const max_dim = 1 << 30;
/// Work charged for each symbol, symbol instance, height class, pattern
/// and segment on top of its pixels.
const item_cost = 64;
/// Work charged for each halftone grid cell on top of its pixels.
const cell_cost = 16;

/// Units of decoding work for one image: about one per pixel decoded (and
/// per row, however narrow), one per row and eight pixels drawn with a
/// combination operator, and one per bit of memory kept from one segment to
/// the next (bitmaps, symbol lists, tables, retained contexts), so these
/// never take more than an eighth of the budget in bytes. A page with one
/// generic region covering it costs about twice its area (the page and the
/// region bitmaps, and drawing one into the other); four times the image
/// area leaves room for dictionaries shared with other pages, and the floor
/// serves small images with large global dictionaries. A unit is a few
/// nanoseconds of decoding, so a hostile image costs about as much time as
/// a real one twice its size.
fn workBudget(opts: Options) u64 {
    const area = @as(u64, opts.width) * opts.height;
    return std.math.clamp(area *| 4, 1 << 26, 1 << 30);
}

// Bitmaps

const Op = enum(u3) { @"or", @"and", xor, xnor, replace };

fn opFrom(v: anytype) Op {
    return if (v <= 4) @fromBackingInt(@intCast(v)) else .@"or";
}

const Bitmap = struct {
    width: u32 = 0,
    height: u32 = 0,
    stride: usize = 0,
    data: []u8 = &.{},

    fn row(b: *const Bitmap, y: usize) []u8 {
        return b.data[y * b.stride ..][0..b.stride];
    }

    fn get(b: *const Bitmap, x: i64, y: i64) u1 {
        if (x < 0 or y < 0 or x >= b.width or y >= b.height) return 0;
        const xu: usize = @intCast(x);
        const yu: usize = @intCast(y);
        return @intCast((b.data[yu * b.stride + xu / 8] >> @intCast(7 - xu % 8)) & 1);
    }

    fn fill(b: *Bitmap, v: u1) void {
        @memset(b.data, if (v == 1) 0xFF else 0);
        if (v == 1) b.clearPadding();
    }

    /// Clears the bits right of the last column.
    fn clearPadding(b: *Bitmap) void {
        const tail = b.width % 8;
        if (tail == 0) return;
        const mask: u8 = @truncate(@as(u16, 0xFF00) >> @intCast(tail));
        for (0..b.height) |y| b.data[y * b.stride + b.stride - 1] &= mask;
    }
};

/// Draws `src` onto `dst` with its top left corner at (x, y), clipped.
/// Returns the work done: one unit per row plus one per eight pixels.
fn compose(dst: *Bitmap, src: *const Bitmap, x: i64, y: i64, op: Op) u64 {
    const x0 = @max(x, 0);
    const y0 = @max(y, 0);
    const x1 = @min(x +| @as(i64, src.width), @as(i64, dst.width));
    const y1 = @min(y +| @as(i64, src.height), @as(i64, dst.height));
    if (x0 >= x1 or y0 >= y1) return 0;
    const sx: usize = @intCast(x0 - x);
    const dx: usize = @intCast(x0);
    const w: usize = @intCast(x1 - x0);
    var yy = y0;
    while (yy < y1) : (yy += 1) {
        const drow = dst.row(@intCast(yy));
        const srow = src.row(@intCast(yy - y));
        switch (op) {
            inline else => |o| composeRow(o, drow, dx, srow, sx, w),
        }
    }
    return @as(u64, @intCast(y1 - y0)) * (1 + w / 8);
}

/// Combines `w` pixels of `s` starting at column `sx` into `d` at `dx`.
fn composeRow(comptime op: Op, d: []u8, dx: usize, s: []const u8, sx: usize, w: usize) void {
    if (dx % 8 == 0 and sx % 8 == 0) {
        const di = dx / 8;
        const si = sx / 8;
        const full = w / 8;
        for (d[di..][0..full], s[si..][0..full]) |*db, sb| db.* = apply(op, db.*, sb);
        if (w % 8 != 0) {
            const m: u8 = @truncate(@as(u16, 0xFF00) >> @intCast(w % 8));
            merge(op, &d[di + full], s[si + full], m);
        }
        return;
    }
    var done: usize = 0;
    while (done < w) : (done += 8) {
        const n = @min(8, w - done);
        const sb = sx + done;
        const si = sb / 8;
        var word: u16 = @as(u16, s[si]) << 8;
        if (si + 1 < s.len) word |= s[si + 1];
        const v: u8 = @truncate(word >> @intCast(8 - sb % 8));
        const m: u8 = @truncate(@as(u16, 0xFF00) >> @intCast(n));
        const db = dx + done;
        const di = db / 8;
        const ds: u3 = @intCast(db % 8);
        merge(op, &d[di], (v & m) >> ds, m >> ds);
        if (ds != 0) {
            const m2: u8 = @truncate(@as(u16, m) << @intCast(8 - @as(u4, ds)));
            if (m2 != 0) merge(op, &d[di + 1], @truncate(@as(u16, v & m) << @intCast(8 - @as(u4, ds))), m2);
        }
    }
}

inline fn apply(comptime op: Op, d: u8, s: u8) u8 {
    return switch (op) {
        .@"or" => d | s,
        .@"and" => d & s,
        .xor => d ^ s,
        .xnor => ~(d ^ s),
        .replace => s,
    };
}

inline fn merge(comptime op: Op, d: *u8, s: u8, m: u8) void {
    d.* = (d.* & ~m) | (apply(op, d.*, s) & m);
}

// The arithmetic decoder (T.88 Annex E, the MQ coder of JPEG 2000).

const Qe = struct { qe: u16, nmps: u8, nlps: u8, switch_: bool };

const qe_table = [47]Qe{
    .{ .qe = 0x5601, .nmps = 1, .nlps = 1, .switch_ = true },
    .{ .qe = 0x3401, .nmps = 2, .nlps = 6, .switch_ = false },
    .{ .qe = 0x1801, .nmps = 3, .nlps = 9, .switch_ = false },
    .{ .qe = 0x0AC1, .nmps = 4, .nlps = 12, .switch_ = false },
    .{ .qe = 0x0521, .nmps = 5, .nlps = 29, .switch_ = false },
    .{ .qe = 0x0221, .nmps = 38, .nlps = 33, .switch_ = false },
    .{ .qe = 0x5601, .nmps = 7, .nlps = 6, .switch_ = true },
    .{ .qe = 0x5401, .nmps = 8, .nlps = 14, .switch_ = false },
    .{ .qe = 0x4801, .nmps = 9, .nlps = 14, .switch_ = false },
    .{ .qe = 0x3801, .nmps = 10, .nlps = 14, .switch_ = false },
    .{ .qe = 0x3001, .nmps = 11, .nlps = 17, .switch_ = false },
    .{ .qe = 0x2401, .nmps = 12, .nlps = 18, .switch_ = false },
    .{ .qe = 0x1C01, .nmps = 13, .nlps = 20, .switch_ = false },
    .{ .qe = 0x1601, .nmps = 29, .nlps = 21, .switch_ = false },
    .{ .qe = 0x5601, .nmps = 15, .nlps = 14, .switch_ = true },
    .{ .qe = 0x5401, .nmps = 16, .nlps = 14, .switch_ = false },
    .{ .qe = 0x5101, .nmps = 17, .nlps = 15, .switch_ = false },
    .{ .qe = 0x4801, .nmps = 18, .nlps = 16, .switch_ = false },
    .{ .qe = 0x3801, .nmps = 19, .nlps = 17, .switch_ = false },
    .{ .qe = 0x3401, .nmps = 20, .nlps = 18, .switch_ = false },
    .{ .qe = 0x3001, .nmps = 21, .nlps = 19, .switch_ = false },
    .{ .qe = 0x2801, .nmps = 22, .nlps = 19, .switch_ = false },
    .{ .qe = 0x2401, .nmps = 23, .nlps = 20, .switch_ = false },
    .{ .qe = 0x2201, .nmps = 24, .nlps = 21, .switch_ = false },
    .{ .qe = 0x1C01, .nmps = 25, .nlps = 22, .switch_ = false },
    .{ .qe = 0x1801, .nmps = 26, .nlps = 23, .switch_ = false },
    .{ .qe = 0x1601, .nmps = 27, .nlps = 24, .switch_ = false },
    .{ .qe = 0x1401, .nmps = 28, .nlps = 25, .switch_ = false },
    .{ .qe = 0x1201, .nmps = 29, .nlps = 26, .switch_ = false },
    .{ .qe = 0x1101, .nmps = 30, .nlps = 27, .switch_ = false },
    .{ .qe = 0x0AC1, .nmps = 31, .nlps = 28, .switch_ = false },
    .{ .qe = 0x09C1, .nmps = 32, .nlps = 29, .switch_ = false },
    .{ .qe = 0x08A1, .nmps = 33, .nlps = 30, .switch_ = false },
    .{ .qe = 0x0521, .nmps = 34, .nlps = 31, .switch_ = false },
    .{ .qe = 0x0441, .nmps = 35, .nlps = 32, .switch_ = false },
    .{ .qe = 0x02A1, .nmps = 36, .nlps = 33, .switch_ = false },
    .{ .qe = 0x0221, .nmps = 37, .nlps = 34, .switch_ = false },
    .{ .qe = 0x0141, .nmps = 38, .nlps = 35, .switch_ = false },
    .{ .qe = 0x0111, .nmps = 39, .nlps = 36, .switch_ = false },
    .{ .qe = 0x0085, .nmps = 40, .nlps = 37, .switch_ = false },
    .{ .qe = 0x0049, .nmps = 41, .nlps = 38, .switch_ = false },
    .{ .qe = 0x0025, .nmps = 42, .nlps = 39, .switch_ = false },
    .{ .qe = 0x0015, .nmps = 43, .nlps = 40, .switch_ = false },
    .{ .qe = 0x0009, .nmps = 44, .nlps = 41, .switch_ = false },
    .{ .qe = 0x0005, .nmps = 45, .nlps = 42, .switch_ = false },
    .{ .qe = 0x0001, .nmps = 45, .nlps = 43, .switch_ = false },
    .{ .qe = 0x5601, .nmps = 46, .nlps = 46, .switch_ = false },
};

/// A coding context: the probability state index times two plus the MPS.
/// Zero is the initial state.
const Cx = u8;

/// The decoder of T.88 E.3 with the software conventions of T.800 C.3: the
/// C register holds Chigh in its upper 16 bits. Past the end of the data
/// it reads 0xFF bytes (1 bits), as at a marker.
const Mq = struct {
    data: []const u8,
    pos: usize = 0,
    c: u32 = 0,
    a: u32 = 0,
    ct: u32 = 0,

    fn init(data: []const u8) Mq {
        var d: Mq = .{ .data = data };
        d.c = @as(u32, d.byteAt(0)) << 16;
        d.byteIn();
        d.c <<= 7;
        d.ct -= 7;
        d.a = 0x8000;
        return d;
    }

    inline fn byteAt(d: *const Mq, i: usize) u8 {
        return if (i < d.data.len) d.data[i] else 0xFF;
    }

    fn byteIn(d: *Mq) void {
        if (d.byteAt(d.pos) == 0xFF) {
            const b1 = d.byteAt(d.pos + 1);
            if (b1 > 0x8F) {
                // A marker (or the end of the data): feed 1 bits.
                d.c +%= 0xFF00;
                d.ct = 8;
            } else {
                d.pos += 1;
                d.c +%= @as(u32, b1) << 9;
                d.ct = 7;
            }
        } else {
            d.pos += 1;
            d.c +%= @as(u32, d.byteAt(d.pos)) << 8;
            d.ct = 8;
        }
    }

    inline fn decode(d: *Mq, cx: *Cx) u1 {
        const state = cx.*;
        const q = qe_table[state >> 1];
        const qe: u32 = q.qe;
        var mps: u1 = @intCast(state & 1);
        var a = d.a - qe;
        var bit: u1 = undefined;
        var next: u8 = undefined;
        if ((d.c >> 16) < qe) {
            // The lower subinterval: the LPS, unless exchanged.
            if (a < qe) {
                bit = mps;
                next = q.nmps;
            } else {
                bit = ~mps;
                next = q.nlps;
                if (q.switch_) mps = ~mps;
            }
            a = qe;
        } else {
            d.c -= qe << 16;
            if (a & 0x8000 != 0) {
                d.a = a;
                return mps;
            }
            if (a < qe) {
                bit = ~mps;
                next = q.nlps;
                if (q.switch_) mps = ~mps;
            } else {
                bit = mps;
                next = q.nmps;
            }
        }
        cx.* = (next << 1) | mps;
        while (true) {
            if (d.ct == 0) d.byteIn();
            a <<= 1;
            d.c <<= 1;
            d.ct -= 1;
            if (a & 0x8000 != 0) break;
        }
        d.a = a;
        return bit;
    }
};

/// The contexts of one integer arithmetic decoding procedure (IADH, IADW,
/// ...), indexed by PREV.
const IntCx = [512]Cx;

/// The integer arithmetic decoding procedure (T.88 A.2); null is OOB.
fn decodeInt(mq: *Mq, cx: *IntCx) ?i64 {
    var prev: u32 = 1;
    const s = intBit(mq, cx, &prev);
    var len: u32 = 2;
    var offset: i64 = 0;
    if (intBit(mq, cx, &prev) == 1) {
        if (intBit(mq, cx, &prev) == 0) {
            len = 4;
            offset = 4;
        } else if (intBit(mq, cx, &prev) == 0) {
            len = 6;
            offset = 20;
        } else if (intBit(mq, cx, &prev) == 0) {
            len = 8;
            offset = 84;
        } else if (intBit(mq, cx, &prev) == 0) {
            len = 12;
            offset = 340;
        } else {
            len = 32;
            offset = 4436;
        }
    }
    var v: i64 = 0;
    for (0..len) |_| v = (v << 1) | intBit(mq, cx, &prev);
    v += offset;
    if (s == 1) return if (v == 0) null else -v;
    return v;
}

inline fn intBit(mq: *Mq, cx: *IntCx, prev: *u32) u1 {
    const b = mq.decode(&cx[prev.*]);
    const p = (prev.* << 1) | b;
    prev.* = if (prev.* < 256) p else (p & 511) | 256;
    return b;
}

/// The symbol ID decoding procedure (T.88 A.3) with `len` bits; `cx` has
/// 2^len entries.
fn decodeId(mq: *Mq, cx: []Cx, len: u6) u64 {
    var prev: u64 = 1;
    for (0..len) |_| prev = (prev << 1) | mq.decode(&cx[@intCast(prev)]);
    return prev - (@as(u64, 1) << len);
}

/// ceil(log2(n)), 0 for n <= 1.
fn ceilLog2(n: u64) u6 {
    if (n <= 1) return 0;
    return @intCast(64 - @clz(n - 1));
}

// Huffman tables (T.88 Annex B)

const LineKind = enum { normal, lower, upper, oob };

const Line = struct {
    preflen: u8,
    rangelen: u8,
    low: i64,
    kind: LineKind = .normal,
};

const HuffTable = struct {
    lines: []const Line,
    /// Line indices in code order: by prefix length, then table order.
    order: []const u32,
    /// Per prefix length: the first code, the number of codes and where
    /// they start in `order`.
    first: [33]u64 = @splat(0),
    count: [33]u32 = @splat(0),
    start: [33]u32 = @splat(0),
    max_len: u8 = 0,

    /// Decodes one value; null is OOB.
    fn decode(t: *const HuffTable, br: *BitReader) SegError!?i64 {
        var code: u64 = 0;
        var len: usize = 1;
        while (len <= t.max_len) : (len += 1) {
            code = (code << 1) | try br.readBit();
            const n = t.count[len];
            if (n != 0 and code >= t.first[len] and code - t.first[len] < n) {
                const line = t.lines[t.order[t.start[len] + @as(usize, @intCast(code - t.first[len]))]];
                return switch (line.kind) {
                    .oob => null,
                    .lower => line.low - try br.readBits(32),
                    .upper => line.low + try br.readBits(32),
                    .normal => line.low + try br.readBits(line.rangelen),
                };
            }
        }
        return error.InvalidData;
    }
};

/// Assigns the prefix codes of `t.lines` (T.88 B.3) and fills `order`
/// (one entry per line). Prefix lengths over 32 are refused.
fn assignCodes(t: *HuffTable, order: []u32) error{InvalidData}!void {
    var count: [33]u32 = @splat(0);
    var max_len: u8 = 0;
    for (t.lines) |l| {
        if (l.preflen > 32) return error.InvalidData;
        if (l.preflen == 0) continue;
        count[l.preflen] += 1;
        max_len = @max(max_len, l.preflen);
    }
    var first: [33]u64 = @splat(0);
    var start: [33]u32 = @splat(0);
    var code: u64 = 0;
    var idx: u32 = 0;
    for (1..33) |len| {
        code = (code + count[len - 1]) * 2;
        first[len] = code;
        start[len] = idx;
        idx += count[len];
    }
    var fill = start;
    for (t.lines, 0..) |l, i| {
        if (l.preflen == 0) continue;
        order[fill[l.preflen]] = @intCast(i);
        fill[l.preflen] += 1;
    }
    t.order = order[0..idx];
    t.first = first;
    t.count = count;
    t.start = start;
    t.max_len = max_len;
}

fn ln(preflen: u8, rangelen: u8, low: i64) Line {
    return .{ .preflen = preflen, .rangelen = rangelen, .low = low };
}

fn lowerLine(preflen: u8, low: i64) Line {
    return .{ .preflen = preflen, .rangelen = 32, .low = low, .kind = .lower };
}

fn upperLine(preflen: u8, low: i64) Line {
    return .{ .preflen = preflen, .rangelen = 32, .low = low, .kind = .upper };
}

fn oobLine(preflen: u8) Line {
    return .{ .preflen = preflen, .rangelen = 0, .low = 0, .kind = .oob };
}

fn stdTable(comptime lines: []const Line) HuffTable {
    comptime {
        @setEvalBranchQuota(20_000);
        var order: [lines.len]u32 = undefined;
        var t: HuffTable = .{ .lines = lines, .order = &.{} };
        assignCodes(&t, &order) catch unreachable;
        const final = order;
        t.order = final[0..t.order.len];
        return t;
    }
}

/// The standard tables B.1 to B.15, in the order of their lines in T.88
/// (the lower range, upper range and OOB lines last).
const std_tables = [15]HuffTable{
    stdTable(&.{ ln(1, 4, 0), ln(2, 8, 16), ln(3, 16, 272), upperLine(3, 65808) }),
    stdTable(&.{ ln(1, 0, 0), ln(2, 0, 1), ln(3, 0, 2), ln(4, 3, 3), ln(5, 6, 11), upperLine(6, 75), oobLine(6) }),
    stdTable(&.{ ln(8, 8, -256), ln(1, 0, 0), ln(2, 0, 1), ln(3, 0, 2), ln(4, 3, 3), ln(5, 6, 11), lowerLine(8, -257), upperLine(7, 75), oobLine(6) }),
    stdTable(&.{ ln(1, 0, 1), ln(2, 0, 2), ln(3, 0, 3), ln(4, 3, 4), ln(5, 6, 12), upperLine(5, 76) }),
    stdTable(&.{ ln(7, 8, -255), ln(1, 0, 1), ln(2, 0, 2), ln(3, 0, 3), ln(4, 3, 4), ln(5, 6, 12), lowerLine(7, -256), upperLine(6, 76) }),
    stdTable(&.{
        ln(5, 10, -2048), ln(4, 9, -1024), ln(4, 8, -512),      ln(4, 7, -256),     ln(5, 6, -128),
        ln(5, 5, -64),    ln(4, 5, -32),   ln(2, 7, 0),         ln(3, 7, 128),      ln(3, 8, 256),
        ln(4, 9, 512),    ln(4, 10, 1024), lowerLine(6, -2049), upperLine(6, 2048),
    }),
    stdTable(&.{
        ln(4, 9, -1024), ln(3, 8, -512), ln(4, 7, -256),  ln(5, 6, -128),      ln(5, 5, -64),
        ln(4, 5, -32),   ln(4, 5, 0),    ln(5, 5, 32),    ln(5, 6, 64),        ln(4, 7, 128),
        ln(3, 8, 256),   ln(3, 9, 512),  ln(3, 10, 1024), lowerLine(5, -1025), upperLine(5, 2048),
    }),
    stdTable(&.{
        ln(8, 3, -15), ln(9, 1, -7),  ln(8, 1, -5),   ln(9, 0, -3),      ln(7, 0, -2),
        ln(4, 0, -1),  ln(2, 1, 0),   ln(5, 0, 2),    ln(6, 0, 3),       ln(3, 4, 4),
        ln(6, 1, 20),  ln(4, 4, 22),  ln(4, 5, 38),   ln(5, 6, 70),      ln(5, 7, 134),
        ln(6, 7, 262), ln(7, 8, 390), ln(6, 10, 646), lowerLine(9, -16), upperLine(9, 1670),
        oobLine(2),
    }),
    stdTable(&.{
        ln(8, 4, -31),      ln(9, 2, -15), ln(8, 2, -11), ln(9, 1, -7),    ln(7, 1, -5),
        ln(4, 1, -3),       ln(3, 1, -1),  ln(3, 1, 1),   ln(5, 1, 3),     ln(6, 1, 5),
        ln(3, 5, 7),        ln(6, 2, 39),  ln(4, 5, 43),  ln(4, 6, 75),    ln(5, 7, 139),
        ln(5, 8, 267),      ln(6, 8, 523), ln(7, 9, 779), ln(6, 11, 1291), lowerLine(9, -32),
        upperLine(9, 3339), oobLine(2),
    }),
    stdTable(&.{
        ln(7, 4, -21), ln(8, 0, -5),    ln(7, 0, -4),    ln(5, 0, -3),      ln(2, 2, -2),
        ln(5, 0, 2),   ln(6, 0, 3),     ln(7, 0, 4),     ln(8, 0, 5),       ln(2, 6, 6),
        ln(5, 5, 70),  ln(6, 5, 102),   ln(6, 6, 134),   ln(6, 7, 198),     ln(6, 8, 326),
        ln(6, 9, 582), ln(6, 10, 1094), ln(7, 11, 2118), lowerLine(8, -22), upperLine(8, 4166),
        oobLine(2),
    }),
    stdTable(&.{
        ln(1, 0, 1),  ln(2, 1, 2),  ln(4, 0, 4),       ln(4, 1, 5),  ln(5, 1, 7),
        ln(5, 2, 9),  ln(6, 2, 13), ln(7, 2, 17),      ln(7, 3, 21), ln(7, 4, 29),
        ln(7, 5, 45), ln(7, 6, 77), upperLine(7, 141),
    }),
    stdTable(&.{
        ln(1, 0, 1),  ln(2, 0, 2),  ln(3, 1, 3),      ln(5, 0, 5),  ln(5, 1, 6),
        ln(6, 1, 8),  ln(7, 0, 10), ln(7, 1, 11),     ln(7, 2, 13), ln(7, 3, 17),
        ln(7, 4, 25), ln(8, 5, 41), upperLine(8, 73),
    }),
    stdTable(&.{
        ln(1, 0, 1),  ln(3, 0, 2),  ln(4, 0, 3),       ln(5, 0, 4),  ln(4, 1, 5),
        ln(3, 3, 7),  ln(6, 1, 15), ln(6, 2, 17),      ln(6, 3, 21), ln(6, 4, 29),
        ln(6, 5, 45), ln(7, 6, 77), upperLine(7, 141),
    }),
    stdTable(&.{ ln(3, 0, -2), ln(3, 0, -1), ln(1, 0, 0), ln(3, 0, 1), ln(3, 0, 2) }),
    stdTable(&.{
        ln(7, 4, -24), ln(6, 2, -8),      ln(5, 1, -4),     ln(4, 0, -2), ln(3, 0, -1),
        ln(1, 0, 0),   ln(3, 0, 1),       ln(4, 0, 2),      ln(5, 1, 3),  ln(6, 2, 5),
        ln(7, 4, 9),   lowerLine(7, -25), upperLine(7, 25),
    }),
};

/// Standard table B.n.
fn tableB(n: usize) *const HuffTable {
    return &std_tables[n - 1];
}

/// Reads bits most significant first; fails at the end of the data.
const BitReader = struct {
    data: []const u8,
    /// Offset of the next bit.
    pos: u64 = 0,

    fn readBit(r: *BitReader) error{EndOfData}!u1 {
        const byte = r.pos >> 3;
        if (byte >= r.data.len) return error.EndOfData;
        const b: u1 = @intCast((r.data[@intCast(byte)] >> @intCast(7 - (r.pos & 7))) & 1);
        r.pos += 1;
        return b;
    }

    /// Reads `n` <= 32 bits as an unsigned number.
    fn readBits(r: *BitReader, n: u32) error{EndOfData}!i64 {
        var v: i64 = 0;
        for (0..n) |_| v = (v << 1) | try r.readBit();
        return v;
    }

    fn alignByte(r: *BitReader) void {
        r.pos = (r.pos + 7) & ~@as(u64, 7);
    }

    /// The byte offset of the next bit, which must be byte-aligned.
    fn byteOffset(r: *const BitReader) usize {
        return @intCast(@min(r.pos >> 3, r.data.len));
    }

    fn skipBytes(r: *BitReader, n: u64) void {
        r.pos +|= n *| 8;
    }
};

/// Big-endian fields of a segment.
const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn int(r: *Reader, comptime T: type) error{EndOfData}!T {
        const n = @sizeOf(T);
        if (r.data.len - r.pos < n) return error.EndOfData;
        const v = std.mem.readInt(T, r.data[r.pos..][0..n], .big);
        r.pos += n;
        return v;
    }

    fn rest(r: *const Reader) []const u8 {
        return r.data[r.pos..];
    }
};

// Generic region decoding (T.88 6.2)

const GenericParams = struct {
    template: u2,
    /// EXTTEMPLATE: template 0 with twelve adaptive pixels (T.88 Amd.2).
    ext: bool = false,
    tpgdon: bool = false,
    /// Adaptive template pixels: `atCount` of them.
    at: [12][2]i32,
    /// Pixels to leave 0 without decoding them (halftone gray-scale planes).
    skip: ?*const Bitmap = null,
};

/// The number of adaptive template pixels.
fn atCount(template: u2, ext: bool) usize {
    return if (template != 0) 1 else if (ext) 12 else 4;
}

/// The nominal places of the adaptive template pixels (T.88 Table 5).
/// Entries past `atCount` are unused (the four of template 0 serve the
/// gray-scale planes of halftone regions, 6.6.5.2).
fn nominalAt(template: u2, ext: bool) [12][2]i32 {
    if (template == 0 and ext) return nominal_ext_at;
    var at: [12][2]i32 = @splat(.{ 0, 0 });
    at[0..4].* = switch (template) {
        0, 1 => .{ .{ 3, -1 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } },
        2, 3 => .{ .{ 2, -1 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } },
    };
    return at;
}

/// A1 to A12 of the extended template (Amd.2 Figure 3(b)): the pixels of
/// template 0 except the four fixed ones, (-1, 0), (-1, -1), (0, -1) and
/// (1, -1).
const nominal_ext_at = [12][2]i32{
    .{ -2, 0 }, .{ 0, -2 }, .{ -2, -1 }, .{ -1, -2 }, .{ 1, -2 },  .{ 2, -1 },
    .{ -3, 0 }, .{ -4, 0 }, .{ 2, -2 },  .{ 3, -1 },  .{ -2, -2 }, .{ -3, -1 },
};

fn genericStatsSize(template: u2) usize {
    return switch (template) {
        0 => 1 << 16,
        1 => 1 << 13,
        2, 3 => 1 << 10,
    };
}

/// The context of the typical prediction bit SLTP, per template (the
/// extended template's is template 0's).
const sltp_context = [4]u32{ 0x9B25, 0x0795, 0x00E5, 0x0195 };

/// Where each template's pixels go in the context: in raster order, the
/// last pixel at bit 0, as in jbig2dec and T.88 Figures 8 to 11 (the
/// numbering matters only for SLTP, whose context is shared with the pixel
/// context of the same number). Pixels of the current row are x-1, x-2,
/// ... from bit 0 up; rows y-1 and y-2 contribute `n` consecutive pixels
/// from x+r leftwards, x+r at bit `s`. With the adaptive pixels at their
/// nominal places they are part of these runs; otherwise they are fetched
/// one by one into `at_bits` (A1 first).
const Layout = struct {
    nc: u5,
    r1: u5,
    n1: u5,
    s1: u5,
    r2: u5 = 0,
    n2: u5 = 0,
    s2: u5 = 0,
    at_bits: []const u5 = &.{},
};

fn layout(comptime template: u2, comptime ext: bool, comptime nominal: bool) Layout {
    // The extended template away from its nominal places: the fixed pixels
    // (-1, 0) at bit 0 and (1, -1), (0, -1), (-1, -1) at bits 6 to 8.
    if (ext and !nominal) return .{ .nc = 1, .r1 = 1, .n1 = 3, .s1 = 6, .at_bits = &.{ 1, 13, 9, 14, 12, 5, 2, 3, 11, 4, 15, 10 } };
    return switch (template) {
        0 => if (nominal)
            .{ .nc = 4, .r1 = 3, .n1 = 7, .s1 = 4, .r2 = 2, .n2 = 5, .s2 = 11 }
        else
            .{ .nc = 4, .r1 = 2, .n1 = 5, .s1 = 5, .r2 = 1, .n2 = 3, .s2 = 12, .at_bits = &.{ 4, 10, 11, 15 } },
        1 => if (nominal)
            .{ .nc = 3, .r1 = 3, .n1 = 6, .s1 = 3, .r2 = 2, .n2 = 4, .s2 = 9 }
        else
            .{ .nc = 3, .r1 = 2, .n1 = 5, .s1 = 4, .r2 = 2, .n2 = 4, .s2 = 9, .at_bits = &.{3} },
        2 => if (nominal)
            .{ .nc = 2, .r1 = 2, .n1 = 5, .s1 = 2, .r2 = 1, .n2 = 3, .s2 = 7 }
        else
            .{ .nc = 2, .r1 = 1, .n1 = 4, .s1 = 3, .r2 = 1, .n2 = 3, .s2 = 7, .at_bits = &.{2} },
        3 => if (nominal)
            .{ .nc = 4, .r1 = 2, .n1 = 6, .s1 = 4 }
        else
            .{ .nc = 4, .r1 = 1, .n1 = 5, .s1 = 5, .at_bits = &.{4} },
    };
}

/// Decodes a generic region with arithmetic coding into `bm`, which is all
/// 0. `stats` has `genericStatsSize(template)` contexts.
fn decodeGeneric(mq: *Mq, stats: []Cx, bm: *Bitmap, p: GenericParams) void {
    const ext = p.ext and p.template == 0;
    const n_at = atCount(p.template, ext);
    const nom = nominalAt(p.template, ext);
    var nominal = true;
    for (p.at[0..n_at], nom[0..n_at]) |a, b| {
        if (a[0] != b[0] or a[1] != b[1]) nominal = false;
    }
    // At their nominal places the extended template's pixels are template
    // 0's, in the same context bits.
    if (ext and !nominal) return genericRows(0, true, false, mq, stats, bm, p);
    switch (p.template) {
        inline else => |t| if (nominal) genericRows(t, false, true, mq, stats, bm, p) else genericRows(t, false, false, mq, stats, bm, p),
    }
}

inline fn pixel(row: []const u8, x: usize, limit: usize) u32 {
    if (x >= limit) return 0;
    return (row[x >> 3] >> @intCast(7 - (x & 7))) & 1;
}

fn genericRows(comptime t: u2, comptime ext: bool, comptime nominal: bool, mq: *Mq, stats: []Cx, bm: *Bitmap, p: GenericParams) void {
    const lay = comptime layout(t, ext, nominal);
    const mc: u32 = (1 << lay.nc) - 1;
    const m1: u32 = (1 << lay.n1) - 1;
    const m2: u32 = (1 << lay.n2) - 1;
    const w: usize = bm.width;
    const wi: i64 = bm.width;
    // The row of each adaptive pixel (empty outside the bitmap; rows not
    // decoded yet are 0) and its column offset.
    var at_row: [lay.at_bits.len][]const u8 = undefined;
    var at_dx: [lay.at_bits.len]i64 = undefined;
    for (&at_dx, 0..) |*dx, k| dx.* = p.at[k][0];
    var ltp: u1 = 0;
    for (0..bm.height) |y| {
        if (p.tpgdon) {
            ltp ^= mq.decode(&stats[sltp_context[t]]);
            if (ltp == 1) {
                // The row is a copy of the one above (white for the first).
                if (y > 0) @memcpy(bm.row(y), bm.row(y - 1));
                continue;
            }
        }
        const row = bm.row(y);
        const lim1: usize = if (y >= 1) w else 0;
        const lim2: usize = if (y >= 2) w else 0;
        const row1: []const u8 = if (y >= 1) bm.row(y - 1) else &.{};
        const row2: []const u8 = if (y >= 2) bm.row(y - 2) else &.{};
        for (&at_row, 0..) |*ar, k| ar.* = refRow(bm, @as(i64, @intCast(y)) + p.at[k][1]);
        var c: u32 = 0;
        var w1: u32 = 0;
        var w2: u32 = 0;
        for (0..lay.r1 + 1) |i| w1 = (w1 << 1) | pixel(row1, i, lim1);
        if (lay.n2 > 0) {
            for (0..lay.r2 + 1) |i| w2 = (w2 << 1) | pixel(row2, i, lim2);
        }
        for (0..w) |x| {
            var bit: u1 = 0;
            const skipped = if (p.skip) |s| s.get(@intCast(x), @intCast(y)) == 1 else false;
            if (!skipped) {
                var cx: u32 = c | (w1 << lay.s1) | (w2 << lay.s2);
                if (!nominal) {
                    const xi: i64 = @intCast(x);
                    inline for (lay.at_bits, 0..) |b, k| {
                        cx |= refPixel(at_row[k], xi + at_dx[k], wi) << b;
                    }
                }
                bit = mq.decode(&stats[cx]);
                if (bit == 1) row[x >> 3] |= @as(u8, 0x80) >> @intCast(x & 7);
            }
            c = ((c << 1) | bit) & mc;
            w1 = ((w1 << 1) | pixel(row1, x + 1 + lay.r1, lim1)) & m1;
            if (lay.n2 > 0) w2 = ((w2 << 1) | pixel(row2, x + 1 + lay.r2, lim2)) & m2;
        }
    }
}

// Generic refinement region decoding (T.88 6.3)

const RefineParams = struct {
    template: u1,
    tpgron: bool = false,
    reference: *const Bitmap,
    /// GRREFERENCEDX, GRREFERENCEDY: the reference pixel of (x, y) is at
    /// (x - dx, y - dy).
    dx: i64 = 0,
    dy: i64 = 0,
    at: [2][2]i32 = nominal_rat,
};

const nominal_rat = [2][2]i32{ .{ -1, -1 }, .{ -1, -1 } };

fn refineStatsSize(template: u1) usize {
    return if (template == 0) 1 << 13 else 1 << 10;
}

/// The context of SLTP: only the reference pixel of (x, y) is 1, as in
/// pdf.js. (jbig2dec takes 0x40 for template 1, the pixel to the right.)
const refine_sltp_context = [2]u32{ 0x100, 0x80 };

/// Decodes a refinement region into `bm`, which is all 0. The context
/// numbering follows jbig2dec. Pixels of each row come from 3-pixel windows
/// (bit 0 the rightmost) of the row above and of the three reference rows
/// around the reference pixel.
fn decodeRefinement(mq: *Mq, stats: []Cx, bm: *Bitmap, p: RefineParams) void {
    if (p.template == 1) return refineRows(1, true, mq, stats, bm, p);
    if (std.meta.eql(p.at, nominal_rat)) refineRows(0, true, mq, stats, bm, p) else refineRows(0, false, mq, stats, bm, p);
}

inline fn refPixel(row: []const u8, x: i64, w: i64) u32 {
    if (x < 0 or x >= w or row.len == 0) return 0;
    const xu: usize = @intCast(x);
    return (row[xu >> 3] >> @intCast(7 - (xu & 7))) & 1;
}

fn refRow(ref: *const Bitmap, y: i64) []const u8 {
    if (y < 0 or y >= ref.height) return &.{};
    return ref.row(@intCast(y));
}

fn refineRows(comptime t: u1, comptime nominal: bool, mq: *Mq, stats: []Cx, bm: *Bitmap, p: RefineParams) void {
    const w: usize = bm.width;
    const ref = p.reference;
    const rw: i64 = ref.width;
    var ltp: u1 = 0;
    for (0..bm.height) |y| {
        if (p.tpgron) ltp ^= mq.decode(&stats[refine_sltp_context[t]]);
        const row = bm.row(y);
        const lim1: usize = if (y >= 1) w else 0;
        const row1: []const u8 = if (y >= 1) bm.row(y - 1) else &.{};
        const ry: i64 = @as(i64, @intCast(y)) - p.dy;
        const ra = refRow(ref, ry - 1);
        const rb = refRow(ref, ry);
        const rc = refRow(ref, ry + 1);
        var rx: i64 = -p.dx;
        var cur: u32 = (pixel(row1, 0, lim1) << 1) | pixel(row1, 1, lim1);
        var wa: u32 = (refPixel(ra, rx - 1, rw) << 2) | (refPixel(ra, rx, rw) << 1) | refPixel(ra, rx + 1, rw);
        var wb: u32 = (refPixel(rb, rx - 1, rw) << 2) | (refPixel(rb, rx, rw) << 1) | refPixel(rb, rx + 1, rw);
        var wc: u32 = (refPixel(rc, rx - 1, rw) << 2) | (refPixel(rc, rx, rw) << 1) | refPixel(rc, rx + 1, rw);
        var c: u32 = 0;
        for (0..w) |x| {
            var bit: u1 = undefined;
            var typical = false;
            if (ltp == 1) {
                // Typical prediction: a pixel whose reference neighbourhood
                // is uniform takes its value.
                if (wa == 7 and wb == 7 and wc == 7) {
                    bit = 1;
                    typical = true;
                } else if (wa == 0 and wb == 0 and wc == 0) {
                    bit = 0;
                    typical = true;
                }
            }
            if (!typical) {
                var cx: u32 = undefined;
                if (t == 0) {
                    if (nominal) {
                        cx = c | (cur << 1) | (wc << 4) | (wb << 7) | (wa << 10);
                    } else {
                        const xi: i64 = @intCast(x);
                        const yi: i64 = @intCast(y);
                        const a1 = bm.get(xi + p.at[0][0], yi + p.at[0][1]);
                        const a2 = ref.get(rx + p.at[1][0], ry + p.at[1][1]);
                        cx = c | ((cur & 3) << 1) | (@as(u32, a1) << 3) | (wc << 4) | (wb << 7) | ((wa & 3) << 10) | (@as(u32, a2) << 12);
                    }
                } else {
                    cx = c | (cur << 1) | ((wc & 3) << 4) | (wb << 6) | (((wa >> 1) & 1) << 9);
                }
                bit = mq.decode(&stats[cx]);
            }
            if (bit == 1) row[x >> 3] |= @as(u8, 0x80) >> @intCast(x & 7);
            c = bit;
            cur = ((cur << 1) | pixel(row1, x + 2, lim1)) & 7;
            wa = ((wa << 1) | refPixel(ra, rx + 2, rw)) & 7;
            wb = ((wb << 1) | refPixel(rb, rx + 2, rw)) & 7;
            wc = ((wc << 1) | refPixel(rc, rx + 2, rw)) & 7;
            rx += 1;
        }
    }
}

// Segments

const SegError = error{ InvalidData, EndOfData, LimitExceeded, ImageTooLarge } || Allocator.Error;

const Kind = struct {
    const symbol_dictionary = 0;
    const text_intermediate = 4;
    const text_immediate = 6;
    const text_lossless = 7;
    const pattern_dictionary = 16;
    const halftone_intermediate = 20;
    const halftone_immediate = 22;
    const halftone_lossless = 23;
    const generic_intermediate = 36;
    const generic_immediate = 38;
    const generic_lossless = 39;
    const refinement_intermediate = 40;
    const refinement_immediate = 42;
    const refinement_lossless = 43;
    const page_information = 48;
    const end_of_page = 49;
    const end_of_stripe = 50;
    const end_of_file = 51;
    const profiles = 52;
    const tables = 53;
    const colour_palette = 54;
    const extension = 62;
};

const Segment = struct {
    number: u32,
    kind: u6,
    refs: []const u32,
    data: []const u8,
    /// The row count at the end of an immediate generic region whose length
    /// was unknown.
    rows: ?u32 = null,

    /// Region segments draw onto the page; intermediate ones are kept for
    /// refinement instead.
    fn immediate(s: Segment) bool {
        return s.kind & 2 != 0;
    }
};

const Header = struct {
    number: u32,
    kind: u6,
    refs: []const u32,
    length: u32,
    /// Offset of the segment's data (sequential organization).
    data_start: usize,
};

const file_id = [8]u8{ 0x97, 0x4A, 0x42, 0x32, 0x0D, 0x0A, 0x1A, 0x0A };

const RegionInfo = struct {
    width: u32,
    height: u32,
    x: i64,
    y: i64,
    op: Op,
    /// COLEXTFLAG (T.88 Amd.3): a coloured generic or text region.
    colour: bool = false,
};

fn regionInfo(r: *Reader) SegError!RegionInfo {
    const w = try r.int(u32);
    const h = try r.int(u32);
    const x = try r.int(u32);
    const y = try r.int(u32);
    const flags = try r.int(u8);
    return .{ .width = w, .height = h, .x = x, .y = y, .op = opFrom(flags & 7), .colour = flags & 8 != 0 };
}

/// The background of a coloured region is transparent (T.88 6.2.7, 6.4.5):
/// only its 1 pixels go onto the page.
fn colourOnPage(info: *RegionInfo) void {
    if (info.colour) info.op = .@"or";
}

/// Reads `n` adaptive template pixels.
fn readAt(r: *Reader, at: [][2]i32) SegError!void {
    for (at) |*a| {
        a[0] = try r.int(i8);
        a[1] = try r.int(i8);
    }
}

const SymbolDict = struct {
    exported: []const Bitmap,
    /// Coding contexts kept for a later dictionary ("bitmap coding context
    /// retained").
    gb_stats: ?[]const Cx = null,
    gr_stats: ?[]const Cx = null,
};

const Result = union(enum) {
    symbols: SymbolDict,
    patterns: []const Bitmap,
    table: *const HuffTable,
    region: struct { bm: Bitmap, info: RegionInfo },
};

const Page = struct {
    bm: Bitmap,
    /// Storage of `bm.data` (gpa), with room to grow.
    buf: []u8,
    default_pixel: u1,
    /// The height was unknown (striped page): end-of-stripe segments and
    /// regions below the bottom make it grow, up to `max_rows`.
    growable: bool,
    max_rows: u32,
};

const Decoder = struct {
    gpa: Allocator,
    opts: Options,
    /// Segment results that later segments may refer to.
    keep_arena: std.heap.ArenaAllocator,
    /// Scratch space of the segment being decoded.
    temp_arena: std.heap.ArenaAllocator,
    budget: u64,
    page: ?Page = null,
    results: std.AutoHashMapUnmanaged(u32, Result) = .empty,
    /// An end of page or file, or a second page, ends the stream.
    stop: bool = false,

    fn deinit(d: *Decoder) void {
        if (d.page) |p| d.gpa.free(p.buf);
        d.keep_arena.deinit();
        d.temp_arena.deinit();
    }

    fn keep(d: *Decoder) Allocator {
        return d.keep_arena.allocator();
    }

    fn temp(d: *Decoder) Allocator {
        return d.temp_arena.allocator();
    }

    fn charge(d: *Decoder, n: u64) error{LimitExceeded}!void {
        if (n > d.budget) {
            d.budget = 0;
            return error.LimitExceeded;
        }
        d.budget -= n;
    }

    /// A white bitmap. Bitmaps too large for what is left of the budget
    /// fail the segment without ending decoding. Decoding goes row by row,
    /// so a row of width 0 costs as much as one pixel.
    fn newBitmap(d: *Decoder, alloc: Allocator, w: u64, h: u64) SegError!Bitmap {
        if (w > max_dim or h > max_dim) return error.InvalidData;
        const area = @max(w, 1) * h;
        if (area > d.budget) return error.InvalidData;
        try d.charge(area + item_cost);
        const stride: usize = @intCast((w + 7) / 8);
        const data = try alloc.alloc(u8, stride * @as(usize, @intCast(h)));
        @memset(data, 0);
        return .{ .width = @intCast(w), .height = @intCast(h), .stride = stride, .data = data };
    }

    /// Charges for `n` items of type T kept beyond the current segment.
    fn chargeKept(d: *Decoder, comptime T: type, n: usize) error{LimitExceeded}!void {
        try d.charge(@as(u64, n) *| (@sizeOf(T) * 8));
    }

    /// Fresh arithmetic coding contexts.
    fn stats(d: *Decoder, n: usize) SegError![]Cx {
        try d.charge(n / 16);
        const s = try d.temp().alloc(Cx, n);
        @memset(s, 0);
        return s;
    }

    fn run(d: *Decoder, bytes: []const u8) Error!void {
        d.stop = false;
        var pos: usize = 0;
        var random_access = false;
        if (bytes.len >= 9 and std.mem.eql(u8, bytes[0..8], &file_id)) {
            const flags = bytes[8];
            // The number of pages follows unless it is unknown.
            pos = if (flags & 2 == 0) 13 else 9;
            random_access = flags & 1 == 0;
        }
        if (random_access) return d.runRandomAccess(bytes, pos);
        while (!d.stop and d.budget > 0) {
            const h = (try d.parseHeader(bytes, pos)) orelse break;
            var seg: Segment = .{ .number = h.number, .kind = h.kind, .refs = h.refs, .data = &.{} };
            const start = h.data_start;
            if (h.length == 0xFFFFFFFF) {
                if (!isGeneric(h.kind)) break;
                const end = findRegionEnd(bytes, start);
                seg.data = bytes[start..end.data_end];
                seg.rows = end.rows;
                pos = end.data_end;
            } else {
                const end = @min(start +| h.length, bytes.len);
                seg.data = bytes[start..end];
                pos = end;
            }
            try d.process(seg);
        }
    }

    /// Random-access organization: all segment headers, then the data of
    /// each in the same order.
    fn runRandomAccess(d: *Decoder, bytes: []const u8, start: usize) Error!void {
        var headers: std.ArrayList(Header) = .empty;
        var pos = start;
        while (try d.parseHeader(bytes, pos)) |h| {
            if (h.length == 0xFFFFFFFF) break;
            try headers.append(d.keep(), h);
            pos = h.data_start;
            if (h.kind == Kind.end_of_file) break;
        }
        for (headers.items) |h| {
            if (d.stop or d.budget == 0) break;
            const end = @min(pos +| h.length, bytes.len);
            try d.process(.{ .number = h.number, .kind = h.kind, .refs = h.refs, .data = bytes[pos..end] });
            pos = end;
        }
    }

    /// Parses the segment header at `pos` (T.88 7.2); null at the end of
    /// the data or at a header that makes no sense.
    fn parseHeader(d: *Decoder, bytes: []const u8, pos: usize) Allocator.Error!?Header {
        var r: Reader = .{ .data = bytes, .pos = pos };
        const number = r.int(u32) catch return null;
        const flags = r.int(u8) catch return null;
        const rts = r.int(u8) catch return null;
        var count: u32 = rts >> 5;
        if (count == 7) {
            // Long form: a 29-bit count, then one retention bit for this
            // segment and one per referred-to segment.
            r.pos -= 1;
            count = (r.int(u32) catch return null) & 0x1FFFFFFF;
            const retention = (@as(u64, count) + 8) / 8;
            if (retention > bytes.len - r.pos) return null;
            r.pos += @intCast(retention);
        } else if (count > 4) {
            return null;
        }
        const size: usize = if (number <= 256) 1 else if (number <= 65536) 2 else 4;
        if (@as(u64, count) * size > bytes.len - r.pos) return null;
        const refs = try d.keep().alloc(u32, count);
        for (refs) |*ref| {
            ref.* = switch (size) {
                1 => r.int(u8) catch unreachable,
                2 => r.int(u16) catch unreachable,
                else => r.int(u32) catch unreachable,
            };
        }
        // Page association: 1 or 4 bytes. There is only one page.
        if (flags & 0x40 != 0) {
            _ = r.int(u32) catch return null;
        } else {
            _ = r.int(u8) catch return null;
        }
        const length = r.int(u32) catch return null;
        return .{ .number = number, .kind = @intCast(flags & 0x3F), .refs = refs, .length = length, .data_start = r.pos };
    }

    fn process(d: *Decoder, s: Segment) Error!void {
        defer _ = d.temp_arena.reset(.{ .retain_with_limit = 1 << 20 });
        d.charge(item_cost) catch return;
        d.dispatch(s) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ImageTooLarge => return error.ImageTooLarge,
            error.LimitExceeded => d.stop = true,
            // A damaged segment: what it decoded is kept, decoding goes on.
            error.InvalidData, error.EndOfData => if (builtin.is_test) {
                damaged_segments += 1;
            },
        };
    }

    fn dispatch(d: *Decoder, s: Segment) SegError!void {
        switch (s.kind) {
            Kind.page_information => try d.pageInformation(s),
            Kind.end_of_page, Kind.end_of_file => d.stop = true,
            Kind.end_of_stripe => {
                var r: Reader = .{ .data = s.data };
                try d.growPage(@as(u64, try r.int(u32)) + 1);
            },
            Kind.symbol_dictionary => try d.symbolDictionary(s),
            Kind.text_intermediate, Kind.text_immediate, Kind.text_lossless => try d.textRegion(s),
            Kind.pattern_dictionary => try d.patternDictionary(s),
            Kind.halftone_intermediate, Kind.halftone_immediate, Kind.halftone_lossless => try d.halftoneRegion(s),
            Kind.generic_intermediate, Kind.generic_immediate, Kind.generic_lossless => try d.genericRegion(s),
            Kind.refinement_intermediate, Kind.refinement_immediate, Kind.refinement_lossless => try d.refinementRegion(s),
            Kind.tables => try d.tableSegment(s),
            // Profiles only name restrictions the data keeps to (T.88
            // Annex F); the extensions T.88 defines are comments (7.4.15);
            // palettes hold the colours of coloured regions, which a PDF
            // image cannot show (see the top of the file). Other types are
            // reserved.
            Kind.profiles, Kind.extension, Kind.colour_palette => {},
            else => {},
        }
    }

    // Pages

    fn pageInformation(d: *Decoder, s: Segment) SegError!void {
        if (d.page != null) {
            // A second page: only the first is decoded.
            d.stop = true;
            return;
        }
        var r: Reader = .{ .data = s.data };
        const w = try r.int(u32);
        const h = try r.int(u32);
        _ = try r.int(u32); // resolution
        _ = try r.int(u32);
        const flags = try r.int(u8);
        const unknown = h == 0xFFFFFFFF;
        // A page that may hold coloured regions has a transparent
        // background, whatever its default pixel value (T.88 7.4.8.5).
        const default_pixel: u1 = if (flags & 0x80 != 0) 0 else @intCast((flags >> 2) & 1);
        try d.createPage(w, if (unknown) 0 else h, default_pixel, unknown);
    }

    fn createPage(d: *Decoder, w: u32, h: u32, default_pixel: u1, growable: bool) SegError!void {
        if (@as(u64, w) * @max(h, 1) > d.opts.max_pixels) return error.ImageTooLarge;
        const stride: usize = (@as(usize, w) + 7) / 8;
        const max_rows: u32 = if (growable) @intCast(@min(d.opts.max_pixels / @max(@as(u64, w), 1), std.math.maxInt(u32))) else h;
        const buf = try d.gpa.alloc(u8, stride * h);
        var bm: Bitmap = .{ .width = w, .height = h, .stride = stride, .data = buf };
        bm.fill(default_pixel);
        d.page = .{ .bm = bm, .buf = buf, .default_pixel = default_pixel, .growable = growable, .max_rows = max_rows };
    }

    /// Makes a page of unknown height at least `rows` tall.
    fn growPage(d: *Decoder, rows: u64) SegError!void {
        if (d.page == null) return;
        const p = &d.page.?;
        if (!p.growable or rows <= p.bm.height) return;
        const h: u32 = @intCast(@min(rows, p.max_rows));
        if (h <= p.bm.height) return;
        const size = p.bm.stride * h;
        if (size > p.buf.len) {
            const cap = @max(size, @min(p.buf.len *| 2, p.bm.stride * @as(usize, p.max_rows)));
            p.buf = try d.gpa.realloc(p.buf, cap);
        }
        const old_h = p.bm.height;
        p.bm.data = p.buf[0..size];
        p.bm.height = h;
        @memset(p.bm.data[old_h * p.bm.stride ..], if (p.default_pixel == 1) 0xFF else 0);
        if (p.default_pixel == 1) p.bm.clearPadding();
    }

    /// Draws a region onto the page.
    fn drawOnPage(d: *Decoder, bm: *const Bitmap, info: RegionInfo) SegError!void {
        if (d.page == null) {
            // No page information: assume the image size.
            if (d.opts.width == 0 or d.opts.height == 0) return;
            try d.createPage(d.opts.width, d.opts.height, 0, false);
        }
        if (d.page.?.growable and info.y >= 0) try d.growPage(@as(u64, @intCast(info.y)) +| bm.height);
        try d.charge(compose(&d.page.?.bm, bm, info.x, info.y, info.op));
    }

    /// Where a region decodes to: scratch space if it goes onto the page,
    /// lasting space if it is kept for refinement.
    fn regionAllocator(d: *Decoder, s: Segment) Allocator {
        return if (s.immediate()) d.temp() else d.keep();
    }

    fn regionDone(d: *Decoder, s: Segment, bm: *const Bitmap, info: RegionInfo) SegError!void {
        if (s.immediate()) return d.drawOnPage(bm, info);
        try d.results.put(d.keep(), s.number, .{ .region = .{ .bm = bm.*, .info = info } });
    }

    // Generic and refinement regions

    fn genericRegion(d: *Decoder, s: Segment) SegError!void {
        var r: Reader = .{ .data = s.data };
        var info = try regionInfo(&r);
        const flags = try r.int(u8);
        const mmr = flags & 1 != 0;
        const template: u2 = @intCast((flags >> 1) & 3);
        // EXTTEMPLATE is used only with arithmetic template 0 (T.88 Amd.2,
        // Table 2).
        const ext = !mmr and template == 0 and flags & 0x10 != 0;
        var at = nominalAt(template, ext);
        if (!mmr) try readAt(&r, at[0..atCount(template, ext)]);
        var data = r.rest();
        // A coloured region ends with its colour ID (T.88 6.2.7). (In a
        // region of unknown length the row count comes last instead,
        // after the end marker: not coded data either.)
        if (info.colour) data = data[0..data.len -| 4];
        colourOnPage(&info);
        var height = info.height;
        if (s.rows) |rows| height = @min(height, rows);
        var bm = try d.newBitmap(d.regionAllocator(s), info.width, height);
        if (mmr) {
            _ = try d.decodeMmr(data, &bm);
        } else {
            const st = try d.stats(genericStatsSize(template));
            var mq: Mq = .init(data);
            decodeGeneric(&mq, st, &bm, .{ .template = template, .ext = ext, .tpgdon = flags & 8 != 0, .at = at });
        }
        try d.regionDone(s, &bm, info);
    }

    /// Decodes an MMR (T.6) bitmap into `bm`; returns the bytes used,
    /// including an EOFB code after the last row. Damaged data leaves the
    /// rest of the bitmap white.
    fn decodeMmr(d: *Decoder, data: []const u8, bm: *Bitmap) SegError!usize {
        if (bm.width == 0 or bm.height == 0) return 0;
        const res = ccitt.decode(d.gpa, data, .{
            .k = -1,
            .columns = bm.width,
            .rows = bm.height,
            .black_is_1 = true,
            .max_pixels = std.math.maxInt(u64),
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidData,
        };
        defer d.gpa.free(res.data);
        @memcpy(bm.data, res.data[0..bm.data.len]);
        return @intCast(@min((res.end + 7) / 8, data.len));
    }

    fn refinementRegion(d: *Decoder, s: Segment) SegError!void {
        var r: Reader = .{ .data = s.data };
        const info = try regionInfo(&r);
        const flags = try r.int(u8);
        const template: u1 = @intCast(flags & 1);
        var at = nominal_rat;
        if (template == 0) try readAt(&r, &at);
        // The reference is the intermediate region this segment refers to,
        // or else what the page holds where the region goes.
        var reference: ?Bitmap = null;
        for (s.refs) |n| {
            if (d.results.get(n)) |res| if (res == .region) {
                reference = res.region.bm;
                break;
            };
        }
        if (reference == null) {
            var area = try d.newBitmap(d.temp(), info.width, info.height);
            if (d.page) |*p| try d.charge(compose(&area, &p.bm, -info.x, -info.y, .replace));
            reference = area;
        }
        var bm = try d.newBitmap(d.regionAllocator(s), info.width, info.height);
        const st = try d.stats(refineStatsSize(template));
        var mq: Mq = .init(r.rest());
        decodeRefinement(&mq, st, &bm, .{ .template = template, .tpgron = flags & 2 != 0, .reference = &reference.?, .at = at });
        try d.regionDone(s, &bm, info);
    }

    // Tables

    fn tableSegment(d: *Decoder, s: Segment) SegError!void {
        var r: Reader = .{ .data = s.data };
        const flags = try r.int(u8);
        const prefix_bits: u32 = ((flags >> 1) & 7) + 1;
        const range_bits: u32 = ((flags >> 4) & 7) + 1;
        const low: i64 = try r.int(i32);
        const high: i64 = try r.int(i32);
        if (high <= low) return error.InvalidData;
        var br: BitReader = .{ .data = r.rest() };
        var lines: std.ArrayList(Line) = .empty;
        var cur = low;
        while (cur < high) {
            if (lines.items.len >= max_table_lines) return error.InvalidData;
            const preflen = try br.readBits(prefix_bits);
            const rangelen = try br.readBits(range_bits);
            if (rangelen > 32) return error.InvalidData;
            try lines.append(d.keep(), ln(@intCast(preflen), @intCast(rangelen), cur));
            cur += @as(i64, 1) << @intCast(rangelen);
        }
        try lines.append(d.keep(), lowerLine(@intCast(try br.readBits(prefix_bits)), low - 1));
        try lines.append(d.keep(), upperLine(@intCast(try br.readBits(prefix_bits)), high));
        if (flags & 1 != 0) try lines.append(d.keep(), oobLine(@intCast(try br.readBits(prefix_bits))));
        try d.chargeKept(Line, lines.items.len * 2);
        const t = try d.keep().create(HuffTable);
        t.* = .{ .lines = lines.items, .order = &.{} };
        try assignCodes(t, try d.keep().alloc(u32, lines.items.len));
        try d.results.put(d.keep(), s.number, .{ .table = t });
    }

    /// The custom tables of the referred table segments, in order.
    fn referredTables(d: *Decoder, refs: []const u32) SegError![]const *const HuffTable {
        var list: std.ArrayList(*const HuffTable) = .empty;
        for (refs) |n| {
            if (d.results.get(n)) |res| if (res == .table) try list.append(d.temp(), res.table);
        }
        return list.items;
    }

    /// The exported symbols of the referred symbol dictionaries, in order.
    fn referredSymbols(d: *Decoder, refs: []const u32) SegError![]Bitmap {
        var total: usize = 0;
        for (refs) |n| {
            if (d.results.get(n)) |res| if (res == .symbols) {
                total += res.symbols.exported.len;
            };
        }
        if (total > max_symbols) return error.InvalidData;
        try d.charge(total);
        const out = try d.temp().alloc(Bitmap, total);
        var i: usize = 0;
        for (refs) |n| {
            if (d.results.get(n)) |res| if (res == .symbols) {
                @memcpy(out[i..][0..res.symbols.exported.len], res.symbols.exported);
                i += res.symbols.exported.len;
            };
        }
        return out;
    }

    // Text regions (T.88 6.4, 7.4.3)

    fn textRegion(d: *Decoder, s: Segment) SegError!void {
        var r: Reader = .{ .data = s.data };
        var info = try regionInfo(&r);
        const flags = try r.int(u16);
        const huff = flags & 1 != 0;
        var p: TextParams = .{
            .refine = flags & 2 != 0,
            .log_strips = @intCast((flags >> 2) & 3),
            .corner = @intCast((flags >> 4) & 3),
            .transposed = flags & 0x40 != 0,
            .combop = opFrom((flags >> 7) & 3),
            .dsoffset = @as(i64, @as(i5, @bitCast(@as(u5, @intCast((flags >> 10) & 0x1F))))),
            .rtemplate = @intCast((flags >> 15) & 1),
            .instances = 0,
            .symbols = &.{},
            .ids = .{ .arith = 0 },
        };
        const defpixel: u1 = @intCast((flags >> 9) & 1);
        const hflags: u16 = if (huff) try r.int(u16) else 0;
        if (p.refine and p.rtemplate == 0) try readAt(&r, &p.rat);
        p.instances = try r.int(u32);
        var data = r.rest();
        if (info.colour) {
            // The colour section ends the data, its length (itself
            // included) in its last four bytes (T.88 6.4.12.1); the
            // instances go in with REPLACE (6.4.2).
            const size: usize = if (s.data.len >= 4) std.mem.readInt(u32, s.data[s.data.len - 4 ..][0..4], .big) else 0;
            data = data[0 .. data.len - std.math.clamp(size, @min(4, data.len), data.len)];
            p.combop = .replace;
        }
        colourOnPage(&info);
        p.symbols = try d.referredSymbols(s.refs);
        var bm = try d.newBitmap(d.regionAllocator(s), info.width, info.height);
        if (defpixel == 1) bm.fill(1);
        const cx = try d.textContexts(ceilLog2(p.symbols.len), p.rtemplate);
        if (huff) {
            const custom = try d.referredTables(s.refs);
            var next: usize = 0;
            p.tables = .{
                .fs = try pickTable(hflags & 3, &.{ 6, 7, 0, 0 }, custom, &next),
                .ds = try pickTable((hflags >> 2) & 3, &.{ 8, 9, 10, 0 }, custom, &next),
                .dt = try pickTable((hflags >> 4) & 3, &.{ 11, 12, 13, 0 }, custom, &next),
            };
            if (p.refine) {
                p.tables.rdw = try pickTable((hflags >> 6) & 3, &.{ 14, 15, 0, 0 }, custom, &next);
                p.tables.rdh = try pickTable((hflags >> 8) & 3, &.{ 14, 15, 0, 0 }, custom, &next);
                p.tables.rdx = try pickTable((hflags >> 10) & 3, &.{ 14, 15, 0, 0 }, custom, &next);
                p.tables.rdy = try pickTable((hflags >> 12) & 3, &.{ 14, 15, 0, 0 }, custom, &next);
                p.tables.rsize = try pickTable((hflags >> 14) & 1, &.{ 1, 0 }, custom, &next);
            }
            var br: BitReader = .{ .data = data };
            const ids = try d.symbolIdTable(&br, p.symbols.len);
            br.alignByte();
            p.ids = .{ .table = &ids };
            d.decodeText(&p, &bm, .{ .bits = &br }, cx) catch |err| try keepPartial(err);
        } else {
            p.ids = .{ .arith = ceilLog2(p.symbols.len) };
            var mq: Mq = .init(data);
            d.decodeText(&p, &bm, .{ .mq = &mq }, cx) catch |err| try keepPartial(err);
        }
        try d.regionDone(s, &bm, info);
    }

    fn textContexts(d: *Decoder, codelen: u6, rtemplate: u1) SegError!*TextCx {
        const cx = try d.temp().create(TextCx);
        cx.* = .{};
        try d.charge(10 * 512 / 16);
        cx.iaid = try d.stats(@as(usize, 1) << codelen);
        cx.gr = try d.stats(refineStatsSize(rtemplate));
        return cx;
    }

    /// The symbol ID Huffman table of a text region (T.88 7.4.3.1.7): the
    /// prefix lengths of the run codes, then the run-length coded prefix
    /// lengths of the symbols.
    fn symbolIdTable(d: *Decoder, br: *BitReader, nsyms: usize) SegError!HuffTable {
        var run_lines: [35]Line = undefined;
        for (&run_lines, 0..) |*l, i| l.* = ln(@intCast(try br.readBits(4)), 0, @intCast(i));
        var run_order: [35]u32 = undefined;
        var runs: HuffTable = .{ .lines = &run_lines, .order = &.{} };
        try assignCodes(&runs, &run_order);
        const lines = try d.temp().alloc(Line, nsyms);
        var i: usize = 0;
        while (i < nsyms) {
            const code = (try runs.decode(br)) orelse return error.InvalidData;
            var len: u8 = 0;
            var n: usize = 1;
            switch (code) {
                0...31 => len = @intCast(code),
                32 => {
                    if (i == 0) return error.InvalidData;
                    len = lines[i - 1].preflen;
                    n = @intCast(3 + try br.readBits(2));
                },
                33 => n = @intCast(3 + try br.readBits(3)),
                34 => n = @intCast(11 + try br.readBits(7)),
                else => return error.InvalidData,
            }
            for (0..@min(n, nsyms - i)) |_| {
                lines[i] = ln(len, 0, @intCast(i));
                i += 1;
            }
        }
        var t: HuffTable = .{ .lines = lines, .order = &.{} };
        try assignCodes(&t, try d.temp().alloc(u32, nsyms));
        return t;
    }

    /// The text region decoding procedure (T.88 6.4.5) into `bm`, already
    /// filled with SBDEFPIXEL.
    fn decodeText(d: *Decoder, p: *const TextParams, bm: *Bitmap, src: Source, cx: *TextCx) SegError!void {
        const strips: i64 = @as(i64, 1) << p.log_strips;
        const right = p.corner & 2 != 0;
        const top = p.corner & 1 != 0;
        var stript: i64 = -(try need(try textInt(src, &cx.iadt, p.tables.dt)) *| strips);
        var firsts: i64 = 0;
        var n: u64 = 0;
        while (n < p.instances) {
            stript +|= try need(try textInt(src, &cx.iadt, p.tables.dt)) *| strips;
            var curs: i64 = 0;
            var first = true;
            while (true) {
                if (first) {
                    firsts +|= try need(try textInt(src, &cx.iafs, p.tables.fs));
                    curs = firsts;
                    first = false;
                } else {
                    // OOB ends the strip.
                    const ids = (try textInt(src, &cx.iads, p.tables.ds)) orelse break;
                    if (n >= p.instances) return error.InvalidData;
                    curs +|= ids +| p.dsoffset;
                }
                try d.charge(item_cost);
                const curt: i64 = if (p.log_strips == 0) 0 else switch (src) {
                    .mq => |mq| decodeInt(mq, &cx.iait) orelse return error.InvalidData,
                    .bits => |br| try br.readBits(p.log_strips),
                };
                const t = stript +| curt;
                const id = try d.textSymbolId(p, src, cx);
                if (id >= p.symbols.len) return error.InvalidData;
                var ib: *const Bitmap = &p.symbols[@intCast(id)];
                var refined: Bitmap = undefined;
                if (p.refine) {
                    const ri = switch (src) {
                        .mq => |mq| decodeInt(mq, &cx.iari) orelse return error.InvalidData,
                        .bits => |br| try br.readBit(),
                    };
                    if (ri != 0) {
                        refined = try d.refineInstance(p, src, cx, ib);
                        ib = &refined;
                    }
                }
                const wi: i64 = ib.width;
                const hi: i64 = ib.height;
                if (!p.transposed and right) curs +|= wi - 1;
                if (p.transposed and !top) curs +|= hi - 1;
                const si = curs;
                var x: i64 = undefined;
                var y: i64 = undefined;
                if (!p.transposed) {
                    x = if (right) si -| (wi - 1) else si;
                    y = if (top) t else t -| (hi - 1);
                } else {
                    x = if (right) t -| (wi - 1) else t;
                    y = if (top) si else si -| (hi - 1);
                }
                try d.charge(compose(bm, ib, x, y, p.combop));
                if (!p.transposed and !right) curs +|= wi - 1;
                if (p.transposed and top) curs +|= hi - 1;
                n += 1;
            }
        }
    }

    fn textSymbolId(d: *Decoder, p: *const TextParams, src: Source, cx: *TextCx) SegError!u64 {
        _ = d;
        return switch (p.ids) {
            .arith => |len| decodeId(src.mq, cx.iaid, len),
            .table => |t| @intCast(@max(0, try need(try t.decode(src.bits)))),
            .raw => |len| @intCast(try src.bits.readBits(len)),
        };
    }

    /// Decodes the refinement of a symbol instance (T.88 6.4.11).
    fn refineInstance(d: *Decoder, p: *const TextParams, src: Source, cx: *TextCx, ib: *const Bitmap) SegError!Bitmap {
        const rdw = try need(try textInt(src, &cx.iardw, p.tables.rdw));
        const rdh = try need(try textInt(src, &cx.iardh, p.tables.rdh));
        const rdx = try need(try textInt(src, &cx.iardx, p.tables.rdx));
        const rdy = try need(try textInt(src, &cx.iardy, p.tables.rdy));
        var own_mq: Mq = undefined;
        var mq: *Mq = undefined;
        var size: u64 = 0;
        switch (src) {
            .mq => |m| mq = m,
            .bits => |br| {
                // Huffman: the refinement is arithmetic coded in RSIZE
                // bytes starting at the next byte boundary.
                size = @intCast(@max(0, try need(try p.tables.rsize.?.decode(br))));
                br.alignByte();
                const start = br.byteOffset();
                own_mq = .init(br.data[start..@intCast(@min(start +| size, br.data.len))]);
                mq = &own_mq;
            },
        }
        const w = @as(i64, ib.width) + rdw;
        const h = @as(i64, ib.height) + rdh;
        if (w < 0 or h < 0) return error.InvalidData;
        var out = try d.newBitmap(d.temp(), @intCast(w), @intCast(h));
        decodeRefinement(mq, cx.gr, &out, .{
            .template = p.rtemplate,
            .reference = ib,
            .dx = (rdw >> 1) + rdx,
            .dy = (rdh >> 1) + rdy,
            .at = p.rat,
        });
        if (src == .bits) src.bits.skipBytes(size);
        return out;
    }

    // Symbol dictionaries (T.88 6.5, 7.4.2)

    fn symbolDictionary(d: *Decoder, s: Segment) SegError!void {
        var r: Reader = .{ .data = s.data };
        const flags = try r.int(u16);
        const huff = flags & 1 != 0;
        const refagg = flags & 2 != 0;
        const template: u2 = @intCast((flags >> 10) & 3);
        const rtemplate: u1 = @intCast((flags >> 12) & 1);
        var at = nominalAt(template, false);
        if (!huff) try readAt(&r, at[0..atCount(template, false)]);
        var rat = nominal_rat;
        if (refagg and rtemplate == 0) try readAt(&r, &rat);
        const num_ex = try r.int(u32);
        const num_new = try r.int(u32);
        const inputs = try d.referredSymbols(s.refs);
        if (num_new > max_symbols - inputs.len) return error.InvalidData;
        try d.charge(@as(u64, num_new) * item_cost);

        var sd: SymbolDecoder = .{
            .d = d,
            .huff = huff,
            .refagg = refagg,
            .template = template,
            .at = at,
            .num_new = num_new,
            .all = try d.temp().alloc(Bitmap, inputs.len + num_new),
            .num_in = inputs.len,
            .text = .{
                .refine = true,
                .rtemplate = rtemplate,
                .rat = rat,
                .instances = 0,
                .symbols = &.{},
                .ids = .{ .arith = 0 },
            },
        };
        @memcpy(sd.all[0..inputs.len], inputs);
        // Symbols of a Huffman height class whose collective bitmap is
        // missing stay empty.
        @memset(sd.all[inputs.len..], .{});
        const codelen = ceilLog2(inputs.len + num_new);
        sd.cx = try d.textContexts(codelen, rtemplate);
        if (huff) {
            const custom = try d.referredTables(s.refs);
            var next: usize = 0;
            sd.dh = try pickTable((flags >> 2) & 3, &.{ 4, 5, 0, 0 }, custom, &next);
            sd.dw = try pickTable((flags >> 4) & 3, &.{ 2, 3, 0, 0 }, custom, &next);
            sd.bmsize = try pickTable((flags >> 6) & 1, &.{ 1, 0 }, custom, &next);
            if (refagg) sd.agginst = try pickTable((flags >> 7) & 1, &.{ 1, 0 }, custom, &next);
            sd.br = .{ .data = r.rest() };
            // Huffman coded symbol IDs take at least one bit.
            sd.text.ids = .{ .raw = @max(codelen, 1) };
            sd.text.tables = .{
                .fs = tableB(6),
                .ds = tableB(8),
                .dt = tableB(11),
                .rdw = tableB(15),
                .rdh = tableB(15),
                .rdx = tableB(15),
                .rdy = tableB(15),
                .rsize = tableB(1),
            };
        } else {
            sd.mq = .init(r.rest());
            sd.gb = try d.stats(genericStatsSize(template));
            sd.text.ids = .{ .arith = codelen };
        }
        // "Bitmap coding context used": start from the contexts retained by
        // the last referred dictionary.
        if (flags & 0x100 != 0) {
            var i = s.refs.len;
            while (i > 0) {
                i -= 1;
                const res = d.results.get(s.refs[i]) orelse continue;
                if (res != .symbols) continue;
                if (res.symbols.gb_stats) |g| if (g.len == sd.gb.len) @memcpy(sd.gb, g);
                if (res.symbols.gr_stats) |g| if (g.len == sd.cx.gr.len) @memcpy(sd.cx.gr, g);
                break;
            }
        }

        // A damaged dictionary exports all it has.
        var exported: []const Bitmap = undefined;
        if (sd.decodeAll()) {
            exported = sd.exportFlags(num_ex) catch |err| blk: {
                try keepPartial(err);
                break :blk sd.all[0 .. inputs.len + sd.decoded];
            };
        } else |err| {
            try keepPartial(err);
            exported = sd.all[0 .. inputs.len + sd.decoded];
        }
        try d.chargeKept(Bitmap, exported.len);
        var result: SymbolDict = .{ .exported = try d.keep().dupe(Bitmap, exported) };
        if (flags & 0x200 != 0) {
            if (!huff) {
                try d.chargeKept(Cx, sd.gb.len);
                result.gb_stats = try d.keep().dupe(Cx, sd.gb);
            }
            if (refagg) {
                try d.chargeKept(Cx, sd.cx.gr.len);
                result.gr_stats = try d.keep().dupe(Cx, sd.cx.gr);
            }
        }
        try d.results.put(d.keep(), s.number, .{ .symbols = result });
    }

    // Pattern dictionaries and halftone regions (T.88 6.6, 6.7)

    fn patternDictionary(d: *Decoder, s: Segment) SegError!void {
        var r: Reader = .{ .data = s.data };
        const flags = try r.int(u8);
        const template: u2 = @intCast((flags >> 1) & 3);
        const pw = try r.int(u8);
        const ph = try r.int(u8);
        const count = @as(u64, try r.int(u32)) + 1;
        if (pw == 0 or ph == 0 or count > max_symbols) return error.InvalidData;
        try d.charge(count * item_cost);
        var all = try d.newBitmap(d.temp(), count * pw, ph);
        if (flags & 1 != 0) {
            _ = try d.decodeMmr(r.rest(), &all);
        } else {
            var at = nominalAt(template, false);
            at[0] = .{ -@as(i32, pw), 0 };
            const st = try d.stats(genericStatsSize(template));
            var mq: Mq = .init(r.rest());
            decodeGeneric(&mq, st, &all, .{ .template = template, .at = at });
        }
        try d.chargeKept(Bitmap, @intCast(count));
        const pats = try d.keep().alloc(Bitmap, @intCast(count));
        for (pats, 0..) |*pat, i| {
            pat.* = try d.newBitmap(d.keep(), pw, ph);
            try d.charge(compose(pat, &all, -@as(i64, @intCast(i)) * pw, 0, .replace));
        }
        try d.results.put(d.keep(), s.number, .{ .patterns = pats });
    }

    fn halftoneRegion(d: *Decoder, s: Segment) SegError!void {
        var r: Reader = .{ .data = s.data };
        const info = try regionInfo(&r);
        const flags = try r.int(u8);
        const mmr = flags & 1 != 0;
        const template: u2 = @intCast((flags >> 1) & 3);
        const enable_skip = flags & 8 != 0 and !mmr;
        const combop = opFrom((flags >> 4) & 7);
        const gw = try r.int(u32);
        const gh = try r.int(u32);
        const gx: i64 = try r.int(i32);
        const gy: i64 = try r.int(i32);
        const vx: i64 = try r.int(u16);
        const vy: i64 = try r.int(u16);
        var pats: []const Bitmap = &.{};
        for (s.refs) |n| {
            if (d.results.get(n)) |res| if (res == .patterns) {
                pats = res.patterns;
                break;
            };
        }
        if (pats.len == 0) return error.InvalidData;
        var bm = try d.newBitmap(d.regionAllocator(s), info.width, info.height);
        if (flags & 0x80 != 0) bm.fill(1);
        const cells = @as(u64, gw) * gh;
        const bpp = ceilLog2(pats.len);
        if (cells > d.budget) return error.InvalidData;
        try d.charge(cells * (cell_cost + bpp));
        const pw: i64 = pats[0].width;
        const ph: i64 = pats[0].height;
        const hbw: i64 = info.width;
        const hbh: i64 = info.height;

        var skip: ?Bitmap = null;
        if (enable_skip) {
            skip = try d.newBitmap(d.temp(), gw, gh);
            for (0..gh) |mg| for (0..gw) |ng| {
                const x = (gx + @as(i64, @intCast(mg)) * vy + @as(i64, @intCast(ng)) * vx) >> 8;
                const y = (gy + @as(i64, @intCast(mg)) * vx - @as(i64, @intCast(ng)) * vy) >> 8;
                if (x + pw <= 0 or x >= hbw or y + ph <= 0 or y >= hbh) {
                    skip.?.data[mg * skip.?.stride + ng / 8] |= @as(u8, 0x80) >> @intCast(ng % 8);
                }
            };
        }

        // The gray-scale image (T.88 C.5): bit planes, most significant
        // first, Gray coded.
        const planes = try d.temp().alloc(Bitmap, bpp);
        for (planes) |*pl| pl.* = try d.newBitmap(d.temp(), gw, gh);
        if (bpp > 0) {
            const data = r.rest();
            if (mmr) {
                var off: usize = 0;
                var j = bpp;
                while (j > 0) {
                    j -= 1;
                    if (off >= data.len) break;
                    off += try d.decodeMmr(data[off..], &planes[j]);
                }
            } else {
                const st = try d.stats(genericStatsSize(template));
                var mq: Mq = .init(data);
                var j = bpp;
                while (j > 0) {
                    j -= 1;
                    decodeGeneric(&mq, st, &planes[j], .{
                        .template = template,
                        .at = nominalAt(template, false),
                        .skip = if (skip) |*sk| sk else null,
                    });
                }
            }
            var j: usize = bpp - 1;
            while (j > 0) {
                j -= 1;
                for (planes[j].data, planes[j + 1].data) |*a, b| a.* ^= b;
            }
        }

        // Draw the patterns (T.88 6.6.5.2).
        for (0..gh) |mg| for (0..gw) |ng| {
            const x = (gx + @as(i64, @intCast(mg)) * vy + @as(i64, @intCast(ng)) * vx) >> 8;
            const y = (gy + @as(i64, @intCast(mg)) * vx - @as(i64, @intCast(ng)) * vy) >> 8;
            var gray: usize = 0;
            var k = bpp;
            while (k > 0) {
                k -= 1;
                const pl = &planes[k];
                gray = (gray << 1) | ((pl.data[mg * pl.stride + ng / 8] >> @intCast(7 - ng % 8)) & 1);
            }
            const v = @min(gray, pats.len - 1);
            try d.charge(compose(&bm, &pats[v], x, y, combop));
        };
        try d.regionDone(s, &bm, info);
    }

    /// The page, handed over to the caller.
    fn finish(d: *Decoder) Error!Image {
        const p = d.page orelse return error.InvalidData;
        d.page = null;
        const data = if (p.buf.len == p.bm.data.len) p.buf else d.gpa.realloc(p.buf, p.bm.data.len) catch |err| {
            d.gpa.free(p.buf);
            return err;
        };
        return .{ .width = p.bm.width, .height = p.bm.height, .data = data };
    }
};

fn isGeneric(kind: u6) bool {
    return kind == Kind.generic_intermediate or kind == Kind.generic_immediate or kind == Kind.generic_lossless;
}

/// The end of an immediate generic region of unknown length (T.88 7.2.7):
/// the data ends with 0xFF 0xAC (arithmetic coding) or 0x00 0x00 (MMR)
/// followed by the 4-byte row count. Without it the region runs to the end
/// of the data.
fn findRegionEnd(bytes: []const u8, start: usize) struct { data_end: usize, rows: ?u32 } {
    // The marker is looked for after the region information, the flags
    // and the adaptive template pixels, whose bytes can look like it: an
    // AT pixel at (-1, -84) is 0xFF 0xAC.
    if (bytes.len - start < 18) return .{ .data_end = bytes.len, .rows = null };
    const flags = bytes[start + 17];
    const mmr = flags & 1 != 0;
    const template: u2 = @intCast((flags >> 1) & 3);
    const at_bytes: usize = if (mmr) 0 else 2 * atCount(template, flags & 0x10 != 0);
    const marker: [2]u8 = if (mmr) .{ 0x00, 0x00 } else .{ 0xFF, 0xAC };
    var i = start + 18 + at_bytes;
    while (i + 6 <= bytes.len) : (i += 1) {
        if (bytes[i] == marker[0] and bytes[i + 1] == marker[1]) {
            return .{ .data_end = i + 6, .rows = std.mem.readInt(u32, bytes[i + 2 ..][0..4], .big) };
        }
    }
    return .{ .data_end = bytes.len, .rows = null };
}

/// Errors that end a damaged segment but keep what it decoded.
fn keepPartial(err: SegError) SegError!void {
    switch (err) {
        error.InvalidData, error.EndOfData => if (builtin.is_test) {
            damaged_segments += 1;
        },
        else => return err,
    }
}

fn need(v: ?i64) error{InvalidData}!i64 {
    return v orelse error.InvalidData;
}

/// A standard table by selector value (`std_ids[sel]`, 0 = invalid) or, for
/// the selector of custom tables (the last value), the next custom table.
fn pickTable(sel: u16, std_ids: []const u8, custom: []const *const HuffTable, next: *usize) SegError!?*const HuffTable {
    if (sel == std_ids.len - 1 and std_ids[sel] == 0) {
        if (next.* >= custom.len) return error.InvalidData;
        next.* += 1;
        return custom[next.* - 1];
    }
    if (std_ids[sel] == 0) return error.InvalidData;
    return tableB(std_ids[sel]);
}

const TextTables = struct {
    fs: ?*const HuffTable = null,
    ds: ?*const HuffTable = null,
    dt: ?*const HuffTable = null,
    rdw: ?*const HuffTable = null,
    rdh: ?*const HuffTable = null,
    rdx: ?*const HuffTable = null,
    rdy: ?*const HuffTable = null,
    rsize: ?*const HuffTable = null,
};

/// How symbol IDs are coded: the IAID procedure with this many bits, a
/// Huffman table, or this many raw bits.
const IdCoding = union(enum) {
    arith: u6,
    table: *const HuffTable,
    raw: u6,
};

const TextParams = struct {
    instances: u32,
    symbols: []const Bitmap,
    ids: IdCoding,
    refine: bool = false,
    log_strips: u2 = 0,
    /// REFCORNER: bit 0 top, bit 1 right.
    corner: u2 = 1,
    transposed: bool = false,
    dsoffset: i64 = 0,
    combop: Op = .@"or",
    rtemplate: u1 = 0,
    rat: [2][2]i32 = nominal_rat,
    tables: TextTables = .{},
};

/// The arithmetic coding contexts of a text region.
const TextCx = struct {
    iadt: IntCx = @splat(0),
    iafs: IntCx = @splat(0),
    iads: IntCx = @splat(0),
    iait: IntCx = @splat(0),
    iari: IntCx = @splat(0),
    iardw: IntCx = @splat(0),
    iardh: IntCx = @splat(0),
    iardx: IntCx = @splat(0),
    iardy: IntCx = @splat(0),
    iaid: []Cx = &.{},
    gr: []Cx = &.{},
};

const Source = union(enum) {
    mq: *Mq,
    bits: *BitReader,
};

fn textInt(src: Source, cx: *IntCx, table: ?*const HuffTable) SegError!?i64 {
    return switch (src) {
        .mq => |mq| decodeInt(mq, cx),
        .bits => |br| try table.?.decode(br),
    };
}

/// The state of a symbol dictionary being decoded.
const SymbolDecoder = struct {
    d: *Decoder,
    huff: bool,
    refagg: bool,
    template: u2,
    at: [12][2]i32,
    num_new: u32,
    /// Input symbols followed by the new symbols decoded so far.
    all: []Bitmap,
    num_in: usize,
    decoded: usize = 0,
    /// Arithmetic coding.
    mq: Mq = undefined,
    gb: []Cx = &.{},
    iadh: IntCx = @splat(0),
    iadw: IntCx = @splat(0),
    iaex: IntCx = @splat(0),
    iaai: IntCx = @splat(0),
    /// Huffman coding.
    br: BitReader = .{ .data = &.{} },
    dh: ?*const HuffTable = null,
    dw: ?*const HuffTable = null,
    bmsize: ?*const HuffTable = null,
    agginst: ?*const HuffTable = null,
    /// Refinement and aggregation decode text regions with these.
    text: TextParams,
    cx: *TextCx = undefined,

    fn int(sd: *SymbolDecoder, cx: *IntCx, table: ?*const HuffTable) SegError!?i64 {
        if (sd.huff) return table.?.decode(&sd.br);
        return decodeInt(&sd.mq, cx);
    }

    /// The symbol dictionary decoding procedure (T.88 6.5.5) up to the
    /// export flags.
    fn decodeAll(sd: *SymbolDecoder) SegError!void {
        const d = sd.d;
        var widths: std.ArrayList(u32) = .empty;
        var height: i64 = 0;
        while (sd.decoded < sd.num_new) {
            // A height class.
            height += try need(try sd.int(&sd.iadh, sd.dh));
            if (height < 0 or height > max_dim) return error.InvalidData;
            try d.charge(item_cost);
            var width: i64 = 0;
            var total: u64 = 0;
            const first = sd.decoded;
            widths.clearRetainingCapacity();
            while (true) {
                const dw = (try sd.int(&sd.iadw, sd.dw)) orelse break;
                if (sd.decoded >= sd.num_new) return error.InvalidData;
                width += dw;
                if (width < 0 or width > max_dim) return error.InvalidData;
                total += @intCast(width);
                if (total > max_dim) return error.InvalidData;
                if (!sd.huff or sd.refagg) {
                    var bm = try d.newBitmap(d.keep(), @intCast(width), @intCast(height));
                    if (sd.refagg) {
                        try sd.refAgg(&bm);
                    } else {
                        decodeGeneric(&sd.mq, sd.gb, &bm, .{ .template = sd.template, .at = sd.at });
                    }
                    sd.all[sd.num_in + sd.decoded] = bm;
                } else {
                    try widths.append(d.temp(), @intCast(width));
                }
                sd.decoded += 1;
            }
            if (sd.huff and !sd.refagg) try sd.collectiveBitmap(widths.items, first, total, @intCast(height));
        }
    }

    /// Decodes the collective bitmap of a Huffman height class (T.88
    /// 6.5.9) and cuts it into the symbols.
    fn collectiveBitmap(sd: *SymbolDecoder, widths: []const u32, first: usize, total: u64, height: u32) SegError!void {
        const d = sd.d;
        const size: u64 = @intCast(@max(0, try need(try sd.bmsize.?.decode(&sd.br))));
        sd.br.alignByte();
        var all = try d.newBitmap(d.temp(), total, height);
        const start = sd.br.byteOffset();
        const data = sd.br.data[start..];
        if (size == 0) {
            // Uncompressed.
            const bytes = all.stride * height;
            const n = @min(bytes, data.len);
            @memcpy(all.data[0..n], data[0..n]);
            all.clearPadding();
            sd.br.skipBytes(bytes);
        } else {
            _ = try d.decodeMmr(data[0..@intCast(@min(size, data.len))], &all);
            sd.br.skipBytes(size);
        }
        var x: i64 = 0;
        for (widths, 0..) |w, k| {
            var bm = try d.newBitmap(d.keep(), w, height);
            try d.charge(compose(&bm, &all, -x, 0, .replace));
            sd.all[sd.num_in + first + k] = bm;
            x += w;
        }
    }

    /// A refinement or aggregate symbol (T.88 6.5.8.2).
    fn refAgg(sd: *SymbolDecoder, bm: *Bitmap) SegError!void {
        const d = sd.d;
        const ninst = try need(try sd.int(&sd.iaai, sd.agginst));
        if (ninst < 1 or ninst > std.math.maxInt(u32)) return error.InvalidData;
        const avail = sd.all[0 .. sd.num_in + sd.decoded];
        if (ninst > 1) {
            var p = sd.text;
            p.instances = @intCast(ninst);
            p.symbols = avail;
            const src: Source = if (sd.huff) .{ .bits = &sd.br } else .{ .mq = &sd.mq };
            return d.decodeText(&p, bm, src, sd.cx);
        }
        // One instance: a refinement of an existing symbol.
        var id: u64 = undefined;
        var rdx: i64 = undefined;
        var rdy: i64 = undefined;
        var own_mq: Mq = undefined;
        var mq: *Mq = &sd.mq;
        var size: u64 = 0;
        if (sd.huff) {
            id = @intCast(try sd.br.readBits(sd.text.ids.raw));
            rdx = try need(try tableB(15).decode(&sd.br));
            rdy = try need(try tableB(15).decode(&sd.br));
            size = @intCast(@max(0, try need(try tableB(1).decode(&sd.br))));
            sd.br.alignByte();
            const start = sd.br.byteOffset();
            own_mq = .init(sd.br.data[start..@intCast(@min(start +| size, sd.br.data.len))]);
            mq = &own_mq;
        } else {
            id = decodeId(&sd.mq, sd.cx.iaid, sd.text.ids.arith);
            rdx = decodeInt(&sd.mq, &sd.cx.iardx) orelse return error.InvalidData;
            rdy = decodeInt(&sd.mq, &sd.cx.iardy) orelse return error.InvalidData;
        }
        if (id >= avail.len) return error.InvalidData;
        decodeRefinement(mq, sd.cx.gr, bm, .{
            .template = sd.text.rtemplate,
            .reference = &avail[@intCast(id)],
            .dx = rdx,
            .dy = rdy,
            .at = sd.text.rat,
        });
        if (sd.huff) sd.br.skipBytes(size);
    }

    /// Decodes the export flags (T.88 6.5.10) and returns the exported
    /// symbols.
    fn exportFlags(sd: *SymbolDecoder, num_ex: u32) SegError![]const Bitmap {
        const d = sd.d;
        const total = sd.num_in + sd.decoded;
        var out: std.ArrayList(Bitmap) = .empty;
        try out.ensureTotalCapacity(d.temp(), @min(num_ex, total));
        var index: usize = 0;
        var flag = false;
        var runs: usize = 0;
        while (index < total) {
            const run = try need(try sd.int(&sd.iaex, tableB(1)));
            if (run < 0 or run > total - index) return error.InvalidData;
            const n: usize = @intCast(run);
            if (flag) try out.appendSlice(d.temp(), sd.all[index..][0..n]);
            index += n;
            flag = !flag;
            runs += 1;
            if (runs > 2 * total + 2) return error.InvalidData;
        }
        return out.items;
    }
};

// Tests

const testing = std.testing;

test "standard Huffman tables are complete prefix codes" {
    for (std_tables, 1..) |t, n| {
        // Kraft equality: the codes use up the whole code space.
        var sum: u64 = 0;
        for (t.lines) |l| {
            if (l.preflen != 0) sum += @as(u64, 1) << @intCast(32 - l.preflen);
        }
        testing.expectEqual(@as(u64, 1) << 32, sum) catch |err| {
            std.debug.print("table B.{d}\n", .{n});
            return err;
        };
    }
}

/// Packs bits given as a string of '0' and '1' (other characters ignored).
inline fn testBits(comptime s: []const u8) []const u8 {
    comptime {
        var out: [(s.len + 7) / 8]u8 = @splat(0);
        var n: usize = 0;
        for (s) |c| {
            if (c != '0' and c != '1') continue;
            if (c == '1') out[n / 8] |= 0x80 >> (n % 8);
            n += 1;
        }
        const final = out;
        return final[0 .. (n + 7) / 8];
    }
}

test "Huffman decoding with standard tables" {
    var br: BitReader = .{ .data = testBits("0 0101" ++ "10 00000000" ++ "110 1111111111111111" ++
        "111 00000000000000000000000000000001" ++ "0 1111") };
    const b1 = tableB(1);
    try testing.expectEqual(@as(?i64, 5), try b1.decode(&br));
    try testing.expectEqual(@as(?i64, 16), try b1.decode(&br));
    try testing.expectEqual(@as(?i64, 272 + 65535), try b1.decode(&br));
    try testing.expectEqual(@as(?i64, 65809), try b1.decode(&br));
    try testing.expectEqual(@as(?i64, 15), try b1.decode(&br));
    // Six bits of padding: a 0, then the data ends.
    try testing.expectEqual(@as(?i64, 0), try b1.decode(&br));
    try testing.expectError(error.EndOfData, b1.decode(&br));

    // B.3: OOB, the lower range line and a negative value.
    br = .{ .data = testBits("111110" ++ "11111111 00000000000000000000000000000011" ++ "11111110 00000001" ++ "0") };
    const b3 = tableB(3);
    try testing.expectEqual(@as(?i64, null), try b3.decode(&br));
    try testing.expectEqual(@as(?i64, -257 - 3), try b3.decode(&br));
    try testing.expectEqual(@as(?i64, -255), try b3.decode(&br));
    try testing.expectEqual(@as(?i64, 0), try b3.decode(&br));

    // B.8: OOB is "01", 2 "11010", -1 "1010", 1670 + 4 "111111111" and
    // 32 bits.
    br = .{ .data = testBits("01 11010 1010 111111111 00000000000000000000000000000100") };
    const b8 = tableB(8);
    try testing.expectEqual(@as(?i64, null), try b8.decode(&br));
    try testing.expectEqual(@as(?i64, 2), try b8.decode(&br));
    try testing.expectEqual(@as(?i64, -1), try b8.decode(&br));
    try testing.expectEqual(@as(?i64, 1674), try b8.decode(&br));
}

test "custom Huffman table segment" {
    // HTOOB, 3 prefix length bits, 1 range length bit, values 0 to 3 in
    // two lines; prefix lengths 1, 2, then 3 (lower), 4 (upper), 4 (OOB).
    const seg = "\x05" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x04" ++ testBits("001 1 010 1 011 100 100");
    var d: Decoder = .{ .gpa = testing.allocator, .opts = .{}, .keep_arena = .init(testing.allocator), .temp_arena = .init(testing.allocator), .budget = 1 << 26 };
    defer d.deinit();
    try d.tableSegment(.{ .number = 3, .kind = Kind.tables, .refs = &.{}, .data = seg });
    const t = d.results.get(3).?.table;
    var br: BitReader = .{ .data = testBits("0 1" ++ "10 0" ++ "110 00000000000000000000000000000010" ++
        "1110 00000000000000000000000000000001" ++ "1111") };
    try testing.expectEqual(@as(?i64, 1), try t.decode(&br));
    try testing.expectEqual(@as(?i64, 2), try t.decode(&br));
    try testing.expectEqual(@as(?i64, -3), try t.decode(&br));
    try testing.expectEqual(@as(?i64, 5), try t.decode(&br));
    try testing.expectEqual(@as(?i64, null), try t.decode(&br));
}

test "combination operators at any alignment" {
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    const gpa = testing.allocator;
    for (0..300) |_| {
        const dw = rand.intRangeAtMost(u32, 1, 40);
        const dh = rand.intRangeAtMost(u32, 1, 5);
        const sw = rand.intRangeAtMost(u32, 1, 40);
        const sh = rand.intRangeAtMost(u32, 1, 5);
        const dst_data = try gpa.alloc(u8, (dw + 7) / 8 * dh);
        defer gpa.free(dst_data);
        const src_data = try gpa.alloc(u8, (sw + 7) / 8 * sh);
        defer gpa.free(src_data);
        rand.bytes(dst_data);
        rand.bytes(src_data);
        var dst: Bitmap = .{ .width = dw, .height = dh, .stride = (dw + 7) / 8, .data = dst_data };
        var src: Bitmap = .{ .width = sw, .height = sh, .stride = (sw + 7) / 8, .data = src_data };
        dst.clearPadding();
        src.clearPadding();
        const before = try gpa.dupe(u8, dst_data);
        defer gpa.free(before);
        const old: Bitmap = .{ .width = dw, .height = dh, .stride = dst.stride, .data = before };
        const x = rand.intRangeAtMost(i64, -45, 45);
        const y = rand.intRangeAtMost(i64, -6, 6);
        const op: Op = @fromBackingInt(@intCast(rand.intRangeAtMost(u3, 0, 4)));
        _ = compose(&dst, &src, x, y, op);
        for (0..dh) |yy| for (0..dw) |xx| {
            const xi: i64 = @intCast(xx);
            const yi: i64 = @intCast(yy);
            const d0 = old.get(xi, yi);
            var want = d0;
            if (xi >= x and yi >= y and xi - x < sw and yi - y < sh) {
                const s = src.get(xi - x, yi - y);
                want = switch (op) {
                    .@"or" => d0 | s,
                    .@"and" => d0 & s,
                    .xor => d0 ^ s,
                    .xnor => ~(d0 ^ s),
                    .replace => s,
                };
            }
            try testing.expectEqual(want, dst.get(xi, yi));
        };
        // Bits right of the last column stay 0.
        var check = dst;
        const copy = try gpa.dupe(u8, dst_data);
        defer gpa.free(copy);
        check.data = copy;
        check.clearPadding();
        try testing.expectEqualSlices(u8, copy, dst_data);
    }
}

/// A segment header (short form, one-byte page association) and data.
fn testSegment(comptime number: u32, comptime kind: u8, comptime refs: []const u8, comptime data: []const u8) []const u8 {
    comptime {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, data.len, .big);
        var num: [4]u8 = undefined;
        std.mem.writeInt(u32, &num, number, .big);
        const out = num ++ [_]u8{ kind, @as(u8, refs.len) << 5 } ++ refs[0..refs.len].* ++ [_]u8{1} ++ len ++ data[0..data.len].*;
        return &out;
    }
}

fn be32(comptime v: u32) [4]u8 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .big);
    return b;
}

fn testPageInfo(comptime w: u32, comptime h: u32, comptime flags: u8) []const u8 {
    return comptime testSegment(0, Kind.page_information, &.{}, &(be32(w) ++ be32(h) ++ be32(0) ++ be32(0) ++ [_]u8{ flags, 0, 0 }));
}

fn testRegionInfo(comptime w: u32, comptime h: u32, comptime x: u32, comptime y: u32, comptime op: u8) [17]u8 {
    return be32(w) ++ be32(h) ++ be32(x) ++ be32(y) ++ [_]u8{op};
}

/// Decodes and checks that the page is all `v`.
fn expectBlank(data: []const u8, globals: []const u8, w: u32, h: u32, v: u1) !void {
    var img = try decode(testing.allocator, data, globals, .{ .width = w, .height = h });
    defer img.deinit(testing.allocator);
    try testing.expectEqual(w, img.width);
    try testing.expectEqual(h, img.height);
    var bm: Bitmap = .{ .width = img.width, .height = img.height, .stride = (img.width + 7) / 8, .data = img.data };
    for (0..h) |y| for (0..w) |x| try testing.expectEqual(v, bm.get(@intCast(x), @intCast(y)));
    _ = &bm;
}

test "sizes and counts that cannot be met are refused without allocating" {
    const gpa = testing.allocator;
    // A page beyond max_pixels.
    try testing.expectError(error.ImageTooLarge, decode(gpa, comptime testPageInfo(0xFFFFFFFF, 0xFFFFFFFF, 0), &.{}, .{}));
    // No page at all.
    try testing.expectError(error.InvalidData, decode(gpa, "", &.{}, .{}));
    try testing.expectError(error.InvalidData, decode(gpa, "\x00\x00\x00\x00\xff", &.{}, .{}));
    // Regions, dictionaries and grids of absurd size are skipped; the
    // page (default pixel 1) stays as it was.
    const page = comptime testPageInfo(16, 8, 4);
    try expectBlank(comptime page ++ testSegment(1, Kind.generic_immediate, &.{}, &(testRegionInfo(1 << 30, 1 << 30, 0, 0, 0) ++ [_]u8{ 0, 3, 0xFF, 0, 0, 0, 0, 0, 0 })), &.{}, 16, 8, 1);
    try expectBlank(comptime page ++ testSegment(1, Kind.symbol_dictionary, &.{}, &([_]u8{ 0, 0, 3, 0xFF, 0, 0, 0, 0, 0, 0 } ++ be32(0xFFFFFFFF) ++ be32(0xFFFFFFFF))), &.{}, 16, 8, 1);
    try expectBlank(comptime page ++ testSegment(1, Kind.pattern_dictionary, &.{}, &([_]u8{ 0, 255, 255 } ++ be32(0xFFFFFFFF))) ++
        testSegment(2, Kind.halftone_immediate, &.{1}, &(testRegionInfo(16, 8, 0, 0, 0) ++ [_]u8{0} ++ be32(0x7FFFFFFF) ++ be32(0x7FFFFFFF) ++ be32(0) ++ be32(0) ++ [_]u8{ 1, 0, 0, 0 })), &.{}, 16, 8, 1);
    // Regions of width 0 cost a unit per row like any other.
    try expectBlank(comptime page ++ testSegment(1, Kind.generic_immediate, &.{}, &(testRegionInfo(0, 1 << 29, 0, 0, 0) ++ [_]u8{ 8, 3, 0xFF, 0, 0, 0, 0, 0, 0 })), &.{}, 16, 8, 1);
    try expectBlank(comptime page ++ testSegment(1, Kind.refinement_immediate, &.{}, &(testRegionInfo(0, 1 << 29, 0, 0, 0) ++ [_]u8{3})), &.{}, 16, 8, 1);
    // A text region with four billion instances and no symbols ends at
    // the first.
    try expectBlank(comptime page ++ testSegment(1, Kind.text_immediate, &.{}, &(testRegionInfo(16, 8, 0, 0, 0) ++ [_]u8{ 0, 0 } ++ be32(0xFFFFFFFF))), &.{}, 16, 8, 1);
}

test "the work budget is four times the image area" {
    try testing.expectEqual(1 << 26, workBudget(.{}));
    try testing.expectEqual(1 << 28, workBudget(.{ .width = 8192, .height = 8192 }));
    try testing.expectEqual(1 << 30, workBudget(.{ .width = 1 << 16, .height = 1 << 16 }));
    // A generic region of 32768 x 32000 pixels coded in a few bytes, on a
    // page of 8192 x 8192: within sixteen times the area it was decoded,
    // pixel by pixel, for eight seconds. Now it is skipped at once.
    const gpa = testing.allocator;
    const data = comptime testPageInfo(8192, 8192, 0) ++
        testSegment(1, Kind.generic_intermediate, &.{}, &(testRegionInfo(32768, 32000, 0, 0, 0) ++ [_]u8{ 0, 3, 0xFF, 0xFD, 0xFF, 2, 0xFE, 0xFE, 0xFE }));
    const damaged = damaged_segments;
    var img = try decode(gpa, data, &.{}, .{ .width = 8192, .height = 8192 });
    img.deinit(gpa);
    try testing.expectEqual(damaged + 1, damaged_segments);
}

test "damaged data: what decodes stays, the rest is white" {
    var prng: std.Random.DefaultPrng = .init(1);
    const rand = prng.random();
    var buf: [600]u8 = undefined;
    const page = comptime testPageInfo(64, 64, 0);
    for (0..300) |i| {
        // A page, then a region header of a random type with random data.
        const kinds = [_]u8{ 0, 4, 6, 7, 16, 20, 22, 23, 36, 38, 39, 40, 42, 43, 50, 52, 53, 54, 62 };
        const n = rand.intRangeAtMost(usize, 0, buf.len - page.len - 11);
        @memcpy(buf[0..page.len], page);
        const seg = buf[page.len..];
        std.mem.writeInt(u32, seg[0..4], 1, .big);
        seg[4] = kinds[i % kinds.len];
        seg[5] = 0;
        seg[6] = 1;
        std.mem.writeInt(u32, seg[7..11], @intCast(n), .big);
        rand.bytes(seg[11..][0..n]);
        // Plausible region sizes, so decoding gets going.
        if (n >= 17 and seg[4] != 0 and seg[4] != 16 and seg[4] != 53) {
            std.mem.writeInt(u32, seg[11..15], rand.intRangeAtMost(u32, 0, 80), .big);
            std.mem.writeInt(u32, seg[15..19], rand.intRangeAtMost(u32, 0, 80), .big);
            std.mem.writeInt(u32, seg[19..23], rand.intRangeAtMost(u32, 0, 70), .big);
            std.mem.writeInt(u32, seg[23..27], rand.intRangeAtMost(u32, 0, 70), .big);
        }
        var img = try decode(testing.allocator, buf[0 .. page.len + 11 + n], &.{}, .{ .width = 64, .height = 64 });
        img.deinit(testing.allocator);
    }
}

/// The extended template's sixteen pixels by context bit (T.88 Amd.2
/// Figure 3(b) in raster order): the fixed ones and A1 to A12 at `at`.
fn extTemplatePixels(at: [12][2]i32) [16][2]i32 {
    return .{
        .{ -1, 0 },  at[0], at[6],  at[7], at[9], at[5], .{ 1, -1 }, .{ 0, -1 },
        .{ -1, -1 }, at[2], at[11], at[8], at[4], at[1], at[3],      at[10],
    };
}

/// Decodes `bm` (all 0) with the extended template one pixel at a time,
/// straight from `extTemplatePixels`.
fn extTemplateReference(mq: *Mq, stats: []Cx, bm: *Bitmap, at: [12][2]i32, tpgdon: bool) void {
    const pix = extTemplatePixels(at);
    var ltp: u1 = 0;
    for (0..bm.height) |y| {
        const yi: i64 = @intCast(y);
        if (tpgdon) {
            ltp ^= mq.decode(&stats[0x9B25]);
            if (ltp == 1) {
                if (y > 0) @memcpy(bm.row(y), bm.row(y - 1));
                continue;
            }
        }
        for (0..bm.width) |x| {
            const xi: i64 = @intCast(x);
            var cx: u32 = 0;
            for (pix, 0..) |p, b| cx |= @as(u32, bm.get(xi + p[0], yi + p[1])) << @intCast(b);
            if (mq.decode(&stats[cx]) == 1) bm.row(y)[x >> 3] |= @as(u8, 0x80) >> @intCast(x & 7);
        }
    }
}

fn countOnes(data: []const u8) usize {
    var n: usize = 0;
    for (data) |b| n += @popCount(b);
    return n;
}

test "the extended template at its nominal places is template 0" {
    // Template 0's pixels by context bit, in raster order (T.88 Figure
    // 3(a), with SLTP's context 0x9B25 of Figure 8 in the same numbering).
    const template0 = [16][2]i32{
        .{ -1, 0 },  .{ -2, 0 },  .{ -3, 0 },  .{ -4, 0 }, .{ 3, -1 }, .{ 2, -1 }, .{ 1, -1 },  .{ 0, -1 },
        .{ -1, -1 }, .{ -2, -1 }, .{ -3, -1 }, .{ 2, -2 }, .{ 1, -2 }, .{ 0, -2 }, .{ -1, -2 }, .{ -2, -2 },
    };
    try testing.expectEqual(template0, extTemplatePixels(nominal_ext_at));
}

test "adaptive pixels fetched one by one give the same contexts" {
    // Arbitrary data decodes to some bitmap; the paths must agree on it.
    var prng: std.Random.DefaultPrng = .init(3);
    const rand = prng.random();
    const gpa = testing.allocator;
    var data: [600]u8 = undefined;
    const w = 37;
    const h = 29;
    var bufs: [3][(w + 7) / 8 * h]u8 = undefined;
    const stats = try gpa.alloc(Cx, 1 << 16);
    defer gpa.free(stats);
    for (0..5) |k| for ([_]bool{ false, true }) |tpgdon| {
        rand.bytes(&data);
        // Templates 0 to 3 at their nominal places, then the extended one.
        const ext = k == 4;
        const template: u2 = if (ext) 0 else @intCast(k);
        const p: GenericParams = .{ .template = template, .ext = ext, .tpgdon = tpgdon, .at = nominalAt(template, ext) };
        var bms: [3]Bitmap = undefined;
        for (&bms, &bufs, 0..) |*bm, *buf, pass| {
            @memset(buf, 0);
            bm.* = .{ .width = w, .height = h, .stride = (w + 7) / 8, .data = buf };
            @memset(stats, 0);
            var mq: Mq = .init(&data);
            switch (template) {
                inline else => |t| switch (pass) {
                    0 => genericRows(t, false, true, &mq, stats, bm, p),
                    1 => if (ext) genericRows(0, true, false, &mq, stats, bm, p) else genericRows(t, false, false, &mq, stats, bm, p),
                    else => if (ext) extTemplateReference(&mq, stats, bm, p.at, tpgdon) else decodeGeneric(&mq, stats, bm, p),
                },
            }
        }
        const ones = countOnes(bms[0].data);
        try testing.expect(ones > 50 and ones < w * h - 50);
        try testing.expectEqualSlices(u8, bms[0].data, bms[1].data);
        try testing.expectEqualSlices(u8, bms[0].data, bms[2].data);
    };
}

test "the extended template with its adaptive pixels anywhere" {
    var prng: std.Random.DefaultPrng = .init(4);
    const rand = prng.random();
    const gpa = testing.allocator;
    var data: [800]u8 = undefined;
    const w = 45;
    const h = 40;
    var bufs: [2][(w + 7) / 8 * h]u8 = undefined;
    const stats = try gpa.alloc(Cx, 1 << 16);
    defer gpa.free(stats);
    for (0..40) |i| {
        rand.bytes(&data);
        // Places allowed by T.88 Figure 7 (y <= 0, x < 0 on the current
        // row), near and far, and, every fourth round, anywhere (pixels
        // not decoded yet count as 0).
        var at: [12][2]i32 = undefined;
        for (&at) |*a| {
            const far = rand.boolean();
            a[1] = if (far) rand.intRangeAtMost(i32, -128, 0) else rand.intRangeAtMost(i32, -3, 0);
            a[0] = if (far) rand.intRangeAtMost(i32, -128, 127) else rand.intRangeAtMost(i32, -5, 5);
            if (a[1] == 0 and a[0] >= 0) a[0] = -1 - a[0];
            if (i % 4 == 3) a.* = .{ rand.intRangeAtMost(i32, -8, 8), rand.intRangeAtMost(i32, -4, 4) };
        }
        const tpgdon = i % 2 == 1;
        var bms: [2]Bitmap = undefined;
        for (&bms, &bufs, 0..) |*bm, *buf, pass| {
            @memset(buf, 0);
            bm.* = .{ .width = w, .height = h, .stride = (w + 7) / 8, .data = buf };
            @memset(stats, 0);
            var mq: Mq = .init(&data);
            if (pass == 0) {
                decodeGeneric(&mq, stats, bm, .{ .template = 0, .ext = true, .tpgdon = tpgdon, .at = at });
            } else {
                extTemplateReference(&mq, stats, bm, at, tpgdon);
            }
        }
        try testing.expectEqualSlices(u8, bms[1].data, bms[0].data);
    }
}

/// The offset of the data of the `n`th segment (from 0) of a page stream.
fn segmentDataAt(page: []const u8, n: usize) !usize {
    var d: Decoder = .{ .gpa = testing.allocator, .opts = .{}, .keep_arena = .init(testing.allocator), .temp_arena = .init(testing.allocator), .budget = 1 << 26 };
    defer d.deinit();
    var pos: usize = 0;
    for (0..n) |_| {
        const h = (try d.parseHeader(page, pos)) orelse return error.TestUnexpectedResult;
        pos = h.data_start + h.length;
    }
    const h = (try d.parseHeader(page, pos)) orelse return error.TestUnexpectedResult;
    return h.data_start;
}

test "EXTTEMPLATE means nothing to templates 1 to 3 and MMR" {
    var dir = try openFixtures();
    defer dir.close(testing.io);
    for ([_][]const u8{ "generic-t1", "generic-t2", "generic-t3", "generic-mmr" }) |name| {
        var f = try Fixture.load(dir, name);
        defer f.deinit();
        // The generic region flags: after the page information segment
        // and the region information field.
        f.page[try segmentDataAt(f.page, 1) + 17] |= 0x10;
        var img = try f.decodeWith(f.page, f.globals);
        defer img.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, f.bits, img.data);
    }
}

test "colour sections and IDs of any length" {
    // A coloured text region (no symbols, so nothing is drawn) whose
    // colour section length is 0, 3, 4, its data length and more: the page
    // (coloured, default pixel 1 ignored) stays white.
    const page = comptime testPageInfo(16, 8, 0x84);
    inline for (.{ 0, 3, 4, 10, 11, 0xFFFFFFFF }) |size| {
        const stream = comptime page ++ testSegment(1, Kind.text_immediate, &.{}, &(testRegionInfo(16, 8, 0, 0, 0x0C) ++ [_]u8{ 0, 0 } ++ be32(1) ++ [_]u8{ 1, 2 } ++ be32(size)));
        try expectBlank(stream, &.{}, 16, 8, 0);
    }
    // A coloured generic region shorter than its colour ID.
    try expectBlank(comptime page ++ testSegment(1, Kind.generic_immediate, &.{}, &(testRegionInfo(16, 8, 0, 0, 0x0C) ++ [_]u8{ 1, 0, 0 })), &.{}, 16, 8, 0);
}

// Fixtures: tests/fixtures/images/jbig2, made by
// scripts/make_jbig2_fixtures.py (checked against jbig2dec or poppler
// there, where they implement what a fixture holds, and always against
// the page the encoder built).

const fixture_dir = "tests/fixtures/images/jbig2";

const fixtures = [_][]const u8{
    "colour",
    "generic-ext",
    "generic-ext-regions",
    "generic-lossless",
    "generic-mmr",
    "generic-mmr-noeofb",
    "generic-nominal",
    "generic-t0",
    "generic-t0-at",
    "generic-t0-tpgdon",
    "generic-t1",
    "generic-t2",
    "generic-t3",
    "generic-unknown",
    "generic-unknown-mmr",
    "halftone-arith",
    "halftone-defpixel",
    "halftone-mmr",
    "halftone-refine",
    "huffman-custom",
    "page-combine",
    "page-striped",
    "refine-intermediate",
    "refine-page",
    "refine-t0",
    "refine-t1",
    "segments",
    "segments-long",
    "symdict-chain",
    "symdict-context",
    "symdict-huffman",
    "symdict-refagg",
    "symdict-refagg-huff",
    "text-arith",
    "text-huffman",
    "text-huffman-refine",
    "text-refine",
};

const Fixture = struct {
    page: []u8,
    globals: []u8,
    /// The expected page, P4.
    width: u32,
    height: u32,
    pbm: []u8,
    bits: []const u8,

    fn load(dir: std.Io.Dir, name: []const u8) !Fixture {
        const gpa = testing.allocator;
        var buf: [96]u8 = undefined;
        const page = try dir.readFileAlloc(testing.io, try std.fmt.bufPrint(&buf, "{s}.jb2", .{name}), gpa, .unlimited);
        errdefer gpa.free(page);
        const globals = dir.readFileAlloc(testing.io, try std.fmt.bufPrint(&buf, "{s}.glob.jb2", .{name}), gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => try gpa.alloc(u8, 0),
            else => return err,
        };
        errdefer gpa.free(globals);
        const pbm = try dir.readFileAlloc(testing.io, try std.fmt.bufPrint(&buf, "{s}.pbm", .{name}), gpa, .unlimited);
        errdefer gpa.free(pbm);
        // "P4", width, height, one whitespace byte, then the rows.
        var it = std.mem.tokenizeAny(u8, pbm, " \t\r\n");
        if (!std.mem.eql(u8, it.next() orelse "", "P4")) return error.BadPbm;
        const w = try std.fmt.parseInt(u32, it.next() orelse "", 10);
        const h_text = it.next() orelse "";
        const h = try std.fmt.parseInt(u32, h_text, 10);
        const start = @intFromPtr(h_text.ptr) - @intFromPtr(pbm.ptr) + h_text.len + 1;
        const bits = pbm[start..];
        if (bits.len != (@as(usize, w) + 7) / 8 * h) return error.BadPbm;
        return .{ .page = page, .globals = globals, .width = w, .height = h, .pbm = pbm, .bits = bits };
    }

    fn deinit(f: *Fixture) void {
        testing.allocator.free(f.page);
        testing.allocator.free(f.globals);
        testing.allocator.free(f.pbm);
    }

    fn decodeWith(f: *const Fixture, page: []const u8, globals: []const u8) Error!Image {
        return decode(testing.allocator, page, globals, .{ .width = f.width, .height = f.height });
    }

    /// Decodes damaged data with a smaller work budget (the fixtures need
    /// far less), so that tests stay quick.
    fn decodeDamaged(f: *const Fixture, page: []const u8, globals: []const u8) Error!Image {
        return decodeBudget(testing.allocator, page, globals, .{ .width = f.width, .height = f.height }, 1 << 21);
    }
};

fn openFixtures() !std.Io.Dir {
    return std.Io.Dir.cwd().openDir(testing.io, fixture_dir, .{}) catch error.SkipZigTest;
}

test "fixtures decode exactly" {
    var dir = try openFixtures();
    defer dir.close(testing.io);
    for (fixtures) |name| {
        var f = try Fixture.load(dir, name);
        defer f.deinit();
        const damaged = damaged_segments;
        var img = try f.decodeWith(f.page, f.globals);
        defer img.deinit(testing.allocator);
        errdefer std.debug.print("fixture {s}: {d}x{d}, expected {d}x{d}, damage seen {d} times\n", .{
            name, img.width, img.height, f.width, f.height, damaged_segments - damaged,
        });
        try testing.expectEqual(f.width, img.width);
        try testing.expectEqual(f.height, img.height);
        try testing.expectEqualSlices(u8, f.bits, img.data);
        try testing.expectEqual(damaged, damaged_segments);
    }
}

test "integer and symbol ID decoding (ints.jb2)" {
    var dir = try openFixtures();
    defer dir.close(testing.io);
    const data = try dir.readFileAlloc(testing.io, "ints.jb2", testing.allocator, .unlimited);
    defer testing.allocator.free(data);
    var mq: Mq = .init(data);
    var cx: IntCx = @splat(0);
    const want = [_]?i64{
        0,      1,       -1,       2,          3,           -3,   4,    19,    -19,  20,
        83,     -83,     84,       339,        -339,        340,  4435, -4435, 4436, 65535,
        -65535, 1000000, -1000000, 2147483647, -2147483647, null, 7,    null,
    };
    for (want) |v| try testing.expectEqual(v, decodeInt(&mq, &cx));
    var id5: [32]Cx = @splat(0);
    for ([_]u64{ 0, 31, 17, 1, 30 }) |v| try testing.expectEqual(v, decodeId(&mq, &id5, 5));
    var id1: [2]Cx = @splat(0);
    for ([_]u64{ 1, 0, 1 }) |v| try testing.expectEqual(v, decodeId(&mq, &id1, 1));
}

test "truncated and corrupted fixtures decode without failing" {
    var dir = try openFixtures();
    defer dir.close(testing.io);
    var prng: std.Random.DefaultPrng = .init(2);
    const rand = prng.random();
    const gpa = testing.allocator;
    for (fixtures) |name| {
        var f = try Fixture.load(dir, name);
        defer f.deinit();
        // Every prefix of short streams, 24 of long ones.
        const step = @max(1, f.page.len / 24);
        var n: usize = 0;
        while (n < f.page.len) : (n += step) {
            var img = f.decodeDamaged(f.page[0..n], f.globals) catch |err| switch (err) {
                // A prefix without the page information segment.
                error.InvalidData => continue,
                else => return err,
            };
            img.deinit(gpa);
        }
        if (f.globals.len > 0) {
            var img = try f.decodeDamaged(f.page, f.globals[0 .. f.globals.len / 2]);
            img.deinit(gpa);
        }
        // Random bytes overwritten.
        const copy = try gpa.dupe(u8, f.page);
        defer gpa.free(copy);
        for (0..24) |_| {
            @memcpy(copy, f.page);
            for (0..rand.intRangeAtMost(usize, 1, 8)) |_| copy[rand.uintLessThan(usize, copy.len)] = rand.int(u8);
            var img = f.decodeDamaged(copy, f.globals) catch |err| switch (err) {
                error.InvalidData, error.ImageTooLarge => continue,
                else => return err,
            };
            img.deinit(gpa);
        }
    }
}
