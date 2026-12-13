//! JPEG 2000 decoder for JPXDecode image streams: Part 1 (ISO/IEC 15444-1),
//! the Part 2 extensions (15444-2, JPX) and HTJ2K (Part 15).
//!
//! Input is a raw codestream, or a JP2, JPX or JPH file. Of a file the
//! first compositing layer is decoded with the first codestream in the
//! file, as a JPX baseline reader does (T.801 M.9.2.2; ISO 32000-2 7.4.9
//! limits PDF to the baseline and does not support layering, composition
//! or animation): other layers, codestreams, Composition boxes and
//! Codestream Registration boxes are not rendered or followed.
//!   - the codestream comes from a Contiguous Codestream box or is put
//!     together from a Fragment Table box whose fragments are in the file
//!     itself (data reference 0);
//!   - palette and component mapping from the first Codestream Header box,
//!     else the JP2 Header box's; channel definitions from the first
//!     Compositing Layer Header box, else the JP2 Header box's;
//!   - opacity from the layer's Opacity box (the last channel, straight or
//!     premultiplied, or a chroma key that becomes an opacity channel
//!     unless Options.chroma_key is off, as PDF wants), else from the
//!     channel definitions;
//!   - colour: the colour specifications of the layer's Colour Group box
//!     (else of the JP2 Header box), tried by precedence, then by
//!     approximation (1 best, unknown values last), then in file order; the
//!     first usable one applies (ISO 32000-2 7.4.9). ICC profiles (methods
//!     2 and 3) are handed to the caller, which may decline them
//!     (Options.icc_usable); enumerated (method 1) and parameterized
//!     (method 5, H.273) colour spaces are converted to sRGB, CMYK or grey
//!     by jpxcolour.zig, whose header lists them. Vendor colour (method 4)
//!     and unknown methods, reserved code points and specifications that do
//!     not fit the colour channels are skipped. With none usable the
//!     channels come as they are (Space.unknown).
//! Cross-Reference boxes stand for the box their fragments put together.
//! The Reader Requirements box is not read: of its standard features none
//! changes how the first layer of a baseline file decodes (opacity, colour
//! and fragments are read from their own boxes; layers, composition,
//! animation and metadata are not rendered), and all other boxes are
//! ignored.
//!
//! The codestream decoder implements Part 1: any image, tile and component
//! geometry (offsets, sub-sampled components), signed and unsigned
//! components of 1 to 38 bits (deeper than 16 bits returned scaled to 16),
//! up to 16384 components, tiles and tile-parts in any order, COD, COC,
//! QCD, QCC, RGN and POC in the main and tile-part headers, packed packet
//! headers (PPM, PPT), the five progression orders and progression order
//! changes, custom precinct sizes, SOP and EPH markers, every code-block
//! style (selective arithmetic coding bypass, context reset, termination on
//! each pass, vertically causal context, predictable termination,
//! segmentation symbols), no quantisation and scalar derived or expounded
//! quantisation with guard bits, ROI maxshift, the reversible 5/3 and the
//! irreversible 9/7 wavelet at any number of levels, and the reversible and
//! irreversible component transforms. TLM, PLM, PLT, CRG and COM are
//! skipped.
//!
//! HTJ2K (Part 15): HT code-blocks with all three passes (decoded in
//! htj2k.zig), placeholder passes, several HT sets spread over quality
//! layers (the last one with an HT cleanup segment is decoded), and HT and
//! Part 1 code-blocks mixed in a tile-component. CAP and CPF are skipped.
//!
//! Part 2, every marker segment and coding option that changes samples:
//! DC offsets (DCO); variable deadzones (VSQ) and trellis coded
//! quantisation (TCQ: Annex D's reconstruction when every bit-plane is
//! there, the approximation of D.4.2 otherwise and for HT code-blocks);
//! visual masking (VMS, for irreversible wavelets as Annex E applies it);
//! arbitrary decompositions (DFS, ADS); arbitrary wavelet kernels (ATK:
//! reversible and irreversible, whole-sample symmetric or arbitrary, any
//! number of lifting steps and taps); single sample overlap within and
//! across tiles (SSO, TSSO); code-block anchor points; block coder
//! extensions (SXcod: selective arithmetic coding bypass from the second,
//! third or fourth bit-plane, Annex P); precinct dependent
//! quantisation (QPD, QPC); rectangular and elliptic regions of interest
//! (the extended RGN); multiple component transforms (MCT, MCC, MCO: matrix
//! decorrelation and dependency, reversible and irreversible, and wavelet
//! based, in any number of stages), with CBD for the output components;
//! non-linearities (NLT: gamma, look-up table, and the binary complement
//! of T.801 (2021) K.2.3); and the 16-bit tile-part indices of SOT. The
//! COD flag for "TBDWT", which Part 2 does not define, is ignored. Lower
//! resolutions are only decoded down to the first level that does not
//! split both ways.
//!
//! Options.reduce_to decodes large images at a lower resolution: wavelet
//! levels that would only make the image larger than the caller needs are
//! not synthesised, and their code-blocks are not decoded.
//!
//! The input comes from untrusted PDFs, so decoding is lenient and bounded.
//! Once the SIZ marker has been read there is always an image: broken
//! marker segments are skipped, a tile stops at its first broken packet,
//! and whatever never got its data stays at the middle grey that missing
//! wavelet coefficients give. Counts and sizes from the file are checked
//! against limits, memory is bounded through Options.max_samples, and the
//! entropy decoding work by a budget that grows with the input size.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const htj2k = @import("htj2k.zig");
const jpxcolour = @import("jpxcolour.zig");

pub const Error = error{ InvalidJpx, ImageTooLarge } || Allocator.Error;

/// Components of a codestream (the format's limit; SIZ allows no more).
pub const max_components = 16384;

pub const Options = struct {
    /// Images whose decoded size (width × height) is larger return
    /// error.ImageTooLarge.
    max_pixels: u64 = 1 << 28,
    /// The decoded samples of all components together: about 6 bytes each
    /// are in use while a single-tile image is decoded. Images that need
    /// more are decoded at a lower resolution, or return error.ImageTooLarge
    /// when the codestream has no lower resolution to offer.
    max_samples: u64 = 1 << 25,
    /// The size the caller needs, in pixels: resolution levels are dropped
    /// while the image stays at least this large in both directions. Null
    /// decodes the full resolution.
    reduce_to: ?[2]u32 = null,
    /// Expand palette indices through the pclr and cmap boxes. When false
    /// the channels are the components themselves.
    palette: bool = true,
    /// Make an Opacity box's chroma key an opacity channel. PDF ignores
    /// chroma keys (ISO 32000-2 7.4.9).
    chroma_key: bool = true,
    /// Whether the caller can use an ICC profile for so many colour
    /// channels; when it cannot, the next colour specification applies.
    /// Null accepts every profile.
    icc_usable: ?IccCheck = null,
};

pub const IccCheck = struct {
    ctx: *const anyopaque,
    func: *const fn (ctx: *const anyopaque, profile: []const u8, channels: usize) bool,
};

pub const Space = enum {
    /// No usable colour specification (a raw codestream, or an unknown
    /// enumerated space): the channel count decides.
    unknown,
    gray,
    /// sRGB, and the colour spaces converted to it.
    srgb,
    cmyk,
    /// Image.icc holds the ICC profile of the colour channels.
    icc,
};

pub const Alpha = enum {
    none,
    straight,
    /// Colour channels are premultiplied by the opacity (see unpremultiply).
    premultiplied,
};

pub const Image = struct {
    width: u32,
    height: u32,
    /// Colour channels at the start of every pixel, in colour space order:
    /// palettes are expanded, channel definitions applied and colour spaces
    /// converted (jpxcolour.zig). Without channel definitions every channel
    /// counts.
    color_channels: u16,
    /// An opacity channel follows the colour channels.
    alpha: Alpha = .none,
    /// Bits per sample (1-16), the same for every channel. Samples are
    /// unsigned: signed components are offset by half their range, and
    /// components deeper than 16 bits are scaled to 16.
    bits: u5,
    /// Interleaved samples, rows top to bottom: one byte per sample when
    /// bits ≤ 8, two (big-endian) otherwise.
    data: []u8,
    space: Space = .unknown,
    /// The ICC profile of a colour specification box (space == .icc),
    /// pointing into the input bytes, or into `owned` when the profile was
    /// put together from fragments.
    icc: ?[]const u8 = null,
    /// Memory of the image's own (freed by deinit).
    owned: ?[]u8 = null,
    /// Resolution levels dropped (Options): the image is about 2^reduced
    /// times smaller than its full size.
    reduced: u5 = 0,

    pub fn channels(img: Image) usize {
        return @as(usize, img.color_channels) + @intFromBool(img.alpha != .none);
    }

    pub fn deinit(img: *Image, gpa: Allocator) void {
        gpa.free(img.data);
        if (img.owned) |o| gpa.free(o);
        img.* = undefined;
    }
};

/// Image size and components from the SIZ marker, without decoding.
pub const Info = struct {
    width: u32,
    height: u32,
    components: u16,
    /// Precision of the first component.
    bits: u8,
};

pub fn info(bytes: []const u8) Error!Info {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const file = try parseFile(arena_state.allocator(), bytes);
    const cs = file.codestream;
    if (cs.len < 4 or be16(cs, 0) != 0xFF4F) return error.InvalidJpx;
    var pos: usize = 2;
    const seg = segment(cs, &pos) orelse return error.InvalidJpx;
    if (seg.marker != 0x51) return error.InvalidJpx;
    const siz = try parseSiz(arena_state.allocator(), seg.body);
    return .{ .width = siz.x1 - siz.x0, .height = siz.y1 - siz.y0, .components = @intCast(siz.comps.len), .bits = siz.comps[0].prec };
}

/// Decodes a JPEG 2000 image. The result owns `data`; free it with deinit.
pub fn decode(gpa: Allocator, bytes: []const u8, opts: Options) Error!Image {
    return decodeBudget(gpa, bytes, opts, (1 << 28) + 1024 * @as(u64, bytes.len));
}

/// The work charged by the last decode, for the tests.
var last_work: if (builtin.is_test) u64 else void = if (builtin.is_test) 0 else {};

fn decodeBudget(gpa: Allocator, bytes: []const u8, opts: Options, budget: u64) Error!Image {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try parseFile(arena, bytes);
    if (file.codestream.len > std.math.maxInt(u32)) return error.ImageTooLarge;
    var d: Decoder = .{ .gpa = gpa, .arena = arena, .bytes = file.codestream, .opts = opts };
    defer d.deinit();
    defer if (builtin.is_test) {
        last_work = d.work;
    };
    d.budget = budget;
    try d.readMainHeader();
    try d.readTileParts();
    try d.setup();
    try d.decodeTiles();
    var img = try assemble(gpa, &d, &file.jp2);
    if (img.icc) |icc| {
        // A profile from a cross-reference lives in the arena.
        const inside = @intFromPtr(icc.ptr) >= @intFromPtr(bytes.ptr) and @intFromPtr(icc.ptr + icc.len) <= @intFromPtr(bytes.ptr + bytes.len);
        if (!inside) {
            const copy = gpa.dupe(u8, icc) catch |err| {
                img.deinit(gpa);
                return err;
            };
            img.owned = copy;
            img.icc = copy;
        }
    }
    return img;
}

/// Divides the colour channels by the opacity (for Alpha.premultiplied).
pub fn unpremultiply(img: *Image) void {
    if (img.alpha == .none) return;
    const n = img.channels();
    const nc = img.color_channels;
    const max: u32 = (@as(u32, 1) << img.bits) - 1;
    const wide = img.bits > 8;
    const pixels = @as(usize, img.width) * img.height;
    for (0..pixels) |i| {
        const a = sampleAt(img.data, wide, i * n + nc);
        if (a == max) continue;
        for (0..nc) |k| {
            const v = sampleAt(img.data, wide, i * n + k);
            const u: u32 = if (a == 0) 0 else @intCast(@min(max, (@as(u64, v) * max + a / 2) / a));
            setSample(img.data, wide, i * n + k, u);
        }
    }
    img.alpha = .straight;
}

fn sampleAt(data: []const u8, wide: bool, i: usize) u32 {
    return if (wide) @as(u32, data[2 * i]) << 8 | data[2 * i + 1] else data[i];
}

fn setSample(data: []u8, wide: bool, i: usize, v: u32) void {
    if (wide) {
        data[2 * i] = @intCast(v >> 8);
        data[2 * i + 1] = @truncate(v);
    } else data[i] = @intCast(v);
}

// Helpers

fn be16(b: []const u8, i: usize) u16 {
    return @as(u16, b[i]) << 8 | b[i + 1];
}

fn be32(b: []const u8, i: usize) u32 {
    return @as(u32, be16(b, i)) << 16 | be16(b, i + 2);
}

/// ceil(x / 2^s) for shifts up to 63.
fn ceilShr(x: u64, s: u32) u64 {
    if (s >= 64) return @intFromBool(x != 0);
    const sh: u6 = @intCast(s);
    return (x + (@as(u64, 1) << sh) - 1) >> sh;
}

fn ceilDiv(x: u64, d: u64) u64 {
    return (x + d - 1) / d;
}

fn floorLog2(x: u32) u32 {
    return std.math.log2_int(u32, x);
}

// JP2 and JPX boxes

const box_jp2h = 0x6A703268;
const box_jp2c = 0x6A703263;
const box_colr = 0x636F6C72;
const box_pclr = 0x70636C72;
const box_cmap = 0x636D6170;
const box_cdef = 0x63646566;
// JPX (Part 2 Annex M)
const box_jpch = 0x6A706368;
const box_jplh = 0x6A706C68;
const box_cgrp = 0x63677270;
const box_opct = 0x6F706374;
const box_ftbl = 0x6674626C;
const box_flst = 0x666C7374;
const box_cref = 0x63726566;

/// Boxes looked at per superbox and at the top level of a file.
const max_boxes = 4096;

const Box = struct { typ: u32, body: []const u8 };

/// The box at `pos.*`, clipped to the data; advances `pos.*` past it.
fn nextBox(data: []const u8, pos: *usize) ?Box {
    const p = pos.*;
    if (p > data.len or data.len - p < 8) return null;
    var len: u64 = be32(data, p);
    const typ = be32(data, p + 4);
    var hdr: usize = 8;
    if (len == 1) {
        if (data.len - p < 16) return null;
        len = @as(u64, be32(data, p + 8)) << 32 | be32(data, p + 12);
        hdr = 16;
    } else if (len == 0) {
        len = data.len - p;
    }
    if (len < hdr) return null;
    const end = if (len > data.len - p) data.len else p + @as(usize, @intCast(len));
    pos.* = end;
    return .{ .typ = typ, .body = data[p + hdr .. end] };
}

const Palette = struct {
    entries: u32,
    columns: u32,
    /// Precision of each column (1-38).
    bits: []const u8,
    signed: []const bool,
    /// entries × columns values as stored (two's complement for signed).
    values: []const u64,
};

const Cmap = struct { comp: u16, palette: bool, column: u8 };
const Cdef = struct { channel: u16, typ: u16, assoc: u16 };

/// A colour specification box (JP2 I.5.3.3, JPX M.11.7.2).
const Colour = struct {
    /// 1 enumerated, 2 restricted ICC, 3 any ICC, 5 parameterized.
    method: u8,
    /// Precedence, and how well the specification approximates the colour
    /// space (1 accurately to 4 poorly; 0 in JP2 files).
    prec: i8 = 0,
    approx: u8 = 0,
    enumcs: u32 = 0,
    /// Enumerated parameters (CIELab and CIEJab ranges, offsets and
    /// illuminant).
    ep: []const u8 = &.{},
    icc: []const u8 = &.{},
    /// Parameterized colourspace: ITU-T H.273 colour primaries, transfer
    /// characteristics, matrix coefficients and the full range flag.
    primaries: u16 = 2,
    transfer: u16 = 2,
    matrix: u16 = 2,
    full_range: bool = false,

    /// The order in which assemble tries specifications (ISO 32000-2
    /// 7.4.9): highest precedence first, then the best approximation (1 to
    /// 4, then other values), then file order.
    fn before(_: void, a: Colour, b: Colour) bool {
        if (a.prec != b.prec) return a.prec > b.prec;
        return approxRank(a.approx) < approxRank(b.approx);
    }

    fn approxRank(v: u8) u8 {
        return if (v >= 1 and v <= 4) v else 5;
    }
};

/// A colour specification box of a method assemble can use: enumerated,
/// ICC (restricted or any) and parameterized. Vendor colour (method 4) and
/// unknown methods are skipped, so the next specification applies.
fn parseColour(b: []const u8) ?Colour {
    if (b.len < 4) return null;
    var c: Colour = .{ .method = b[0], .prec = @bitCast(b[1]), .approx = b[2] };
    switch (b[0]) {
        1 => {
            if (b.len < 7) return null;
            c.enumcs = be32(b, 3);
            c.ep = b[7..];
        },
        2, 3 => c.icc = b[3..],
        5 => {
            if (b.len < 10) return null;
            c.primaries = be16(b, 3);
            c.transfer = be16(b, 5);
            c.matrix = be16(b, 7);
            c.full_range = b[9] & 0x80 != 0;
        },
        else => return null,
    }
    return c;
}

/// Opacity box (M.11.7.6).
const Opacity = struct {
    /// 0 the last channel is opacity, 1 premultiplied opacity, 2 a chroma
    /// key makes samples of one colour transparent.
    typ: u8,
    /// Chroma key values, each padded to whole bytes.
    key: []const u8 = &.{},
    nch: u8 = 0,
};

/// What the file says about the codestream's components.
const Jp2 = struct {
    /// Colour specifications in the order assemble tries them.
    colours: []const Colour = &.{},
    palette: ?Palette = null,
    cmap: ?[]const Cmap = null,
    cdef: ?[]const Cdef = null,
    opacity: ?Opacity = null,
};

const File = struct {
    codestream: []const u8,
    jp2: Jp2 = .{},
};

/// The boxes of a header superbox (jp2h, jpch, jplh) that matter, each the
/// first of its kind; colour specifications in file order.
const Header = struct {
    colours: std.ArrayList(Colour) = .empty,
    pclr: ?[]const u8 = null,
    cmap: ?[]const u8 = null,
    cdef: ?[]const u8 = null,
    opct: ?[]const u8 = null,
};

/// Reads a header superbox; Cross-Reference boxes (M.11.4) stand for the
/// box their fragments put together, and a Colour Group box (M.11.7.1)
/// holds the layer's colour specifications. `budget`: bytes fragments may
/// still be copied into.
fn readHeader(arena: Allocator, file: []const u8, body: []const u8, h: *Header, budget: *u64) Allocator.Error!void {
    var pos: usize = 0;
    var n: usize = 0;
    while (nextBox(body, &pos)) |box| : (n += 1) {
        if (n >= max_boxes) break;
        var typ = box.typ;
        var b = box.body;
        if (typ == box_cref) {
            if (b.len < 4) continue;
            typ = be32(b, 0);
            const wanted = switch (typ) {
                box_colr, box_cgrp => h.colours.items.len < max_boxes,
                box_pclr => h.pclr == null,
                box_cmap => h.cmap == null,
                box_cdef => h.cdef == null,
                box_opct => h.opct == null,
                else => false,
            };
            if (!wanted) continue;
            var p: usize = 4;
            const fl = nextBox(b, &p) orelse continue;
            if (fl.typ != box_flst) continue;
            b = (try fragments(arena, file, fl.body, budget)) orelse continue;
        }
        switch (typ) {
            box_colr => if (h.colours.items.len < max_boxes) if (parseColour(b)) |c| try h.colours.append(arena, c),
            box_cgrp => {
                var q: usize = 0;
                while (nextBox(b, &q)) |cb| {
                    if (h.colours.items.len >= max_boxes) break;
                    if (cb.typ == box_colr) if (parseColour(cb.body)) |c| try h.colours.append(arena, c);
                }
            },
            box_pclr => if (h.pclr == null) {
                h.pclr = b;
            },
            box_cmap => if (h.cmap == null) {
                h.cmap = b;
            },
            box_cdef => if (h.cdef == null) {
                h.cdef = b;
            },
            box_opct => if (h.opct == null) {
                h.opct = b;
            },
            else => {},
        }
    }
}

/// The data a Fragment List box (M.11.3.1) puts together from this file;
/// null when a fragment lies in another file or outside this one, or when
/// copying the fragments would exceed `budget`.
fn fragments(arena: Allocator, file: []const u8, flst: []const u8, budget: *u64) Allocator.Error!?[]const u8 {
    if (flst.len < 2) return null;
    const nf: usize = be16(flst, 0);
    if (nf == 0 or flst.len < 2 + nf * 14) return null;
    const size: u64 = file.len;
    var total: u64 = 0;
    for (0..nf) |i| {
        const e = flst[2 + 14 * i ..][0..14];
        const off = be64(e, 0);
        const len: u64 = be32(e, 8);
        if (be16(e, 12) != 0 or off > size or len > size - off) return null;
        total += len;
        if (total > size) return null;
    }
    if (nf == 1) {
        const off: usize = @intCast(be64(flst, 2));
        return file[off..][0..be32(flst, 10)];
    }
    if (total > budget.*) return null;
    budget.* -= total;
    const out = try arena.alloc(u8, @intCast(total));
    var at: usize = 0;
    for (0..nf) |i| {
        const e = flst[2 + 14 * i ..][0..14];
        const off: usize = @intCast(be64(e, 0));
        const len: usize = be32(e, 8);
        @memcpy(out[at..][0..len], file[off..][0..len]);
        at += len;
    }
    return out;
}

/// A raw codestream, or a JP2 or JPX file: the first compositing layer
/// (M.9.2.2) with its codestream (contiguous or fragmented) and the header
/// boxes that apply to it, those of the Codestream Header and Compositing
/// Layer Header boxes overriding the JP2 Header box's.
fn parseFile(arena: Allocator, bytes: []const u8) Error!File {
    if (bytes.len >= 4 and be32(bytes, 0) == 0xFF4FFF51) return .{ .codestream = bytes };
    var file: File = .{ .codestream = &.{} };
    // Fragments copied together: twice the file at most.
    var budget: u64 = 2 * @as(u64, bytes.len);
    var global: Header = .{};
    var have_jp2h = false;
    var cs_headers: std.ArrayList([]const u8) = .empty;
    var layer: ?[]const u8 = null;
    var streams: std.ArrayList(Box) = .empty;
    var pos: usize = 0;
    var n: usize = 0;
    while (nextBox(bytes, &pos)) |box| : (n += 1) {
        if (n >= max_boxes) break;
        switch (box.typ) {
            box_jp2h => if (!have_jp2h) {
                have_jp2h = true;
                try readHeader(arena, bytes, box.body, &global, &budget);
            },
            box_jpch => try cs_headers.append(arena, box.body),
            box_jplh => if (layer == null) {
                layer = box.body;
            },
            box_jp2c, box_ftbl => try streams.append(arena, box),
            else => {},
        }
    }

    // The layer has one codestream, and it is the first one in the file
    // (T.801 M.9.2.2; PDF limits JPX to the baseline, ISO 32000-2 7.4.9):
    // a Codestream Registration box naming another is not followed, and
    // other layers, compositing and animation are not rendered.
    var lh: Header = .{};
    if (layer) |l| try readHeader(arena, bytes, l, &lh, &budget);
    if (streams.items.len > 0) {
        const s = streams.items[0];
        if (s.typ == box_jp2c) {
            file.codestream = s.body;
        } else {
            var p: usize = 0;
            if (nextBox(s.body, &p)) |fl| if (fl.typ == box_flst) {
                file.codestream = (try fragments(arena, bytes, fl.body, &budget)) orelse &.{};
            };
        }
    }
    var ch: Header = .{};
    if (cs_headers.items.len > 0) try readHeader(arena, bytes, cs_headers.items[0], &ch, &budget);

    // Colour specifications by precedence and approximation (JP2 files
    // leave both at 0: file order).
    const colours = if (lh.colours.items.len > 0) lh.colours.items else global.colours.items;
    std.sort.insertion(Colour, colours, {}, Colour.before);
    file.jp2.colours = colours;
    if (ch.pclr orelse global.pclr) |b| file.jp2.palette = try parsePalette(arena, b);
    if (ch.cmap orelse global.cmap) |b| if (b.len >= 4) {
        const m = try arena.alloc(Cmap, b.len / 4);
        for (m, 0..) |*e, i| e.* = .{ .comp = be16(b, 4 * i), .palette = b[4 * i + 2] == 1, .column = b[4 * i + 3] };
        file.jp2.cmap = m;
    };
    if (lh.opct) |b| {
        // An Opacity box replaces any channel definitions.
        if (b.len >= 1 and b[0] <= 2) {
            file.jp2.opacity = .{ .typ = b[0] };
            if (b[0] == 2 and b.len >= 2) file.jp2.opacity.?.nch = b[1];
            if (b[0] == 2) file.jp2.opacity.?.key = b[@min(b.len, 2)..];
        }
    } else if (lh.cdef orelse global.cdef) |b| if (b.len >= 2) {
        const c = try arena.alloc(Cdef, @min(be16(b, 0), (b.len - 2) / 6));
        for (c, 0..) |*e, i| e.* = .{ .channel = be16(b, 2 + 6 * i), .typ = be16(b, 4 + 6 * i), .assoc = be16(b, 6 + 6 * i) };
        file.jp2.cdef = c;
    };

    const cs = file.codestream;
    if (cs.len < 4 or be32(cs, 0) != 0xFF4FFF51) {
        // Not a JP2 file (or a damaged one): look for the codestream itself.
        const i = std.mem.indexOf(u8, bytes, "\xFF\x4F\xFF\x51") orelse return error.InvalidJpx;
        file.codestream = bytes[i..];
    }
    return file;
}

fn parsePalette(arena: Allocator, b: []const u8) Allocator.Error!?Palette {
    if (b.len < 3) return null;
    const entries = be16(b, 0);
    const columns = b[2];
    if (entries == 0 or entries > 1024 or columns == 0 or b.len < 3 + @as(usize, columns)) return null;
    const bits = try arena.alloc(u8, columns);
    const signed = try arena.alloc(bool, columns);
    var row_bytes: usize = 0;
    for (0..columns) |k| {
        bits[k] = (b[3 + k] & 0x7F) + 1;
        signed[k] = b[3 + k] & 0x80 != 0;
        if (bits[k] > 38) return null;
        row_bytes += (bits[k] + 7) / 8;
    }
    var p: usize = 3 + @as(usize, columns);
    if (b.len - p < row_bytes * entries) return null;
    const values = try arena.alloc(u64, @as(usize, entries) * columns);
    for (0..entries) |e| {
        for (0..columns) |k| {
            var v: u64 = 0;
            for (0..(bits[k] + 7) / 8) |_| {
                v = v << 8 | b[p];
                p += 1;
            }
            values[e * columns + k] = v & ((@as(u64, 1) << @intCast(bits[k])) - 1);
        }
    }
    return .{ .entries = entries, .columns = columns, .bits = bits, .signed = signed, .values = values };
}

// Codestream markers

const Segment = struct { marker: u8, body: []const u8 };

/// The marker segment at `pos.*` (FF xx Lxx ...), clipped to the data; null
/// unless a marker with a plausible length is there. Advances `pos.*`.
fn segment(b: []const u8, pos: *usize) ?Segment {
    const p = pos.*;
    if (p > b.len or b.len - p < 4 or b[p] != 0xFF) return null;
    const len = be16(b, p + 2);
    if (len < 2) return null;
    const end = @min(p + 2 + @as(usize, len), b.len);
    pos.* = end;
    return .{ .marker = b[p + 1], .body = b[p + 4 .. end] };
}

const Comp = struct {
    prec: u8,
    signed: bool,
    dx: u8,
    dy: u8,
};

const Siz = struct {
    /// Capabilities (Rsiz): bit 15 marks Part 2 extensions.
    rsiz: u16 = 0,
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    tx0: u32,
    ty0: u32,
    tw: u32,
    th: u32,
    ntx: u32,
    nty: u32,
    comps: []Comp,

    fn part2(s: Siz, bit: u16) bool {
        return s.rsiz & 0x8000 != 0 and s.rsiz & bit != 0;
    }
};

/// Part 2 capability bits of Rsiz (Table A.2).
const cap_sso = 0x10;
const cap_pq = 0x800;

fn parseSiz(arena: Allocator, body: []const u8) Error!Siz {
    if (body.len < 36) return error.InvalidJpx;
    const x1 = be32(body, 2);
    const y1 = be32(body, 6);
    const x0 = be32(body, 10);
    const y0 = be32(body, 14);
    const tw = be32(body, 18);
    const th = be32(body, 22);
    const tx0 = be32(body, 26);
    const ty0 = be32(body, 30);
    const nc = be16(body, 34);
    if (x1 <= x0 or y1 <= y0 or tw == 0 or th == 0 or tx0 > x0 or ty0 > y0) return error.InvalidJpx;
    if (@as(u64, tx0) + tw <= x0 or @as(u64, ty0) + th <= y0) return error.InvalidJpx;
    if (nc == 0 or nc > max_components or body.len < 36 + 3 * @as(usize, nc)) return error.InvalidJpx;
    const ntx = ceilDiv(x1 - tx0, tw);
    const nty = ceilDiv(y1 - ty0, th);
    // Isot is 16 bits and 65535 is reserved.
    if (ntx * nty > 65535) return error.InvalidJpx;
    const comps = try arena.alloc(Comp, nc);
    for (comps, 0..) |*c, i| {
        const s = body[36 + 3 * i];
        c.* = .{ .prec = (s & 0x7F) + 1, .signed = s & 0x80 != 0, .dx = body[37 + 3 * i], .dy = body[38 + 3 * i] };
        if (c.dx == 0 or c.dy == 0 or c.prec > 38) return error.InvalidJpx;
    }
    return .{ .rsiz = be16(body, 0), .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1, .tx0 = tx0, .ty0 = ty0, .tw = tw, .th = th, .ntx = @intCast(ntx), .nty = @intCast(nty), .comps = comps };
}

/// Code-block style flags (SPcod).
const style_bypass = 1;
const style_reset = 2;
const style_termall = 4;
const style_vsc = 8;
const style_segsym = 32;
/// HT code-blocks (Part 15): all of them, or with style_mixed some.
const style_ht = 64;
const style_mixed = 128;

/// Coding style of a tile-component (SPcod, SPcoc).
const Style = struct {
    /// Decomposition levels NL. With `decomp` set it is resolved from the
    /// DFS (or the main header) once all headers are read.
    levels: u8 = 0,
    /// The levels byte named a DFS (main header) or ADS (tile-part header)
    /// marker segment: its index (Part 2 Table A.9), else 0.
    decomp: u8 = 0,
    /// Code-block width and height exponents.
    xcb: u8 = 6,
    ycb: u8 = 6,
    cblk: u8 = 0,
    /// Wavelet: 0 the 9/7, 1 the 5/3, 2-255 an ATK marker segment.
    kernel: u8 = 1,
    reversible: bool = true,
    /// Code-block anchor points (CBAP, Part 2 I.2).
    zx: u1 = 0,
    zy: u1 = 0,
    /// Single sample overlap (Part 2 Table A.11), 0 when not used.
    sso: u16 = 0,
    /// Passes coded before selective arithmetic coding bypass takes over:
    /// 10 (the fifth bit-plane), or with Part 2's block coder extensions
    /// (Annex P) 1, 4 or 7.
    bypass: u8 = 10,
    custom_precincts: bool = false,
    /// Precinct size exponents per resolution: PPx | PPy << 4.
    precincts: [33]u8 = @splat(0xFF),
    /// The signalled precinct bytes, kept for `levels` resolved later.
    raw: [33]u8 = @splat(0xFF),
    nraw: u8 = 0,

    /// Sets `levels` and the precinct sizes that go with them.
    fn setLevels(s: *Style, levels: u8) void {
        s.levels = @min(levels, 32);
        s.precincts = @splat(0xFF);
        if (!s.custom_precincts) return;
        for (0..@as(usize, s.levels) + 1) |r| {
            var v: u8 = if (r < s.nraw) s.raw[r] else if (s.nraw > 0) s.raw[s.nraw - 1] else 0xFF;
            // Only the lowest resolution may have 1-sample precincts.
            if (r > 0) {
                if (v & 0x0F == 0) v |= 0x01;
                if (v & 0xF0 == 0) v |= 0x10;
            }
            s.precincts[r] = v;
        }
    }
};

const Cod = struct {
    order: u8 = 0,
    layers: u16 = 1,
    /// Multiple component transform (SGcod, Part 2 Table A.8): 1 the Part
    /// 1 RCT or ICT, bits 1 and 2 the Part 2 transforms of the MCO stages.
    mct: u8 = 0,
    sop: bool = false,
    eph: bool = false,
    style: Style = .{},
};

const Quant = struct {
    /// 0 no quantisation, 1 scalar derived, 2 scalar expounded; Part 2:
    /// 3-5 with deadzone adjustments (C), 9 and 10 trellis coded (D).
    style: u8 = 0,
    guard: u8 = 2,
    exp: []const u8 = &.{},
    mant: []const u16 = &.{},
    /// Deadzone adjustments num_nzb (C-1) per sub-band, or one for all.
    nz: []const i16 = &.{},

    fn derived(q: *const Quant) bool {
        return q.style == 1 or q.style == 3 or q.style == 9;
    }

    fn tcq(q: *const Quant) bool {
        return q.style == 9 or q.style == 10;
    }
};

const Poc = struct { rs: u8, cs: u16, lye: u16, re: u8, ce: u16, order: u8 };

/// SPcod or SPcoc after the levels byte has been looked at; `scod` is the
/// Scod or Scoc byte.
fn parseStyle(sp_in: []const u8, scod: u8, rsiz: u16) Error!Style {
    var sp = sp_in;
    var bypass: u8 = 10;
    if (scod & 0x20 != 0 and sp.len >= 7) {
        // Block coder extensions (Part 2 A.2.3, CAP Ccap2): SXcod follows
        // SPcod, and its low bits start the bypass at bit-plane 2, 3 or 4
        // (Annex P).
        const v = be16(sp, sp.len - 2) & 3;
        if (v != 0) bypass = @intCast(1 + 3 * (v - 1));
        sp = sp[0 .. sp.len - 2];
    }
    if (sp.len < 5) return error.InvalidJpx;
    if (sp[1] > 8 or sp[2] > 8 or sp[1] + sp[2] > 8) return error.InvalidJpx;
    var s: Style = .{
        .xcb = sp[1] + 2,
        .ycb = sp[2] + 2,
        .cblk = sp[3],
        .kernel = sp[4],
        .reversible = sp[4] != 0,
        .zx = @intCast(scod >> 3 & 1),
        .zy = @intCast(scod >> 4 & 1),
        .custom_precincts = scod & 1 != 0,
        .bypass = bypass,
    };
    var levels: u8 = 0;
    if (sp[0] <= 32) {
        levels = sp[0];
    } else if (sp[0] >= 0x81) {
        s.decomp = sp[0] & 0x7F;
    } else return error.InvalidJpx;
    var pos: usize = 5;
    // The SSO field follows the transform when Rsiz says it may: the
    // length decides, as encoders disagree about the capability bit.
    const rest = sp.len - pos;
    const want: usize = if (s.custom_precincts) @as(usize, levels) + 1 else 0;
    const sso_bit = rsiz & 0x8000 != 0 and rsiz & cap_sso != 0;
    if (rest >= 2 and (if (s.decomp != 0) sso_bit else rest >= want + 2 and (sso_bit or rest == want + 2))) {
        s.sso = be16(sp, pos);
        if (s.sso & 0x8000 == 0 and s.sso & 0x4000 == 0) s.sso = 0;
        pos += 2;
    }
    if (s.custom_precincts) {
        const n = @min(sp.len - pos, 33);
        if (n == 0) return error.InvalidJpx;
        @memcpy(s.raw[0..n], sp[pos..][0..n]);
        s.nraw = @intCast(n);
        if (s.decomp == 0 and n < want) return error.InvalidJpx;
    }
    s.setLevels(levels);
    return s;
}

fn parseCod(body: []const u8, rsiz: u16) Error!Cod {
    if (body.len < 5) return error.InvalidJpx;
    const scod = body[0];
    const c: Cod = .{
        .order = body[1],
        .layers = be16(body, 2),
        .mct = body[4],
        .sop = scod & 2 != 0,
        .eph = scod & 4 != 0,
        .style = try parseStyle(body[5..], scod, rsiz),
    };
    if (c.order > 4 or c.layers == 0) return error.InvalidJpx;
    return c;
}

/// QCD, QCC, QPD and QPC bodies from the Sqcx byte on.
fn parseQuant(a: Allocator, body: []const u8) Error!Quant {
    if (body.len < 1) return error.InvalidJpx;
    var q: Quant = .{ .style = body[0] & 0x1F, .guard = body[0] >> 5 };
    const v = body[1..];
    switch (q.style) {
        0 => {
            if (v.len == 0) return error.InvalidJpx;
            const exp = try a.alloc(u8, v.len);
            for (exp, v) |*e, b| e.* = b >> 3;
            q.exp = exp;
        },
        1, 2, 9, 10 => {
            const n = if (q.style == 1 or q.style == 9) @min(v.len / 2, 1) else v.len / 2;
            if (n == 0) return error.InvalidJpx;
            const exp = try a.alloc(u8, n);
            const mant = try a.alloc(u16, n);
            for (0..n) |i| {
                const w = be16(v, 2 * i);
                exp[i] = @intCast(w >> 11);
                mant[i] = w & 0x7FF;
            }
            q.exp = exp;
            q.mant = mant;
        },
        3, 5 => {
            // num_nzb in the high half of each 32-bit value.
            const n = if (q.style == 3) @min(v.len / 4, 1) else v.len / 4;
            if (n == 0) return error.InvalidJpx;
            const exp = try a.alloc(u8, n);
            const mant = try a.alloc(u16, n);
            const nz = try a.alloc(i16, n);
            for (0..n) |i| {
                nz[i] = @bitCast(be16(v, 4 * i));
                const w = be16(v, 4 * i + 2);
                exp[i] = @intCast(w >> 11);
                mant[i] = w & 0x7FF;
            }
            q.exp = exp;
            q.mant = mant;
            q.nz = nz;
        },
        4 => {
            // One num_nzb, then a step size per sub-band.
            if (v.len < 4) return error.InvalidJpx;
            const n = (v.len - 2) / 2;
            const exp = try a.alloc(u8, n);
            const mant = try a.alloc(u16, n);
            const nz = try a.alloc(i16, 1);
            nz[0] = @bitCast(be16(v, 0));
            for (0..n) |i| {
                const w = be16(v, 2 + 2 * i);
                exp[i] = @intCast(w >> 11);
                mant[i] = w & 0x7FF;
            }
            q.exp = exp;
            q.mant = mant;
            q.nz = nz;
        },
        else => return error.InvalidJpx,
    }
    return q;
}

// Part 2 marker segments (ISO/IEC 15444-2, A.3)

/// One coefficient of a lifting step: the sample `d` positions away
/// (always odd) weighted by `a` (`ai` in reversible kernels).
const Tap = struct { d: i32, a: f64, ai: i64 = 0 };

const KStep = struct {
    taps: []const Tap,
    /// Reversible steps: V -= floor((sum + beta) / 2^eps) (H-3).
    eps: u6 = 0,
    beta_i: i64 = 0,
};

/// A wavelet kernel: Part 1's two, or an ATK marker segment's (Part 2
/// Annexes G and H) with whole-sample symmetric kernels unfolded to the
/// arbitrary form (H.1.2).
const Kernel = struct {
    reversible: bool,
    /// The first reconstruction step updates the odd-indexed samples.
    minit: u1 = 0,
    /// Whole-sample symmetric boundary extension, else constant (H.2.4).
    ext_ws: bool = true,
    /// Scaling of irreversible kernels (H-1, H-2).
    k: f64 = 1,
    /// Lifting steps in the order reconstruction applies them: the order
    /// of the ATK marker segment, as Kakadu writes and OpenJPH reads it.
    steps: []const KStep,
    /// Lifting work per sample.
    taps: u32 = 4,
    /// The farthest tap.
    reach: u32 = 1,
};

fn sym(comptime a: f64) [2]Tap {
    const ai: i64 = if (@round(a) == a) @intFromFloat(a) else 0;
    return .{ .{ .d = -1, .a = a, .ai = ai }, .{ .d = 1, .a = a, .ai = ai } };
}

const kernel_53: Kernel = .{
    .reversible = true,
    .steps = &.{
        .{ .taps = &sym(1), .eps = 2, .beta_i = 2 },
        .{ .taps = &sym(-1), .eps = 1, .beta_i = 1 },
    },
};

const kernel_97: Kernel = .{
    .reversible = false,
    .k = 1.230174104914001,
    .steps = &.{
        .{ .taps = &sym(0.443506852043971) },
        .{ .taps = &sym(0.882911075530934) },
        .{ .taps = &sym(-0.052980118572961) },
        .{ .taps = &sym(-1.586134342059924) },
    },
    .taps = 8,
};

/// A number of an ATK or MCT marker segment: 0 i8, 1 i16, 2 f32, 3 f64,
/// 4 binary128 (read to f64 precision).
fn readNum(b: []const u8, pos: usize, typ: u3) f64 {
    switch (typ) {
        0 => return @floatFromInt(@as(i8, @bitCast(b[pos]))),
        1 => return @floatFromInt(@as(i16, @bitCast(be16(b, pos)))),
        2 => return finite(@as(f32, @bitCast(be32(b, pos)))),
        3 => return finite(@as(f64, @bitCast(be64(b, pos)))),
        else => {
            const hi = be64(b, pos);
            const e: i32 = @intCast(hi >> 48 & 0x7FFF);
            if (e == 0 or e == 0x7FFF) return 0;
            const frac = @as(f64, @floatFromInt(hi & 0xFFFF_FFFF_FFFF)) / 0x1p48;
            const v = std.math.ldexp(1 + frac, std.math.clamp(e - 16383, -1100, 1100));
            return finite(if (hi >> 63 != 0) -v else v);
        },
    }
}

fn finite(v: anytype) f64 {
    const f: f64 = @floatCast(v);
    return if (std.math.isFinite(f)) f else 0;
}

fn be64(b: []const u8, i: usize) u64 {
    return std.mem.readInt(u64, b[i..][0..8], .big);
}

const numSize = [5]usize{ 1, 2, 4, 8, 16 };

const Atk = struct { index: u8, kernel: *const Kernel };

/// ATK (A.3.5). Reversible kernels have Batk as wide as the coefficients
/// in the 2002 text and 16 bits in OpenJPH: the length decides.
fn parseAtk(a: Allocator, body: []const u8) Error!Atk {
    if (body.len < 3) return error.InvalidJpx;
    const satk = be16(body, 0);
    const index: u8 = @truncate(satk);
    const typ: u3 = @intCast(satk >> 8 & 7);
    if (index < 2 or typ > 4) return error.InvalidJpx;
    const ws = satk & 0x800 != 0;
    const rev = satk & 0x1000 != 0;
    const csize = numSize[typ];
    var bsize = csize;
    if (rev and csize != 2 and atkLength(body, csize, ws, rev, csize) != body.len and
        atkLength(body, csize, ws, rev, 2) == body.len) bsize = 2;
    if (atkLength(body, csize, ws, rev, bsize) > body.len) return error.InvalidJpx;

    const k = try a.create(Kernel);
    k.* = .{ .reversible = rev, .minit = @intCast(satk >> 13 & 1), .ext_ws = ws or satk & 0x4000 != 0, .steps = &.{}, .taps = 0 };
    var pos: usize = 2;
    if (!rev) {
        k.k = readNum(body, pos, typ);
        if (k.k == 0) k.k = 1;
        pos += csize;
    }
    const n = body[pos];
    pos += 1;
    const steps = try a.alloc(KStep, n);
    for (steps, 0..) |*st, j| {
        const m: u1 = k.minit ^ @as(u1, @intCast(j & 1));
        var off: i32 = 0;
        if (!ws) {
            off = @as(i8, @bitCast(body[pos]));
            pos += 1;
        }
        st.* = .{ .taps = &.{} };
        if (rev) {
            st.eps = @intCast(@min(body[pos], 62));
            pos += 1;
            const beta: f64 = if (bsize == csize) readNum(body, pos, typ) else @floatFromInt(@as(i16, @bitCast(be16(body, pos))));
            st.beta_i = @intFromFloat(std.math.clamp(@round(beta), -0x1p40, 0x1p40));
            pos += bsize;
        }
        const l = body[pos];
        pos += 1;
        const taps = try a.alloc(Tap, if (ws) 2 * @as(usize, l) else l);
        for (0..l) |i| {
            var c = readNum(body, pos, typ);
            pos += csize;
            // Reversible kernels have integer coefficients (H.1).
            if (rev) c = std.math.clamp(@round(c), -0x1p20, 0x1p20);
            const ai: i64 = if (rev) @intFromFloat(c) else 0;
            const ii: i32 = @intCast(i);
            if (ws) {
                taps[2 * i] = .{ .d = -(2 * ii + 1), .a = c, .ai = ai };
                taps[2 * i + 1] = .{ .d = 2 * ii + 1, .a = c, .ai = ai };
            } else {
                // H-3: Vext(2n + 1 - m + 2(k + off)) for V(2n + m).
                taps[i] = .{ .d = 1 - 2 * @as(i32, m) + 2 * (ii + off), .a = c, .ai = ai };
            }
        }
        st.taps = taps;
        k.taps += @intCast(taps.len);
        for (taps) |tp| k.reach = @max(k.reach, @abs(tp.d));
    }
    k.steps = steps;
    return .{ .index = index, .kernel = k };
}

fn atkLength(body: []const u8, csize: usize, ws: bool, rev: bool, bsize: usize) usize {
    var pos: usize = 2;
    if (!rev) pos += csize;
    if (pos >= body.len) return std.math.maxInt(usize);
    const n = body[pos];
    pos += 1;
    for (0..n) |_| {
        if (!ws) pos += 1;
        if (rev) pos += 1 + bsize;
        if (pos >= body.len) return std.math.maxInt(usize);
        pos += 1 + @as(usize, body[pos]) * csize;
    }
    return pos;
}

/// A string of 2-bit elements, most significant first (DFS, ADS).
fn twoBits(a: Allocator, b: []const u8, pos: *usize, n: usize) Error![]u2 {
    const bytes = (n + 3) / 4;
    if (b.len - @min(pos.*, b.len) < bytes) return error.InvalidJpx;
    const out = try a.alloc(u2, n);
    for (out, 0..) |*v, i| v.* = @intCast(b[pos.* + i / 4] >> @intCast(6 - 2 * (i % 4)) & 3);
    pos.* += bytes;
    return out;
}

/// DFS (A.3.3): how each decomposition level splits (1 both ways, 2
/// horizontally, 3 vertically).
const Dfs = struct { index: u16, d: []const u2 };

fn parseDfs(a: Allocator, body: []const u8) Error!Dfs {
    if (body.len < 3) return error.InvalidJpx;
    var pos: usize = 3;
    return .{ .index = be16(body, 0), .d = try twoBits(a, body, &pos, body[2]) };
}

/// ADS (A.3.4): sub-levels per decomposition level and how the sub-bands
/// split further.
const Ads = struct { index: u8, theta: []const u2, ds: []const u2 };

fn parseAds(a: Allocator, body: []const u8) Error!Ads {
    if (body.len < 3) return error.InvalidJpx;
    var pos: usize = 2;
    const theta = try twoBits(a, body, &pos, body[1]);
    if (pos >= body.len) return error.InvalidJpx;
    const n = body[pos];
    pos += 1;
    return .{ .index = body[0], .theta = theta, .ds = try twoBits(a, body, &pos, n) };
}

/// An MCT array (A.3.7), its series put together.
const Mct = struct {
    /// Index (bits 0-7) and type (bits 8-9: dependency, decorrelation,
    /// offset).
    imct: u16,
    next_z: u16 = 0,
    values: std.ArrayList(f64) = .empty,
};

/// An MCC series (A.3.8): its bytes after Zmcc and Imcc, put together.
const Mcc = struct {
    index: u8,
    next_z: u16 = 0,
    bytes: std.ArrayList(u8) = .empty,
};

/// A component collection of an MCC marker segment.
const Collection = struct {
    /// 0 array-based dependency, 1 decorrelation, 3 wavelet-based.
    kind: u8,
    inputs: []const u16,
    outputs: []const u16,
    /// Array: matrix and offset MCT indices. Wavelet: kernel (0 9/7, 1
    /// 5/3, else ATK), offset MCT index, levels, and the origin Omcc.
    matrix: u8,
    offset: u8,
    reversible: bool,
    levels: u8 = 0,
    origin: u32 = 0,
};

fn parseCollections(a: Allocator, b: []const u8) Error![]Collection {
    if (b.len < 2) return error.InvalidJpx;
    const q = be16(b, 0);
    var pos: usize = 2;
    var list: std.ArrayList(Collection) = .empty;
    for (0..q) |_| {
        if (b.len - pos < 3) break;
        const kind = b[pos] & 3;
        pos += 1;
        const inputs = try indexList(a, b, &pos);
        if (b.len - pos < 2) break;
        const outputs = try indexList(a, b, &pos);
        if (b.len - pos < 3) break;
        const t: u32 = @as(u32, b[pos]) << 16 | @as(u32, b[pos + 1]) << 8 | b[pos + 2];
        pos += 3;
        var c: Collection = .{
            .kind = kind,
            .inputs = inputs,
            .outputs = outputs,
            .matrix = @truncate(t),
            .offset = @truncate(t >> 8),
            .reversible = t >> 16 & 1 != 0,
        };
        if (kind == 3) {
            if (b.len - pos < 4) break;
            c.levels = @intCast(t >> 16 & 0x3F);
            c.reversible = false;
            c.origin = be32(b, pos);
            pos += 4;
        } else if (kind == 2) continue;
        try list.append(a, c);
    }
    return list.items;
}

/// Nmcc or Mmcc and the indices after it.
fn indexList(a: Allocator, b: []const u8, pos: *usize) Error![]u16 {
    if (b.len - pos.* < 2) return error.InvalidJpx;
    const v = be16(b, pos.*);
    pos.* += 2;
    const wide = v & 0x8000 != 0;
    const n: usize = v & 0x7FFF;
    const size: usize = if (wide) 2 else 1;
    if (n == 0 or n > max_components or b.len - pos.* < n * size) return error.InvalidJpx;
    const out = try a.alloc(u16, n);
    for (out, 0..) |*o, i| o.* = if (wide) be16(b, pos.* + 2 * i) else b[pos.* + i];
    pos.* += n * size;
    return out;
}

const Depth = struct { prec: u8, signed: bool };

fn depth(v: u8) Depth {
    return .{ .prec = @min((v & 0x7F) + 1, 38), .signed = v & 0x80 != 0 };
}

/// CBD (A.3.6): the components after the multiple component transform.
fn parseCbd(a: Allocator, body: []const u8, nc: usize) Error![]const Depth {
    if (body.len < 3) return error.InvalidJpx;
    const v = be16(body, 0);
    const n: usize = v & 0x7FFF;
    if (n == 0 or n > max_components) return error.InvalidJpx;
    const out = try a.alloc(Depth, n);
    _ = nc;
    if (v & 0x8000 != 0) {
        @memset(out, depth(body[2]));
    } else {
        if (body.len < 2 + n) return error.InvalidJpx;
        for (out, 0..) |*o, i| o.* = depth(body[2 + i]);
    }
    return out;
}

/// NLT (A.3.10): a non-linearity for one component (or 65535: all).
const Nlt = struct {
    comp: u16,
    out: Depth,
    /// 0 none, 1 gamma, 2 LUT (Annex K); 3 binary complement to sign
    /// magnitude as OpenJPH writes it.
    typ: u8,
    e: f64 = 1,
    s: f64 = 1,
    t: f64 = 0,
    ga: f64 = 1,
    gb: f64 = 0,
    dmin: f64 = 0,
    dmax: f64 = 1,
    /// LUT values normalised to 0..1.
    lut: []const f64 = &.{},
};

fn parseNlt(a: Allocator, body: []const u8) Error!Nlt {
    if (body.len < 4) return error.InvalidJpx;
    var n: Nlt = .{ .comp = be16(body, 0), .out = depth(body[2]), .typ = body[3] };
    const p = body[4..];
    switch (n.typ) {
        0, 3 => {},
        1 => {
            if (p.len < 15) return error.InvalidJpx;
            var v: [5]f64 = undefined;
            for (&v, 0..) |*x, i| x.* = @as(f64, @floatFromInt(p[3 * i])) + @as(f64, @floatFromInt(be16(p, 3 * i + 1))) / 65535.0;
            n.e = if (v[0] == 0) 1 else v[0];
            n.s = if (v[1] == 0) 1 else v[1];
            n.t = v[2];
            n.ga = if (v[3] == 0) 1 else v[3];
            n.gb = v[4];
        },
        2 => {
            if (p.len < 11) return error.InvalidJpx;
            const points = @as(usize, be16(p, 0)) + 1;
            n.dmin = @as(f64, @floatFromInt(be32(p, 2))) / 4294967295.0;
            n.dmax = @as(f64, @floatFromInt(be32(p, 6))) / 4294967295.0;
            const pt = std.math.clamp(p[10], 1, 32);
            const size: usize = if (pt <= 8) 1 else if (pt <= 16) 2 else 4;
            if (p.len < 11 + points * size or points < 2 or n.dmax <= n.dmin) return error.InvalidJpx;
            const scale: f64 = @floatFromInt((@as(u64, 1) << @intCast(pt)) - 1);
            const lut = try a.alloc(f64, points);
            for (lut, 0..) |*t, i| {
                const raw: u32 = switch (size) {
                    1 => p[11 + i],
                    2 => be16(p, 11 + 2 * i),
                    else => be32(p, 11 + 4 * i),
                };
                t.* = @min(@as(f64, @floatFromInt(raw)) / scale, 1);
            }
            n.lut = lut;
        },
        else => return error.InvalidJpx,
    }
    return n;
}

/// DCO (A.3.1): an offset per component.
fn parseDco(a: Allocator, body: []const u8, nc: usize) Error![]const f64 {
    if (body.len < 1) return error.InvalidJpx;
    const typ = body[0];
    if (typ > 3) return error.InvalidJpx;
    const size = numSize[typ];
    const out = try a.alloc(f64, nc);
    @memset(out, 0);
    for (out, 0..) |*o, i| {
        const pos = 1 + i * size;
        if (pos + size > body.len) break;
        o.* = switch (typ) {
            0 => @floatFromInt(body[pos]),
            1 => @floatFromInt(@as(i16, @bitCast(be16(body, pos)))),
            2 => finite(@as(f32, @bitCast(be32(body, pos)))),
            else => finite(@as(f64, @bitCast(be64(body, pos)))),
        };
    }
    return out;
}

/// VMS (A.3.2): visual masking (Annex E).
const Vms = struct {
    comp: u16,
    minlevel: u8,
    block_bounds: bool,
    win: u8,
    bits: u8,
    alpha: f64,
    beta: f64,
};

fn parseVms(body: []const u8) Error!Vms {
    if (body.len < 7) return error.InvalidJpx;
    return .{
        .comp = be16(body, 0),
        .minlevel = @min(body[2] & 0x7F, 33),
        .block_bounds = body[2] & 0x80 != 0,
        .win = @min(body[3], 8),
        .bits = body[4],
        .alpha = if (body[5] == 0) 1 else @as(f64, @floatFromInt(body[5])) / 128.0,
        .beta = @as(f64, @floatFromInt(body[6])) / 128.0,
    };
}

/// An arbitrary region of interest (A.2.5, Annex L).
const Roi = struct {
    comp: u16,
    ellipse: bool,
    shift: u8,
    xa: u32,
    ya: u32,
    xb: u32,
    yb: u32,
};

/// Quantisation for a resolution and precinct (QPD, QPC: A.3.11-12).
const PrecQuant = struct {
    /// Null for QPD (every component).
    comp: ?u16,
    res: u8,
    prec: u16,
    quant: *const Quant,
};

/// Coding parameters of the main header or of one tile.
const Params = struct {
    cod: ?*Cod = null,
    coc: []?*Style = &.{},
    qcd: ?*Quant = null,
    qcc: []?*Quant = &.{},
    /// ROI shift per component; null where no RGN marker set one.
    rgn: []?u8 = &.{},
    pocs: std.ArrayList(Poc) = .empty,
    // Part 2
    atk: std.ArrayList(Atk) = .empty,
    dfs: std.ArrayList(Dfs) = .empty,
    ads: std.ArrayList(Ads) = .empty,
    mct: std.ArrayList(Mct) = .empty,
    mcc: std.ArrayList(Mcc) = .empty,
    /// MCO stages (MCC indices); null without an MCO marker segment.
    mco: ?[]const u8 = null,
    cbd: ?[]const Depth = null,
    nlt: std.ArrayList(Nlt) = .empty,
    dco: ?[]const f64 = null,
    vms: std.ArrayList(Vms) = .empty,
    rois: std.ArrayList(Roi) = .empty,
    pq: std.ArrayList(PrecQuant) = .empty,

    fn kernel(p: *const Params, index: u8) ?*const Kernel {
        var i = p.atk.items.len;
        while (i > 0) {
            i -= 1;
            if (p.atk.items[i].index == index) return p.atk.items[i].kernel;
        }
        return null;
    }

    fn array(p: *const Params, index: u8, kind: u2) ?[]const f64 {
        for (p.mct.items) |m| {
            if (m.imct & 0xFF == index and m.imct >> 8 & 3 == kind) return m.values.items;
        }
        return null;
    }

    fn collections(p: *const Params, a: Allocator, index: u8) Allocator.Error!?[]Collection {
        for (p.mcc.items) |m| {
            if (m.index == index) return parseCollections(a, m.bytes.items) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
        }
        return null;
    }
};

const Part = struct {
    data: []const u8,
    /// This tile-part's packet headers from the main header's PPM.
    ppm: ?[]const u8 = null,
};

const TileHeader = struct {
    params: Params = .{},
    parts: std.ArrayList(Part) = .empty,
    /// PPT marker contents in order.
    ppt: std.ArrayList([]const u8) = .empty,
};

/// Progression order changes kept per tile; more are ignored.
const max_pocs = 32;
/// Precincts per tile, over all components and resolutions.
const max_precincts = 1 << 20;
/// Code-blocks with state (about 33 bytes each) and pieces of code-block
/// data (16 bytes each) per tile: far more than real images have, but a
/// few bytes of a crafted file could ask for gigabytes.
const max_blocks = 1 << 21;
const max_chunks = 1 << 22;
/// Work charged for each code-block a packet header visits: walking its
/// inclusion tag tree costs as much as decoding a few dozen samples.
const header_block_cost = 16;

// Decoder

const Decoder = struct {
    gpa: Allocator,
    /// Headers and other small things, freed together.
    arena: Allocator,
    bytes: []const u8,
    opts: Options,
    siz: Siz = undefined,
    main: Params = .{},
    tiles: []?*TileHeader = &.{},
    /// Concatenated PPM contents, and the read position for the next
    /// tile-part's record.
    ppm: std.ArrayList(u8) = .empty,
    ppm_pos: usize = 0,
    have_ppm: bool = false,
    /// Offset of the first SOT.
    tiles_pos: usize = 0,
    /// Resolution levels dropped.
    reduce: u5 = 0,
    /// Decoded components at the reduced resolution, unsigned.
    planes: [][]u16 = &.{},
    plane_w: []u32 = &.{},
    plane_h: []u32 = &.{},
    /// Work done and allowed (roughly: samples visited by tier-1 passes).
    work: u64 = 0,
    budget: u64 = 0,
    /// The image's output components (Part 2 J.2): one plane each.
    outs: []Out = &.{},
    /// Some output component has a non-linearity (Annex K).
    nlt: bool = false,
    /// Tiles overlapping by a sample (TSSO, I.4), and which neighbour
    /// wins the shared samples (1: right or bottom).
    tsso: ?struct { h: u1, v: u1 } = null,
    t1: T1 = .{},
    ht: htj2k.Scratch = .{},
    seg_buf: std.ArrayList(u8) = .empty,
    ref_buf: std.ArrayList(u8) = .empty,

    fn deinit(d: *Decoder) void {
        for (d.planes) |p| d.gpa.free(p);
        d.gpa.free(d.planes);
        d.t1.deinit(d.gpa);
        d.ht.deinit(d.gpa);
        d.seg_buf.deinit(d.gpa);
        d.ref_buf.deinit(d.gpa);
    }

    fn compIndex(d: *const Decoder, body: []const u8, pos: *usize) ?usize {
        const wide = d.siz.comps.len >= 257;
        const n: usize = if (wide) 2 else 1;
        if (body.len < pos.* + n) return null;
        const c: usize = if (wide) be16(body, pos.*) else body[pos.*];
        pos.* += n;
        return if (c < d.siz.comps.len) c else null;
    }

    fn readMainHeader(d: *Decoder) Error!void {
        const b = d.bytes;
        if (b.len < 4 or be16(b, 0) != 0xFF4F) return error.InvalidJpx;
        var pos: usize = 2;
        const siz = segment(b, &pos) orelse return error.InvalidJpx;
        if (siz.marker != 0x51) return error.InvalidJpx;
        d.siz = try parseSiz(d.arena, siz.body);
        const nt = @as(usize, d.siz.ntx) * d.siz.nty;
        d.tiles = try d.arena.alloc(?*TileHeader, nt);
        @memset(d.tiles, null);
        while (pos + 2 <= b.len and b[pos] == 0xFF and b[pos + 1] != 0x90 and b[pos + 1] != 0xD9) {
            const seg = segment(b, &pos) orelse break;
            d.marker(&d.main, seg) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {}, // a damaged segment: skip it
            };
        }
        d.tiles_pos = pos;
    }

    /// A COD, COC, QCD, QCC, RGN, POC, PPM or PPT marker segment, for the
    /// main header or a tile. Other markers are skipped.
    fn marker(d: *Decoder, p: *Params, seg: Segment) Error!void {
        const a = d.arena;
        const nc = d.siz.comps.len;
        const body = seg.body;
        switch (seg.marker) {
            0x52 => {
                const c = try a.create(Cod);
                c.* = try parseCod(body, d.siz.rsiz);
                p.cod = c;
            },
            0x53 => {
                var pos: usize = 0;
                const ci = d.compIndex(body, &pos) orelse return error.InvalidJpx;
                if (body.len < pos + 1) return error.InvalidJpx;
                const s = try a.create(Style);
                s.* = try parseStyle(body[pos + 1 ..], body[pos], d.siz.rsiz);
                if (p.coc.len == 0) {
                    p.coc = try a.alloc(?*Style, nc);
                    @memset(p.coc, null);
                }
                p.coc[ci] = s;
            },
            0x5C => {
                const q = try a.create(Quant);
                q.* = try parseQuant(a, body);
                p.qcd = q;
            },
            0x5D => {
                var pos: usize = 0;
                const ci = d.compIndex(body, &pos) orelse return error.InvalidJpx;
                const q = try a.create(Quant);
                q.* = try parseQuant(a, body[pos..]);
                if (p.qcc.len == 0) {
                    p.qcc = try a.alloc(?*Quant, nc);
                    @memset(p.qcc, null);
                }
                p.qcc[ci] = q;
            },
            0x5E => {
                // Arbitrary regions (Part 2 A.2.5) have a 16-bit Crgn
                // when the segment is 20 bytes long.
                if (body.len == 19 or body.len == 20) {
                    const w: usize = body.len - 18;
                    const comp: u16 = if (w == 2) be16(body, 0) else body[0];
                    const srgn = body[w];
                    if (srgn != 1 and srgn != 2) return error.InvalidJpx;
                    if (comp != 65535 and comp >= nc) return error.InvalidJpx;
                    const v = body[w + 1 ..];
                    try p.rois.append(a, .{ .comp = comp, .ellipse = srgn == 2, .shift = v[0], .xa = be32(v, 1), .ya = be32(v, 5), .xb = be32(v, 9), .yb = be32(v, 13) });
                    return;
                }
                var pos: usize = 0;
                const ci = d.compIndex(body, &pos) orelse return error.InvalidJpx;
                if (body.len < pos + 2 or body[pos] != 0) return error.InvalidJpx;
                if (p.rgn.len == 0) {
                    p.rgn = try a.alloc(?u8, nc);
                    @memset(p.rgn, null);
                }
                p.rgn[ci] = @min(body[pos + 1], 37);
            },
            0x5F => {
                const wide = nc >= 257;
                const step: usize = if (wide) 9 else 7;
                var pos: usize = 0;
                while (body.len - pos >= step and p.pocs.items.len < max_pocs) : (pos += step) {
                    const e = body[pos..][0..step];
                    var poc: Poc = undefined;
                    if (wide) {
                        poc = .{ .rs = e[0], .cs = be16(e, 1), .lye = be16(e, 3), .re = e[5], .ce = be16(e, 6), .order = e[8] };
                        if (poc.ce == 0) poc.ce = 16384;
                    } else {
                        poc = .{ .rs = e[0], .cs = e[1], .lye = be16(e, 2), .re = e[4], .ce = e[5], .order = e[6] };
                        if (poc.ce == 0) poc.ce = 256;
                    }
                    if (poc.order > 4) continue;
                    try p.pocs.append(a, poc);
                }
            },
            0x60 => if (body.len >= 1) {
                // PPM: Zppm, then (Nppm, Ippm) records that may run on into
                // the next PPM segment.
                if (p == &d.main) {
                    try d.ppm.appendSlice(a, body[1..]);
                    d.have_ppm = true;
                }
            },
            // Part 2
            0x5A, 0x5B => {
                var pos: usize = 0;
                var comp: ?u16 = null;
                if (seg.marker == 0x5B) comp = @intCast(d.compIndex(body, &pos) orelse return error.InvalidJpx);
                if (body.len < pos + 3) return error.InvalidJpx;
                const pl = body[pos];
                pos += 1;
                var prec: u16 = body[pos];
                pos += 1;
                if (pl >= 128) {
                    prec = be16(body, pos - 1);
                    pos += 1;
                }
                const q = try a.create(Quant);
                q.* = try parseQuant(a, body[@min(pos, body.len)..]);
                try p.pq.append(a, .{ .comp = comp, .res = pl & 0x7F, .prec = prec, .quant = q });
            },
            0x70 => p.dco = try parseDco(a, body, nc),
            0x71 => try p.vms.append(a, try parseVms(body)),
            0x72 => if (p == &d.main) try p.dfs.append(a, try parseDfs(a, body)),
            0x73 => try p.ads.append(a, try parseAds(a, body)),
            0x74 => {
                if (body.len < 4) return error.InvalidJpx;
                const z = be16(body, 0);
                const imct = be16(body, 2);
                const typ: u2 = @intCast(imct >> 10 & 3);
                var pos: usize = 4;
                var m: *Mct = undefined;
                if (z == 0) {
                    if (body.len < 6) return error.InvalidJpx;
                    pos = 6;
                    // A later series with the same index replaces it.
                    for (p.mct.items, 0..) |old, i| if (old.imct & 0x3FF == imct & 0x3FF) {
                        _ = p.mct.orderedRemove(i);
                        break;
                    };
                    try p.mct.append(a, .{ .imct = imct & 0x3FF });
                    m = &p.mct.items[p.mct.items.len - 1];
                } else {
                    m = for (p.mct.items) |*old| {
                        if (old.imct == imct & 0x3FF) break old;
                    } else return error.InvalidJpx;
                    if (z != m.next_z) return error.InvalidJpx;
                }
                m.next_z = z +% 1;
                const size: usize = switch (typ) {
                    0 => 2,
                    1, 2 => 4,
                    3 => 8,
                };
                while (pos + size <= body.len) : (pos += size) {
                    try m.values.append(a, switch (typ) {
                        0 => @floatFromInt(@as(i16, @bitCast(be16(body, pos)))),
                        1 => @floatFromInt(@as(i32, @bitCast(be32(body, pos)))),
                        2 => finite(@as(f32, @bitCast(be32(body, pos)))),
                        3 => finite(@as(f64, @bitCast(be64(body, pos)))),
                    });
                }
            },
            0x75 => {
                if (body.len < 3) return error.InvalidJpx;
                const z = be16(body, 0);
                const index = body[2];
                if (z == 0) {
                    // Ymcc, then Qmcc and the collections.
                    if (body.len < 7) return error.InvalidJpx;
                    for (p.mcc.items, 0..) |old, i| if (old.index == index) {
                        _ = p.mcc.orderedRemove(i);
                        break;
                    };
                    try p.mcc.append(a, .{ .index = index, .next_z = 1 });
                    try p.mcc.items[p.mcc.items.len - 1].bytes.appendSlice(a, body[5..]);
                } else {
                    const m = for (p.mcc.items) |*old| {
                        if (old.index == index) break old;
                    } else return error.InvalidJpx;
                    if (z != m.next_z) return error.InvalidJpx;
                    m.next_z = z +% 1;
                    try m.bytes.appendSlice(a, body[3..]);
                }
            },
            0x76 => try p.nlt.append(a, try parseNlt(a, body)),
            0x77 => if (body.len >= 1) {
                p.mco = body[1..][0..@min(body[0], body.len - 1)];
            },
            0x78 => if (p == &d.main) {
                p.cbd = try parseCbd(a, body, nc);
            },
            0x79 => try p.atk.append(a, try parseAtk(a, body)),
            else => {},
        }
    }

    /// Records the tile-parts and parses their headers. Stops quietly at
    /// the first damage it cannot step over.
    fn readTileParts(d: *Decoder) Error!void {
        const b = d.bytes;
        var pos = d.tiles_pos;
        // Precinct-dependent quantisation (Part 2) widens TPsot and TNsot.
        const lsot: u16 = if (d.siz.part2(cap_pq)) 12 else 10;
        while (pos + 12 <= b.len) {
            const l = be16(b, pos + 2);
            if (b[pos] != 0xFF or b[pos + 1] != 0x90 or (l != 10 and l != lsot) or pos + 2 + l > b.len) {
                if (b[pos] == 0xFF and b[pos + 1] == 0xD9) break;
                // Damaged: resume at the next plausible SOT.
                pos = findSot(b, pos + 1, lsot) orelse break;
                continue;
            }
            const start = pos;
            const isot = be16(b, pos + 4);
            const psot = be32(b, pos + 6);
            pos += 2 + @as(usize, l);
            var end: usize = b.len;
            if (psot != 0) {
                if (psot < 4 + @as(u32, l)) {
                    pos = findSot(b, start + 1, lsot) orelse break;
                    continue;
                }
                end = @min(b.len, start + @as(usize, psot));
            }
            var header: ?*TileHeader = null;
            if (isot < d.tiles.len) {
                header = d.tiles[isot] orelse blk: {
                    const h = try d.arena.create(TileHeader);
                    h.* = .{};
                    d.tiles[isot] = h;
                    break :blk h;
                };
            }
            var sod = false;
            while (pos + 2 <= end) {
                if (b[pos] == 0xFF and b[pos + 1] == 0x93) {
                    pos += 2;
                    sod = true;
                    break;
                }
                var p = pos;
                const seg = segment(b[0..end], &p) orelse break;
                pos = p;
                if (header) |h| {
                    if (seg.marker == 0x61) {
                        if (seg.body.len >= 1) try h.ppt.append(d.arena, seg.body[1..]);
                    } else d.marker(&h.params, seg) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {},
                    };
                }
            }
            var data_end = end;
            if (psot == 0 and data_end >= pos + 2 and b[data_end - 2] == 0xFF and b[data_end - 1] == 0xD9) data_end -= 2;
            const ppm = d.nextPpmRecord();
            if (sod and header != null) {
                try header.?.parts.append(d.arena, .{ .data = b[pos..data_end], .ppm = ppm });
            }
            pos = end;
        }
    }

    fn nextPpmRecord(d: *Decoder) ?[]const u8 {
        if (!d.have_ppm) return null;
        const p = d.ppm.items;
        if (p.len - d.ppm_pos < 4) return &.{};
        const n = be32(p, d.ppm_pos);
        const start = d.ppm_pos + 4;
        const end = start + @min(n, p.len - start);
        d.ppm_pos = end;
        return p[start..end];
    }

    fn styleFor(d: *const Decoder, t: ?*const TileHeader, c: usize) ?*const Style {
        if (t) |h| {
            if (h.params.coc.len > c) if (h.params.coc[c]) |s| return s;
            if (h.params.cod) |cod| return &cod.style;
        }
        return d.mainStyle(c);
    }

    fn mainStyle(d: *const Decoder, c: usize) ?*const Style {
        if (d.main.coc.len > c) if (d.main.coc[c]) |s| return s;
        if (d.main.cod) |cod| return &cod.style;
        return null;
    }

    fn findDfs(d: *const Decoder, index: u16) ?*const Dfs {
        var i = d.main.dfs.items.len;
        while (i > 0) {
            i -= 1;
            if (d.main.dfs.items[i].index == index) return &d.main.dfs.items[i];
        }
        return null;
    }

    /// Levels of main-header styles that name a DFS marker segment: the
    /// COD's when it has them (as OpenJPH reads COCs), else the DFS's
    /// length.
    fn resolveMain(d: *Decoder) void {
        var cod_levels: ?u8 = null;
        if (d.main.cod) |c| {
            if (c.style.decomp != 0) {
                const f = d.findDfs(c.style.decomp);
                c.style.setLevels(if (f) |x| @intCast(@min(x.d.len, 32)) else 0);
            } else cod_levels = c.style.levels;
        }
        for (d.main.coc) |cc| {
            const st = cc orelse continue;
            if (st.decomp == 0) continue;
            const f = d.findDfs(st.decomp);
            st.setLevels(cod_levels orelse if (f) |x| @intCast(@min(x.d.len, 32)) else 0);
        }
    }

    const Decomp = struct { style: *const Style, spec: DecompSpec, kernel: *const Kernel };

    /// The style, decomposition (DFS and ADS, F.2.5) and wavelet kernel of
    /// a tile-component. ADS styles take NL and the DFS from the main
    /// header's style for the component.
    fn decompFor(d: *const Decoder, a: Allocator, t: ?*const TileHeader, c: usize) Allocator.Error!?Decomp {
        const style = d.styleFor(t, c) orelse return null;
        const ms = d.mainStyle(c) orelse style;
        var st = style;
        var spec: DecompSpec = .{ .levels = style.levels };
        if (ms.decomp != 0) if (d.findDfs(ms.decomp)) |f| {
            spec.dfs = f.d;
        };
        if (style != ms and style.decomp != 0) {
            spec.levels = ms.levels;
            const ads = (if (t) |h| findAds(&h.params, style.decomp) else null) orelse findAds(&d.main, style.decomp);
            if (ads) |x| {
                spec.theta = x.theta;
                spec.ds = x.ds;
            }
            if (style.levels != ms.levels) {
                const copy = try a.create(Style);
                copy.* = style.*;
                copy.setLevels(ms.levels);
                st = copy;
            }
        }
        const kernel = d.kernelFor(t, st.kernel) orelse return null;
        return .{ .style = st, .spec = spec, .kernel = kernel };
    }

    fn kernelFor(d: *const Decoder, t: ?*const TileHeader, index: u8) ?*const Kernel {
        return switch (index) {
            0 => &kernel_97,
            1 => &kernel_53,
            else => (if (t) |h| h.params.kernel(index) else null) orelse d.main.kernel(index),
        };
    }

    fn quantFor(d: *const Decoder, t: ?*const TileHeader, c: usize) ?*const Quant {
        if (t) |h| {
            if (h.params.qcc.len > c) if (h.params.qcc[c]) |q| return q;
            if (h.params.qcd) |q| return q;
        }
        if (d.main.qcc.len > c) if (d.main.qcc[c]) |q| return q;
        return d.main.qcd;
    }

    fn roiFor(d: *const Decoder, t: ?*const TileHeader, c: usize) u8 {
        if (t) |h| if (h.params.rgn.len > c) if (h.params.rgn[c]) |s| return s;
        if (d.main.rgn.len > c) if (d.main.rgn[c]) |s| return s;
        return 0;
    }

    /// Arbitrary regions of interest of a component: the tile's, or else
    /// the main header's.
    fn roisFor(d: *const Decoder, a: Allocator, t: ?*const TileHeader, c: usize) Allocator.Error![]const Roi {
        var list: std.ArrayList(Roi) = .empty;
        if (t) |h| for (h.params.rois.items) |r| {
            if (r.comp == c or r.comp == 65535) try list.append(a, r);
        };
        if (list.items.len == 0) for (d.main.rois.items) |r| {
            if (r.comp == c or r.comp == 65535) try list.append(a, r);
        };
        return list.items;
    }

    /// The VMS marker segment for a component, in the order of A.3.2.
    fn vmsFor(d: *const Decoder, t: ?*const TileHeader, c: usize) ?Vms {
        const lists = [2][]const Vms{ if (t) |h| h.params.vms.items else &.{}, d.main.vms.items };
        for (lists) |l| {
            for (l) |v| if (v.comp == c) return v;
            for (l) |v| if (v.comp == 65535) return v;
        }
        return null;
    }

    /// The non-linearity for an output component, in the order of A.3.10.
    fn nltFor(d: *const Decoder, t: ?*const TileHeader, n: usize) ?*const Nlt {
        const lists = [2][]const Nlt{ if (t) |h| h.params.nlt.items else &.{}, d.main.nlt.items };
        for (lists) |l| {
            for (l) |*v| if (v.comp == n) return if (v.typ == 0) null else v;
            for (l) |*v| if (v.comp == 65535) return if (v.typ == 0) null else v;
        }
        return null;
    }

    /// Decoded size of the image at `reduce` levels down.
    fn reducedSize(d: *const Decoder, reduce: u32) [2]u64 {
        const s = d.siz;
        return .{ ceilShr(s.x1, reduce) - ceilShr(s.x0, reduce), ceilShr(s.y1, reduce) - ceilShr(s.y0, reduce) };
    }

    fn compSize(d: *const Decoder, dx: u8, dy: u8, reduce: u32) [2]u64 {
        const s = d.siz;
        return .{
            ceilShr(ceilDiv(s.x1, dx), reduce) - ceilShr(ceilDiv(s.x0, dx), reduce),
            ceilShr(ceilDiv(s.y1, dy), reduce) - ceilShr(ceilDiv(s.y0, dy), reduce),
        };
    }

    /// Whether the image and every component have samples at `reduce`
    /// levels down (and every level above).
    fn usable(d: *const Decoder, reduce: u32) bool {
        var r: u32 = 0;
        while (r <= reduce) : (r += 1) {
            const sz = d.reducedSize(r);
            if (sz[0] == 0 or sz[1] == 0) return false;
            for (d.siz.comps) |c| {
                const cs = d.compSize(c.dx, c.dy, r);
                if (cs[0] == 0 or cs[1] == 0) return false;
            }
            for (d.outs) |o| {
                const cs = d.compSize(o.dx, o.dy, r);
                if (cs[0] == 0 or cs[1] == 0) return false;
            }
        }
        return true;
    }

    /// Samples of the codestream components and the output planes.
    fn samples(d: *const Decoder, reduce: u32) u64 {
        var n: u64 = 0;
        for (d.siz.comps) |c| {
            const sz = d.compSize(c.dx, c.dy, reduce);
            n +|= sz[0] *| sz[1];
        }
        if (d.main.cbd != null) for (d.outs) |o| {
            const sz = d.compSize(o.dx, o.dy, reduce);
            n +|= sz[0] *| sz[1];
        };
        return n;
    }

    /// The output components: the codestream's, or with a CBD marker
    /// segment the ones it lists, sampled like the codestream components
    /// the main header's MCO stages make them from (J.2).
    fn setOutputs(d: *Decoder) Error!void {
        const a = d.arena;
        const comps = d.siz.comps;
        const cbd = d.main.cbd;
        const n = if (cbd) |c| c.len else comps.len;
        d.outs = try a.alloc(Out, n);
        var geo = try a.alloc([2]u8, comps.len);
        for (geo, comps) |*g, c| g.* = .{ c.dx, c.dy };
        if (cbd != null) if (d.main.mco) |stages| for (stages) |idx| {
            const colls = (d.main.collections(a, idx) catch continue) orelse continue;
            var m: usize = 0;
            for (colls) |cl| for (cl.outputs) |o| {
                m = @max(m, @as(usize, o) + 1);
            };
            const next = try a.alloc([2]u8, m);
            @memset(next, geo[0]);
            for (colls) |cl| {
                const g = if (cl.inputs[0] < geo.len) geo[cl.inputs[0]] else geo[0];
                for (cl.outputs) |o| next[o] = g;
            }
            if (m > 0) geo = next;
        };
        for (d.outs, 0..) |*o, i| {
            const g = geo[@min(i, geo.len - 1)];
            const before: Depth = if (cbd) |c| c[i] else .{ .prec = comps[i].prec, .signed = comps[i].signed };
            o.* = .{ .dx = g[0], .dy = g[1], .before = before, .depth = before };
            if (d.nltFor(null, i)) |nl| {
                o.depth = nl.out;
                d.nlt = true;
            }
        }
        if (d.main.nlt.items.len > 0) d.nlt = true;
    }

    /// Picks the resolution and allocates the output planes.
    fn setup(d: *Decoder) Error!void {
        d.resolveMain();
        if (d.main.cod) |c| if (c.style.sso & 0x4000 != 0) {
            d.tsso = .{ .h = @intCast(c.style.sso >> 12 & 1), .v = @intCast(c.style.sso >> 13 & 1) };
        };
        try d.setOutputs();
        // Every tile-component must have the levels to drop, made by
        // splits in both directions.
        // (At most 31: Image.reduced is a u5.)
        var min_levels: u32 = 31;
        var checks: u32 = 0;
        for (0..d.siz.comps.len) |c| {
            if (try d.decompFor(d.arena, null, c)) |x| min_levels = @min(min_levels, hvLevels(x.spec));
        }
        tiles: for (d.tiles) |t| {
            const h = t orelse continue;
            if (h.parts.items.len == 0) continue;
            if (h.params.cod == null and h.params.coc.len == 0) continue;
            for (0..d.siz.comps.len) |c| {
                checks += 1;
                if (checks > 1 << 20) break :tiles;
                if (try d.decompFor(d.arena, h, c)) |x| min_levels = @min(min_levels, hvLevels(x.spec));
            }
        }
        // Components can have no samples at all, and lower resolutions
        // can lose the last row or column.
        while (min_levels > 0 and !d.usable(min_levels)) min_levels -= 1;
        if (!d.usable(0)) return error.InvalidJpx;
        var reduce: u32 = 0;
        if (d.opts.reduce_to) |want| {
            while (reduce < min_levels) {
                const sz = d.reducedSize(reduce + 1);
                if (sz[0] < want[0] or sz[1] < want[1]) break;
                reduce += 1;
            }
        }
        while (true) {
            const sz = d.reducedSize(reduce);
            if (d.samples(reduce) <= d.opts.max_samples and sz[0] * sz[1] <= d.opts.max_pixels) break;
            if (reduce >= min_levels) return error.ImageTooLarge;
            reduce += 1;
        }
        d.reduce = @intCast(reduce);
        const n = d.outs.len;
        d.planes = try d.gpa.alloc([]u16, n);
        @memset(d.planes, &.{});
        d.plane_w = try d.arena.alloc(u32, n);
        d.plane_h = try d.arena.alloc(u32, n);
        for (d.outs, 0..) |o, i| {
            const sz = d.compSize(o.dx, o.dy, reduce);
            d.plane_w[i] = @intCast(sz[0]);
            d.plane_h[i] = @intCast(sz[1]);
            d.planes[i] = try d.gpa.alloc(u16, sz[0] * sz[1]);
            // What a tile without data decodes to.
            @memset(d.planes[i], @as(u16, 1) << @intCast(@min(o.depth.prec, 16) - 1));
        }
    }

    fn decodeTiles(d: *Decoder) Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena_state.deinit();
        for (d.tiles, 0..) |t, i| {
            const h = t orelse continue;
            if (h.parts.items.len == 0) continue;
            if (d.work > d.budget) break;
            _ = arena_state.reset(.{ .retain_with_limit = 16 << 20 });
            decodeTile(d, arena_state.allocator(), @intCast(i), h) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Skip => {},
            };
        }
    }
};

/// Offset of the next "FF 90 00 0A" (or Lsot `l`) after `from`.
fn findSot(b: []const u8, from: usize, l: u16) ?usize {
    var p = from;
    while (p + 4 <= b.len) : (p += 1) {
        p = std.mem.indexOfScalarPos(u8, b, p, 0xFF) orelse return null;
        if (p + 4 <= b.len and b[p + 1] == 0x90 and b[p + 2] == 0 and (b[p + 3] == 10 or b[p + 3] == l)) return p;
    }
    return null;
}

// Tiles

const TileComp = struct {
    /// Tile-component bounds (full resolution).
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    comp: Comp,
    style: *const Style,
    quant: *const Quant,
    roi: u8,
    nres: u32,
    /// Resolutions decoded; the packets of the others are only parsed.
    dres: u32,
    res: []Res,
    kernel: *const Kernel,
    /// n_b of the lowest resolution's sub-band, times two.
    nb2_ll: u16 = 0,
    /// Arbitrary regions of interest (Part 2 Annex L) of the component,
    /// and per coefficient of the full-resolution sub-band layout (w0
    /// wide) the largest scaling value of the regions that need it.
    rois: []const Roi = &.{},
    roimap: []const u8 = &.{},
    roimax: u8 = 0,
    w0: u32 = 0,
    vms: ?Vms = null,
    /// Coefficients at resolution dres - 1, w × h in the sub-band layout
    /// before the inverse transform and in image order after it: i32 or
    /// f32 bit patterns for Part 1's kernels, and in `wide` i64 or f64 bit
    /// patterns (deep components, other kernels, SSO).
    w: u32 = 0,
    h: u32 = 0,
    wide: bool = false,
    coefs: []i32 = &.{},
    coefs64: []i64 = &.{},
};

const Res = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    /// Precinct size exponents.
    ppx: u5,
    ppy: u5,
    /// pw × ph precincts, the first one at (pgx, pgy) in precinct units
    /// counted from the anchor (zx, zy).
    pw: u32,
    ph: u32,
    pgx: i64,
    pgy: i64,
    /// Horizontal and vertical decomposition levels below the
    /// tile-component (F-1).
    hd: u8,
    vd: u8,
    /// Sub-bands in packet order (F.2.4).
    bands: []Band,
    prec: []PrecSlot,
    /// Inverse transform steps that make this resolution, in order.
    ops: []const SynthOp = &.{},
};

/// Quantisation of a sub-band, or of its part in a precinct (QPD, QPC).
const BandQuant = struct {
    /// Magnitude bit-planes Mb (without the ROI shift).
    mb: u8 = 0,
    /// Quantisation step (irreversible kernels).
    step: f32 = 1,
    /// Deadzone adjustment nz_b (Part 2 C-1).
    nz: f32 = 0,
    tcq: bool = false,
};

const Band = struct {
    /// Zero coding context table (Table D.1, F.1): 0 LL, 1 HL, 2 LH, 3 HH.
    orient: u2,
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    /// Where the sub-band starts in TileComp.coefs.
    xoff: u32,
    yoff: u32,
    /// Precinct and code-block size exponents in this sub-band.
    pcx: u5,
    pcy: u5,
    cbw: u5,
    cbh: u5,
    /// log2 of the sub-band gain and twice its decomposition level n_b
    /// (F.2.4), and its index in the quantisation values.
    gain: u8,
    nb2: u16,
    qi: u16,
    quant: BandQuant,
    px: Path,
    py: Path,
};

const PrecSlot = struct {
    p: ?*Precinct = null,
    /// Layer of the precinct's next packet.
    next_layer: u16 = 0,
};

const Precinct = struct {
    bands: []PrecBand,
};

const PrecBand = struct {
    /// Code-blocks nx × ny, the first one at (cx0, cy0) in code-block units
    /// counted from the anchor.
    cx0: i64 = 0,
    cy0: i64 = 0,
    nx: u32 = 0,
    ny: u32 = 0,
    /// The precinct's part of the sub-band.
    x0: u32 = 0,
    y0: u32 = 0,
    x1: u32 = 0,
    y1: u32 = 0,
    incl: TagTree = .{},
    zbp: TagTree = .{},
    blocks: []Block = &.{},
    quant: BandQuant = .{},
};

fn findPq(p: *const Params, c: usize, r: u32, prec: usize, component: bool) ?*const Quant {
    for (p.pq.items) |e| {
        if ((e.comp != null) != component) continue;
        if (component and e.comp.? != c) continue;
        if (e.res == r and e.prec == prec) return e.quant;
    }
    return null;
}

/// Mb, the step size and the deadzone of a sub-band (E.1, Part 2 C.1 and
/// F.2.4): derived exponents follow the sub-band's decomposition level n_b,
/// which can be a half with DFS and ADS.
fn bandQuant(q: *const Quant, band: *const Band, prec: u8, nb2_ll: u16) BandQuant {
    var bq: BandQuant = .{ .tcq = q.tcq() };
    if (q.exp.len == 0) return bq;
    var e2: i32 = undefined;
    var mant: u16 = 0;
    if (q.derived()) {
        e2 = 2 * @as(i32, q.exp[0]) - nb2_ll + band.nb2;
        if (q.mant.len > 0) mant = q.mant[0];
    } else {
        const i = @min(band.qi, q.exp.len - 1);
        e2 = 2 * @as(i32, q.exp[i]);
        if (q.mant.len > i) mant = q.mant[i];
    }
    e2 = @max(e2, 0);
    bq.mb = @intCast(std.math.clamp(@as(i32, q.guard) + @divFloor(e2, 2) - 1, 0, 60));
    const rb2 = 2 * (@as(i32, prec) + band.gain);
    var step = std.math.ldexp(1.0 + @as(f32, @floatFromInt(mant)) / 2048.0, @divFloor(rb2 - e2, 2));
    if (@mod(rb2 - e2, 2) != 0) step *= std.math.sqrt2;
    bq.step = step;
    if (q.nz.len > 0) bq.nz = @as(f32, @floatFromInt(q.nz[@min(band.qi, q.nz.len - 1)])) / 32768.0;
    return bq;
}

// Part 2 decompositions (Annex F)

/// Decomposition levels from the top that split both ways: the levels a
/// reduced decode can drop.
fn hvLevels(spec: DecompSpec) u32 {
    var lev: u32 = 1;
    while (lev <= spec.levels) : (lev += 1) {
        if (spec.dfs.len > 0) {
            const v = spec.dfs[@min(lev - 1, spec.dfs.len - 1)];
            if (v != 1 and v != 0) return lev - 1;
        }
    }
    return spec.levels;
}

fn findAds(p: *const Params, index: u8) ?*const Ads {
    var i = p.ads.items.len;
    while (i > 0) {
        i -= 1;
        if (p.ads.items[i].index == index) return &p.ads.items[i];
    }
    return null;
}

/// The halvings that take resolution coordinates to a sub-band's (B-15).
const Path = struct {
    n: u3 = 0,
    bits: u8 = 0,

    fn add(p: Path, high: bool) Path {
        if (p.n == 7) return p;
        return .{ .n = p.n + 1, .bits = p.bits | @as(u8, @intFromBool(high)) << p.n };
    }

    fn map(p: Path, v: i64) i64 {
        var x = v;
        for (0..p.n) |i| x = (x - (p.bits >> @intCast(i) & 1) + 1) >> 1;
        return x;
    }
};

const Split = enum(u2) { none, hv, h, v };

/// A step of the inverse transform (F.3): the w × h region at (x, y)
/// holds its low-pass part (sn_x columns, sn_y rows) before the high-pass
/// part and is put together horizontally, vertically or both.
const SynthOp = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    sn_x: u32,
    sn_y: u32,
    cas_x: u1,
    cas_y: u1,
    /// The region's first sample in tile-component coordinates.
    ax: u32,
    ay: u32,
    split: Split,
    /// Decomposition level: 1 makes the full resolution.
    lev: u8,
};

/// The decomposition of a tile-component: NL with the DFS and ADS strings
/// (F.2.5).
const DecompSpec = struct {
    levels: u8,
    dfs: []const u2 = &.{},
    theta: []const u2 = &.{},
    ds: []const u2 = &.{},
};

/// Builds the sub-band tree of F.2.5 one decomposition level at a time.
const Decomposer = struct {
    a: Allocator,
    spec: DecompSpec,
    is: usize = 0,
    nodes: std.ArrayList(TNode) = .empty,

    const TNode = struct {
        x0: u32,
        y0: u32,
        x1: u32,
        y1: u32,
        ox: u32,
        oy: u32,
        split: Split = .none,
        first: u32 = 0,
        orient: u2,
        dx: u8,
        dy: u8,
        gain: u8,
        nb2: u16,
        /// Halvings since the resolution (low 0, high 1, first in bit 0).
        px: Path = .{},
        py: Path = .{},
    };

    fn count(how: Split) usize {
        return switch (how) {
            .none => 0,
            .hv => 4,
            .h, .v => 2,
        };
    }

    fn splitOf(v: u2) Split {
        return switch (v) {
            0 => .none,
            1 => .hv,
            2 => .h,
            3 => .v,
        };
    }

    /// Adds the children of node `i` (F.1.4, Table F.2).
    fn split(dc: *Decomposer, i: u32, how: Split, prime: bool) Allocator.Error!void {
        const n = dc.nodes.items[i];
        const lx0 = (n.x0 + 1) >> 1;
        const lx1 = (n.x1 + 1) >> 1;
        const ly0 = (n.y0 + 1) >> 1;
        const ly1 = (n.y1 + 1) >> 1;
        const wl = lx1 - lx0;
        const hl = ly1 - ly0;
        const first: u32 = @intCast(dc.nodes.items.len);
        dc.nodes.items[i].split = how;
        dc.nodes.items[i].first = first;
        const k = count(how);
        for (0..k) |j| {
            const hh = switch (how) {
                .hv => j & 1 != 0,
                .h => j == 1,
                else => false,
            };
            const vh = switch (how) {
                .hv => j >= 2,
                .v => j == 1,
                else => false,
            };
            const hor = how != .v;
            const ver = how != .h;
            const bx: Path = if (prime) .{} else n.px;
            const by: Path = if (prime) .{} else n.py;
            var c: TNode = .{
                .x0 = if (!hor) n.x0 else if (hh) n.x0 >> 1 else lx0,
                .x1 = if (!hor) n.x1 else if (hh) n.x1 >> 1 else lx1,
                .y0 = if (!ver) n.y0 else if (vh) n.y0 >> 1 else ly0,
                .y1 = if (!ver) n.y1 else if (vh) n.y1 >> 1 else ly1,
                .ox = n.ox + if (hh) wl else 0,
                .oy = n.oy + if (vh) hl else 0,
                .orient = n.orient,
                .dx = n.dx + @intFromBool(hor),
                .dy = n.dy + @intFromBool(ver),
                .gain = n.gain + @as(u8, @intCast((j + 1) / 2)),
                .nb2 = n.nb2 + @as(u16, if (how == .hv) 2 else 1),
                .px = if (hor) bx.add(hh) else bx,
                .py = if (ver) by.add(vh) else by,
            };
            // The primary orientation is the first sub-level's (F.1.6).
            if (prime) c.orient = if (hh and vh) 3 else if (hh) 1 else if (vh) 2 else 0;
            try dc.nodes.append(dc.a, c);
        }
    }

    /// LEV_S below the resolution node: `cnt` sub-levels so far.
    fn sub(dc: *Decomposer, i: u32, cnt: u8, max: u8) Allocator.Error!void {
        if (cnt >= max) return;
        var how: Split = .hv;
        if (dc.spec.ds.len > 0) {
            if (dc.is >= dc.spec.ds.len) return;
            how = splitOf(dc.spec.ds[dc.is]);
            dc.is += 1;
        }
        if (how == .none) return;
        try dc.split(i, how, false);
        // Children are visited last to first (F.13).
        const first = dc.nodes.items[i].first;
        var j = count(how);
        while (j > 0) {
            j -= 1;
            try dc.sub(first + @as(u32, @intCast(j)), cnt + 1, max);
        }
    }

    fn theta(dc: *const Decomposer, lev: usize) u8 {
        const t = dc.spec.theta;
        if (t.len == 0) return 1;
        const v = t[@min(lev - 1, t.len - 1)];
        return if (v == 0) 1 else v;
    }

    fn resolutionSplit(dc: *const Decomposer, lev: usize) Split {
        const r = dc.spec.dfs;
        if (r.len == 0) return .hv;
        const v = r[@min(lev - 1, r.len - 1)];
        return if (v == 0) .hv else splitOf(v);
    }
};

const no_chunk = std.math.maxInt(u32);

const Block = struct {
    /// Chunks of data, linked through Chunk.next.
    first: u32 = no_chunk,
    last: u32 = no_chunk,
    /// Coded bit-planes (with the ROI shift).
    numbps: u8 = 0,
    lblock: u8 = 3,
    passes: u16 = 0,
    included: bool = false,
    /// Block coder, for tile-components with HT code-blocks: unknown until
    /// the first codeword segment that is not empty (Part 15, A.4).
    coder: Coder = .part1,
    /// HT placeholder passes / 3 (Part 15, B.1).
    p0: u8 = 0,
    /// Arbitrary ROI (Part 2 L.1): the extra magnitude bit-planes
    /// s_max - s_min, and s_min.
    sblock: u8 = 0,
    smin: u8 = 0,
};

const Coder = enum(u8) { part1, ht, unknown };

/// Data of some coding passes of a code-block, from one packet: a whole
/// codeword segment or part of one.
const Chunk = struct {
    start: u32,
    len: u32,
    passes: u8,
    next: u32 = no_chunk,
};

/// Tag tree (B.10.2), nodes level by level from the leaves.
const TagTree = struct {
    value: []u32 = &.{},
    low: []u32 = &.{},
    w: [34]u32 = undefined,
    off: [34]u32 = undefined,
    levels: u32 = 0,

    const unknown = std.math.maxInt(u32);

    fn init(a: Allocator, w: u32, h: u32) Allocator.Error!TagTree {
        var t: TagTree = .{};
        var n: usize = 0;
        var lw = w;
        var lh = h;
        while (true) {
            t.w[t.levels] = lw;
            t.off[t.levels] = @intCast(n);
            n += @as(usize, lw) * lh;
            t.levels += 1;
            if (lw <= 1 and lh <= 1) break;
            lw = (lw + 1) / 2;
            lh = (lh + 1) / 2;
        }
        t.value = try a.alloc(u32, n);
        @memset(t.value, unknown);
        t.low = try a.alloc(u32, n);
        @memset(t.low, 0);
        return t;
    }

    /// Whether leaf (x, y) has a value below `threshold`, reading bits as
    /// needed.
    fn decode(t: *TagTree, br: *Bits, x: u32, y: u32, threshold: u32) bool {
        var low: u32 = 0;
        var k = t.levels;
        var idx: usize = 0;
        while (k > 0) {
            k -= 1;
            const sh: u5 = @intCast(k);
            idx = t.off[k] + @as(usize, y >> sh) * t.w[k] + (x >> sh);
            if (low > t.low[idx]) t.low[idx] = low else low = t.low[idx];
            while (low < threshold and low < t.value[idx]) {
                if (br.bit() != 0) t.value[idx] = low else low += 1;
            }
            t.low[idx] = low;
        }
        return t.value[idx] < threshold;
    }
};

/// Packet header bits (B.10.1): after an FF byte only 7 bits are used.
const Bits = struct {
    data: []const u8,
    pos: usize,
    byte: u32 = 0,
    ct: u4 = 0,
    overrun: bool = false,

    fn bit(b: *Bits) u32 {
        if (b.ct == 0) {
            const stuffed = b.byte == 0xFF;
            if (b.pos < b.data.len) {
                b.byte = b.data[b.pos];
                b.pos += 1;
            } else {
                b.byte = 0;
                b.overrun = true;
            }
            b.ct = if (stuffed) 7 else 8;
        }
        b.ct -= 1;
        return (b.byte >> b.ct) & 1;
    }

    fn bits(b: *Bits, n: u32) u32 {
        var v: u32 = 0;
        for (0..n) |_| v = v << 1 | b.bit();
        return v;
    }

    /// Ends a header: the rest of the byte is padding, and a final FF is
    /// followed by one more byte.
    fn finish(b: *Bits) void {
        if (b.byte == 0xFF) {
            if (b.pos < b.data.len) b.pos += 1 else b.overrun = true;
        }
        b.byte = 0;
        b.ct = 0;
    }
};

/// Number of coding passes (Table B.4).
fn numPasses(br: *Bits) u32 {
    if (br.bit() == 0) return 1;
    if (br.bit() == 0) return 2;
    var v = br.bits(2);
    if (v != 3) return 3 + v;
    v = br.bits(5);
    if (v != 31) return 6 + v;
    return 37 + br.bits(7);
}

/// Passes left in the codeword segment that pass `k` belongs to, for a
/// code-block style: every pass is terminated with style_termall; with
/// style_bypass the first `bypass` passes (Style.bypass) form one segment
/// and then each pair of raw passes and each cleanup pass are segments of
/// their own.
fn segmentPasses(cblk: u8, bypass: u8, k: u32) u32 {
    if (cblk & style_termall != 0) return 1;
    if (cblk & style_bypass != 0) {
        if (k < bypass) return bypass - k;
        return if ((k - bypass) % 3 == 0) 2 else 1;
    }
    return std.math.maxInt(u32);
}

const Stream = struct {
    data: []const u8,
    pos: usize = 0,
};

const Pending = struct { blk: *Block, len: u32, passes: u8 };

const Stop = error{Stop} || Allocator.Error;

const Tile = struct {
    d: *Decoder,
    a: Allocator,
    th: *const TileHeader,
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    cod: *const Cod,
    comps: []TileComp,
    pocs: []const Poc,
    /// Packet data of all tile-parts, and the packed packet headers (PPM or
    /// PPT) when there are any.
    body: Stream,
    hdr: Stream,
    packed_headers: bool,
    /// These two grow a piece at a time, so they are not in the arena.
    chunks: std.ArrayList(Chunk) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    blocks: usize = 0,

    fn initComp(t: *Tile, tc: *TileComp, c: usize, style: *const Style, quant: *const Quant, roi: u8, spec: DecompSpec, kernel: *const Kernel, nprec: *u64) (Allocator.Error || error{Skip})!void {
        const comp = t.d.siz.comps[c];
        const levels: u32 = spec.levels;
        tc.* = .{
            .x0 = @intCast(ceilDiv(t.x0, comp.dx)),
            .y0 = @intCast(ceilDiv(t.y0, comp.dy)),
            .x1 = @intCast(ceilDiv(t.x1, comp.dx)),
            .y1 = @intCast(ceilDiv(t.y1, comp.dy)),
            .comp = comp,
            .style = style,
            .quant = quant,
            .roi = roi,
            .nres = levels + 1,
            .dres = levels + 1 - t.d.reduce,
            .res = try t.a.alloc(Res, levels + 1),
            .kernel = kernel,
        };

        // The sub-band tree, level by level (F.2.5).
        var dc: Decomposer = .{ .a = t.a, .spec = spec };
        try dc.nodes.append(t.a, .{ .x0 = tc.x0, .y0 = tc.y0, .x1 = tc.x1, .y1 = tc.y1, .ox = 0, .oy = 0, .orient = 0, .dx = 0, .dy = 0, .gain = 0, .nb2 = 0 });
        const rnodes = try t.a.alloc(u32, levels + 1);
        var rnode: u32 = 0;
        for (1..levels + 1) |lev| {
            rnodes[levels + 1 - lev] = rnode;
            const ilast = dc.is;
            const how = dc.resolutionSplit(lev);
            try dc.split(rnode, how, true);
            const first = dc.nodes.items[rnode].first;
            const th = dc.theta(lev);
            var j = Decomposer.count(how);
            while (j > 1) {
                j -= 1;
                try dc.sub(first + @as(u32, @intCast(j)), 1, th);
            }
            if (dc.spec.ds.len > 0 and dc.is >= dc.spec.ds.len) dc.is = ilast;
            rnode = first;
            if (dc.nodes.items.len > 1 << 16) return error.Skip;
        }
        rnodes[0] = rnode;
        const nodes = dc.nodes.items;
        const nb2_ll = nodes[rnode].nb2;
        tc.nb2_ll = nb2_ll;

        var leaves: std.ArrayList(u32) = .empty;
        var inner: std.ArrayList(u32) = .empty;
        var qi: u16 = 0;
        for (tc.res, 0..) |*res, ri| {
            const r: u32 = @intCast(ri);
            const rn = nodes[rnodes[r]];
            const pp = style.precincts[r];
            res.* = .{
                .x0 = rn.x0,
                .y0 = rn.y0,
                .x1 = rn.x1,
                .y1 = rn.y1,
                .ppx = @intCast(pp & 15),
                .ppy = @intCast(pp >> 4),
                .pw = 0,
                .ph = 0,
                .pgx = 0,
                .pgy = 0,
                .hd = rn.dx,
                .vd = rn.dy,
                .bands = &.{},
                .prec = &.{},
            };
            if (res.x1 > res.x0 and res.y1 > res.y0) {
                const zx: i64 = style.zx;
                const zy: i64 = style.zy;
                const gx0 = @divFloor(@as(i64, res.x0) - zx, @as(i64, 1) << res.ppx);
                const gy0 = @divFloor(@as(i64, res.y0) - zy, @as(i64, 1) << res.ppy);
                const gx1 = -@divFloor(-(@as(i64, res.x1) - zx), @as(i64, 1) << res.ppx);
                const gy1 = -@divFloor(-(@as(i64, res.y1) - zy), @as(i64, 1) << res.ppy);
                res.pgx = gx0;
                res.pgy = gy0;
                res.pw = @intCast(gx1 - gx0);
                res.ph = @intCast(gy1 - gy0);
            }
            const n = @as(u64, res.pw) * res.ph;
            nprec.* += n;
            if (nprec.* > max_precincts) return error.Skip;
            t.d.work += n;
            res.prec = try t.a.alloc(PrecSlot, @intCast(n));
            @memset(res.prec, .{});

            // The sub-bands, and the steps of the inverse transform.
            leaves.clearRetainingCapacity();
            inner.clearRetainingCapacity();
            if (r == 0) {
                try leaves.append(t.a, rnodes[0]);
            } else {
                const parent = nodes[rnodes[r]];
                for (1..Decomposer.count(parent.split)) |j| try walk(t.a, nodes, parent.first + @as(u32, @intCast(j)), &leaves, &inner);
                try inner.append(t.a, rnodes[r]);
            }
            res.bands = try t.a.alloc(Band, leaves.items.len);
            for (res.bands, leaves.items) |*band, li| {
                const ln = nodes[li];
                const pcx: u5 = @intCast(@max(@as(i32, res.ppx) - (@as(i32, ln.dx) - rn.dx), 0));
                const pcy: u5 = @intCast(@max(@as(i32, res.ppy) - (@as(i32, ln.dy) - rn.dy), 0));
                band.* = .{
                    .orient = ln.orient,
                    .x0 = ln.x0,
                    .y0 = ln.y0,
                    .x1 = ln.x1,
                    .y1 = ln.y1,
                    .xoff = ln.ox,
                    .yoff = ln.oy,
                    .pcx = pcx,
                    .pcy = pcy,
                    .cbw = @intCast(@min(style.xcb, pcx)),
                    .cbh = @intCast(@min(style.ycb, pcy)),
                    .gain = ln.gain,
                    .nb2 = ln.nb2,
                    .qi = qi,
                    .quant = undefined,
                    // The lowest resolution is its own sub-band.
                    .px = if (r == 0) .{} else ln.px,
                    .py = if (r == 0) .{} else ln.py,
                };
                band.quant = bandQuant(quant, band, comp.prec, nb2_ll);
                qi +|= 1;
            }
            const ops = try t.a.alloc(SynthOp, inner.items.len);
            for (ops, inner.items) |*op, ii| {
                const in = nodes[ii];
                const hor = in.split != .v;
                const ver = in.split != .h;
                op.* = .{
                    .x = in.ox,
                    .y = in.oy,
                    .w = in.x1 - in.x0,
                    .h = in.y1 - in.y0,
                    .sn_x = if (hor) ((in.x1 + 1) >> 1) - ((in.x0 + 1) >> 1) else 0,
                    .sn_y = if (ver) ((in.y1 + 1) >> 1) - ((in.y0 + 1) >> 1) else 0,
                    .cas_x = @intCast(in.x0 & 1),
                    .cas_y = @intCast(in.y0 & 1),
                    .ax = in.x0,
                    .ay = in.y0,
                    .split = in.split,
                    .lev = @intCast(levels - r + 1),
                };
            }
            res.ops = ops;
        }
    }

    /// The leaves under node `i` in packet order (F.2.4) and the split
    /// nodes in the order the inverse transform needs them.
    fn walk(a: Allocator, nodes: []const Decomposer.TNode, i: u32, leaves: *std.ArrayList(u32), inner: *std.ArrayList(u32)) Allocator.Error!void {
        const n = nodes[i];
        if (n.split == .none) return leaves.append(a, i);
        for (0..Decomposer.count(n.split)) |j| try walk(a, nodes, n.first + @as(u32, @intCast(j)), leaves, inner);
        try inner.append(a, i);
    }

    /// Allocates a precinct's code-blocks and tag trees at its first packet.
    fn newPrecinct(t: *Tile, tc: *const TileComp, c: usize, res: *const Res, r: u32, pi: usize) Stop!*Precinct {
        const prec = try t.a.create(Precinct);
        prec.bands = try t.a.alloc(PrecBand, res.bands.len);
        const i: i64 = @intCast(pi % res.pw);
        const j: i64 = @intCast(pi / res.pw);
        const zx: i64 = tc.style.zx;
        const zy: i64 = tc.style.zy;
        const pq = t.precQuant(c, r, pi);
        for (res.bands, prec.bands) |*band, *pb| {
            pb.* = .{ .quant = if (pq) |q| bandQuant(q, band, tc.comp.prec, tc.nb2_ll) else band.quant };
            // The precinct's part of the sub-band (B.6, I.2.1), and the
            // code-blocks, anchored at (zx, zy) too, that meet it.
            const px0 = band.px.map(@max(@as(i64, res.x0), zx + (res.pgx + i) * (@as(i64, 1) << res.ppx)));
            const px1 = band.px.map(@min(@as(i64, res.x1), zx + (res.pgx + i + 1) * (@as(i64, 1) << res.ppx)));
            const py0 = band.py.map(@max(@as(i64, res.y0), zy + (res.pgy + j) * (@as(i64, 1) << res.ppy)));
            const py1 = band.py.map(@min(@as(i64, res.y1), zy + (res.pgy + j + 1) * (@as(i64, 1) << res.ppy)));
            if (px0 >= px1 or py0 >= py1) continue;
            pb.x0 = @intCast(px0);
            pb.y0 = @intCast(py0);
            pb.x1 = @intCast(px1);
            pb.y1 = @intCast(py1);
            const cw = @as(i64, 1) << band.cbw;
            const ch = @as(i64, 1) << band.cbh;
            pb.cx0 = @divFloor(px0 - zx, cw);
            pb.cy0 = @divFloor(py0 - zy, ch);
            pb.nx = @intCast(-@divFloor(zx - px1, cw) - pb.cx0);
            pb.ny = @intCast(-@divFloor(zy - py1, ch) - pb.cy0);
            const n = @as(usize, pb.nx) * pb.ny;
            t.d.work += n;
            t.blocks += n;
            if (t.blocks > max_blocks) return error.Stop;
            pb.incl = try .init(t.a, pb.nx, pb.ny);
            pb.zbp = try .init(t.a, pb.nx, pb.ny);
            pb.blocks = try t.a.alloc(Block, n);
            @memset(pb.blocks, .{});
            if (tc.roimap.len > 0) roiShifts(tc, band, pb);
        }
        return prec;
    }

    /// QPC or QPD quantisation for a precinct, in the order of A.3.11.
    fn precQuant(t: *const Tile, c: usize, r: u32, p: usize) ?*const Quant {
        const d = t.d;
        const tp = &t.th.params;
        if (findPq(tp, c, r, p, true) orelse findPq(tp, c, r, p, false)) |q| return q;
        const from_tile = tp.qcd != null or (tp.qcc.len > c and tp.qcc[c] != null);
        if (from_tile) return null;
        return findPq(&d.main, c, r, p, true) orelse findPq(&d.main, c, r, p, false);
    }

    fn readPackets(t: *Tile) Allocator.Error!void {
        t.iterate() catch |err| switch (err) {
            error.Stop => {},
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    /// Runs the progression (B.12): the POC entries in order, or the
    /// COD's order over everything.
    fn iterate(t: *Tile) Stop!void {
        var single: [1]Poc = undefined;
        var progs = t.pocs;
        if (progs.len == 0) {
            single[0] = .{ .rs = 0, .cs = 0, .lye = t.cod.layers, .re = 33, .ce = @intCast(t.comps.len), .order = t.cod.order };
            progs = &single;
        }
        // Resolution and component pairs that have precincts, resolution
        // first: the layer loops visit only these, so components and
        // resolutions without precincts (subsampled away, or beyond the
        // decomposition levels) cost nothing per layer.
        const gpa = t.d.gpa;
        var pairs: std.ArrayList(Pair) = .empty;
        defer pairs.deinit(gpa);
        for (progs) |pg| {
            const lye = @min(pg.lye, t.cod.layers);
            const ce = @min(pg.ce, t.comps.len);
            const re = @min(pg.re, 33);
            if (pg.cs >= ce or pg.rs >= re or lye == 0) continue;
            t.d.work += @as(u64, re - pg.rs) * (ce - pg.cs);
            if (t.d.work > t.d.budget) return error.Stop;
            if (pg.order > 1) {
                try t.byPosition(pg, lye, ce, re);
                continue;
            }
            pairs.clearRetainingCapacity();
            for (pg.rs..re) |r| for (pg.cs..ce) |c| {
                const tc = &t.comps[c];
                if (r < tc.nres and tc.res[r].prec.len > 0) try pairs.append(gpa, .{ .r = @intCast(r), .c = @intCast(c) });
            };
            if (pg.order == 0) {
                if (pairs.items.len > 0) for (0..lye) |l| {
                    for (pairs.items) |pr| try t.allPrecincts(@intCast(l), pr.c, pr.r);
                };
                continue;
            }
            var i: usize = 0;
            while (i < pairs.items.len) {
                var j = i + 1;
                while (j < pairs.items.len and pairs.items[j].r == pairs.items[i].r) j += 1;
                for (0..lye) |l| for (pairs.items[i..j]) |pr| try t.allPrecincts(@intCast(l), pr.c, pr.r);
                i = j;
            }
        }
    }

    const Pair = struct { r: u8, c: u16 };

    fn allPrecincts(t: *Tile, l: u16, c: usize, r: usize) Stop!void {
        const tc = &t.comps[c];
        if (r >= tc.nres) return;
        // Charged even for precincts whose packet of this layer was read
        // already (by an earlier POC entry), which packet() skips.
        const n = tc.res[r].prec.len;
        t.d.work += n;
        if (t.d.work > t.d.budget) return error.Stop;
        for (0..n) |p| try t.packet(l, c, r, p);
    }

    const Entry = struct { y: u64, x: u64, c: u16, r: u8, p: u32 };

    /// RPCL, PCRL and CPRL: the precincts in the order the loops of
    /// B.12.1.3-5 over the reference grid reach them.
    fn byPosition(t: *Tile, pg: Poc, lye: u16, ce: usize, re: usize) Stop!void {
        // Up to max_precincts entries for each POC entry: not in the arena.
        const gpa = t.d.gpa;
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(gpa);
        for (pg.cs..ce) |c| {
            const tc = &t.comps[c];
            for (pg.rs..@min(re, tc.nres)) |r| {
                const res = &tc.res[r];
                for (0..res.ph) |j| for (0..res.pw) |i| {
                    t.d.work += 1;
                    try entries.append(gpa, .{
                        .x = hitPos(res.x0, res.ppx, res.pgx, i, res.hd, tc.comp.dx, t.x0, tc.style.zx),
                        .y = hitPos(res.y0, res.ppy, res.pgy, j, res.vd, tc.comp.dy, t.y0, tc.style.zy),
                        .c = @intCast(c),
                        .r = @intCast(r),
                        .p = @intCast(j * res.pw + i),
                    });
                };
            }
        }
        if (t.d.work > t.d.budget) return error.Stop;
        const order = pg.order;
        std.mem.sortUnstable(Entry, entries.items, order, struct {
            fn less(o: u8, a: Entry, b: Entry) bool {
                const ka: [4]u64 = switch (o) {
                    2 => .{ a.r, a.y, a.x, a.c },
                    3 => .{ a.y, a.x, a.c, a.r },
                    else => .{ a.c, a.y, a.x, a.r },
                };
                const kb: [4]u64 = switch (o) {
                    2 => .{ b.r, b.y, b.x, b.c },
                    3 => .{ b.y, b.x, b.c, b.r },
                    else => .{ b.c, b.y, b.x, b.r },
                };
                return std.mem.order(u64, &ka, &kb) == .lt;
            }
        }.less);
        for (entries.items) |e| {
            const slot = &t.comps[e.c].res[e.r].prec[e.p];
            while (slot.next_layer < lye) try t.packet(slot.next_layer, e.c, e.r, e.p);
        }
    }

    /// Reads the packet of layer `l` for a precinct unless it was read
    /// already.
    fn packet(t: *Tile, l: u16, c: usize, r: usize, p: usize) Stop!void {
        const tc = &t.comps[c];
        const res = &tc.res[r];
        const slot = &res.prec[p];
        if (l != slot.next_layer) return;
        slot.next_layer += 1;
        t.d.work += 1;
        if (t.d.work > t.d.budget) return error.Stop;
        const body = &t.body;
        // SOP marker segment.
        if (body.data.len - body.pos >= 6 and body.data[body.pos] == 0xFF and body.data[body.pos + 1] == 0x91) body.pos += 6;
        const hs = if (t.packed_headers) &t.hdr else body;
        if (hs.pos >= hs.data.len) return error.Stop;
        var br: Bits = .{ .data = hs.data, .pos = hs.pos };
        t.pending.clearRetainingCapacity();
        if (br.bit() != 0) {
            const prec = slot.p orelse blk: {
                const np = try t.newPrecinct(tc, c, res, @intCast(r), p);
                slot.p = np;
                break :blk np;
            };
            try t.header(&br, tc, prec, l);
        }
        br.finish();
        if (br.overrun) return error.Stop;
        hs.pos = br.pos;
        // EPH marker.
        if (hs.data.len - hs.pos >= 2 and hs.data[hs.pos] == 0xFF and hs.data[hs.pos + 1] == 0x92) hs.pos += 2;
        if (t.chunks.items.len + t.pending.items.len > max_chunks) return error.Stop;
        var truncated = false;
        for (t.pending.items) |pc| {
            const take: u32 = @intCast(@min(pc.len, body.data.len - body.pos));
            if (take < pc.len) truncated = true;
            const idx: u32 = @intCast(t.chunks.items.len);
            try t.chunks.append(t.d.gpa, .{ .start = @intCast(body.pos), .len = take, .passes = pc.passes });
            if (pc.blk.last != no_chunk) t.chunks.items[pc.blk.last].next = idx else pc.blk.first = idx;
            pc.blk.last = idx;
            body.pos += take;
        }
        if (truncated) return error.Stop;
    }

    /// The code-block part of a non-empty packet header (B.10.3-7, and
    /// Part 15 Annex B for HT code-blocks).
    fn header(t: *Tile, br: *Bits, tc: *const TileComp, prec: *Precinct, l: u16) Stop!void {
        const cblk = tc.style.cblk;
        const ht = cblk & style_ht != 0;
        // Every code-block of the precinct is visited, however short the
        // packet: a one-byte packet per layer must not visit them for free.
        for (prec.bands) |*pb| t.d.work += @as(u64, pb.nx) * pb.ny * header_block_cost;
        if (t.d.work > t.d.budget) return error.Stop;
        for (prec.bands) |*pb| {
            const mb0: u32 = @as(u32, pb.quant.mb) + tc.roi;
            for (0..pb.ny) |j| for (0..pb.nx) |i| {
                const blk = &pb.blocks[j * pb.nx + i];
                const mb = mb0 + blk.sblock;
                const included = if (blk.included)
                    br.bit() != 0
                else
                    pb.incl.decode(br, @intCast(i), @intCast(j), @as(u32, l) + 1);
                if (br.overrun) return error.Stop;
                if (!included) continue;
                if (!blk.included) {
                    var z: u32 = 0;
                    while (!pb.zbp.decode(br, @intCast(i), @intCast(j), z + 1)) {
                        z += 1;
                        if (z > mb0 + tc.roimax or br.overrun) return error.Stop;
                    }
                    if (z > mb) z = mb;
                    blk.numbps = @intCast(@min(mb - z, 255));
                    blk.included = true;
                    if (ht) blk.coder = .unknown;
                }
                const np = numPasses(br);
                while (br.bit() != 0) {
                    blk.lblock += 1;
                    if (blk.lblock > 32 or br.overrun) return error.Stop;
                }
                switch (blk.coder) {
                    .part1 => {
                        // Mixed tile-components have neither bypass nor
                        // termination on each pass in Part 1 code-blocks.
                        const style = if (ht) cblk & ~@as(u8, style_bypass | style_termall) else cblk;
                        var total: u32 = blk.passes;
                        var left = np;
                        while (left > 0) {
                            const n = @min(left, segmentPasses(style, tc.style.bypass, total));
                            try t.segment(br, blk, n, n);
                            left -= n;
                            total += n;
                        }
                    },
                    .ht => {
                        // Segments end at each HT cleanup pass and at the
                        // end of each HT set.
                        var left = np;
                        while (left > 0) {
                            const rel = blk.passes - 3 * @as(u32, blk.p0);
                            const n = @min(left, @as(u32, if (rel % 3 == 1) 2 else 1));
                            try t.segment(br, blk, n, n);
                            left -= n;
                        }
                    },
                    .unknown => try t.firstHt(br, blk, np, cblk & style_mixed != 0),
                }
                if (blk.passes > 3 * 109 or br.overrun) return error.Stop;
            };
        }
    }

    /// A codeword segment of `n` passes whose length has Lblock +
    /// floor(log2(bits_n)) bits.
    fn segment(t: *Tile, br: *Bits, blk: *Block, n: u32, bits_n: u32) Stop!void {
        const nbits = @as(u32, blk.lblock) + floorLog2(bits_n);
        if (nbits > 32) return error.Stop;
        try t.addChunk(blk, br.bits(nbits), n);
    }

    fn addChunk(t: *Tile, blk: *Block, len: u32, n: u32) Stop!void {
        try t.pending.append(t.d.gpa, .{ .blk = blk, .len = len, .passes = @intCast(n) });
        blk.passes += @intCast(n);
    }

    /// The passes of an HT code-block whose contributions so far were all
    /// placeholder passes (Part 15, B.3): they hold one HT cleanup pass and
    /// up to two more, possibly after more placeholders, or placeholders
    /// only. In mixed tile-components the first codeword segment that is
    /// not empty tells: an HT code-block's length field starts with a 0
    /// bit and Lblock is above 3 (Part 15, A.4).
    fn firstHt(t: *Tile, br: *Bits, blk: *Block, np: u32, mixed: bool) Stop!void {
        const z = (np - 1) % 3 + 1;
        const first = np - z + 1;
        const nbits = @as(u32, blk.lblock) + floorLog2(first);
        const full = @as(u32, blk.lblock) + floorLog2(np);
        if (full > 32) return error.Stop;
        var len = br.bits(nbits);
        if (len == 0) {
            // Placeholders only: one empty segment of all the passes.
            len = br.bits(full - nbits);
            if (len == 0 and np % 3 == 0) {
                blk.p0 +|= @intCast(np / 3);
                return t.addChunk(blk, 0, np);
            }
            if (!mixed) return error.Stop;
            blk.coder = .part1;
            return t.addChunk(blk, len, np);
        }
        if (mixed and (blk.lblock <= 3 or len >> @intCast(nbits - 1) != 0)) {
            // A Part 1 code-block: one segment of all the passes.
            blk.coder = .part1;
            len = len << @intCast(full - nbits) | br.bits(full - nbits);
            return t.addChunk(blk, len, np);
        }
        blk.coder = .ht;
        blk.p0 +|= @intCast((np - z) / 3);
        try t.addChunk(blk, len, first);
        if (z > 1) try t.segment(br, blk, z - 1, z - 1);
    }
};

/// tbx0 (B-15) for a subband nb levels down with offset ob (0 or 1).
fn bandCoord(v: u32, nb: u32, ob: u32) u32 {
    if (nb >= 40) return 0;
    const sh: u6 = @intCast(nb);
    const n: i64 = @as(i64, v) - (@as(i64, ob) << (sh - 1));
    const d: i64 = @as(i64, 1) << sh;
    return @intCast(-@divFloor(-n, d));
}

/// Reference grid coordinate at which the position-driven progressions
/// reach precinct column (or row) i of a resolution: the tile's edge for a
/// first precinct that does not start on a precinct boundary, else the
/// precinct's start scaled back to the reference grid (B.12, I.2.3-5).
fn hitPos(r0: u32, pp: u5, pg: i64, i: usize, levels: u8, sub: u8, t0: u32, z: u1) u64 {
    const mask = (@as(u64, 1) << pp) - 1;
    if (i == 0 and (@as(u64, r0) -% z) & mask != 0) return t0;
    const sh: u7 = @intCast(@as(u32, pp) + levels);
    const k = pg + @as(i64, @intCast(i));
    if (k < 0) return t0;
    const v = ((@as(u128, @intCast(k)) << sh) * sub) + z;
    return @intCast(@min(v, std.math.maxInt(u64)));
}

// Tier-1: MQ decoder (Annex C) and bit-plane coding (Annex D)

/// Probability states (Table C.2), indexed by state * 2 + MPS. NMPS and
/// NLPS give the next index, with the MPS switched where the table says.
const MqState = struct { qe: u32, nmps: u8, nlps: u8 };

const mq_table: [94]MqState = blk: {
    const qe = [47]u32{
        0x5601, 0x3401, 0x1801, 0x0AC1, 0x0521, 0x0221, 0x5601, 0x5401, 0x4801, 0x3801, 0x3001, 0x2401,
        0x1C01, 0x1601, 0x5601, 0x5401, 0x5101, 0x4801, 0x3801, 0x3401, 0x3001, 0x2801, 0x2401, 0x2201,
        0x1C01, 0x1801, 0x1601, 0x1401, 0x1201, 0x1101, 0x0AC1, 0x09C1, 0x08A1, 0x0521, 0x0441, 0x02A1,
        0x0221, 0x0141, 0x0111, 0x0085, 0x0049, 0x0025, 0x0015, 0x0009, 0x0005, 0x0001, 0x5601,
    };
    const nmps = [47]u8{
        1,  2,  3,  4,  5,  38, 7,  8,  9,  10, 11, 12, 13, 29, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24,
        25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 45, 46,
    };
    const nlps = [47]u8{
        1,  6,  9,  12, 29, 33, 6,  14, 14, 14, 17, 18, 20, 21, 14, 14, 15, 16, 17, 18, 19, 19, 20, 21,
        22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 46,
    };
    const switch_ = [47]u1{
        1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    };
    var t: [94]MqState = undefined;
    for (0..47) |s| {
        for (0..2) |mps| {
            const lps_mps = if (switch_[s] == 1) 1 - mps else mps;
            t[s * 2 + mps] = .{ .qe = qe[s], .nmps = @intCast(nmps[s] * 2 + mps), .nlps = @intCast(nlps[s] * 2 + lps_mps) };
        }
    }
    break :blk t;
};

/// MQ decoder over a segment that ends with two FF bytes (which read as
/// the end-of-data marker forever after).
const Mq = struct {
    data: []const u8 = &.{},
    pos: usize = 0,
    a: u32 = 0,
    c: u32 = 0,
    ct: u32 = 0,

    fn init(mq: *Mq, data: []const u8) void {
        mq.data = data;
        mq.pos = 0;
        mq.c = @as(u32, data[0]) << 16;
        mq.byteIn();
        mq.c <<= 7;
        mq.ct -= 7;
        mq.a = 0x8000;
    }

    inline fn byteIn(mq: *Mq) void {
        if (mq.data[mq.pos] == 0xFF) {
            const b1 = mq.data[mq.pos + 1];
            if (b1 > 0x8F) {
                mq.c +%= 0xFF00;
                mq.ct = 8;
            } else {
                mq.pos += 1;
                mq.c +%= @as(u32, b1) << 9;
                mq.ct = 7;
            }
        } else {
            mq.pos += 1;
            mq.c +%= @as(u32, mq.data[mq.pos]) << 8;
            mq.ct = 8;
        }
    }

    inline fn decode(mq: *Mq, cx: *u8) u32 {
        const st = mq_table[cx.*];
        mq.a -= st.qe;
        var d: u32 = undefined;
        if ((mq.c >> 16) < st.qe) {
            // The LPS subinterval, exchanged with the MPS when smaller.
            if (mq.a < st.qe) {
                d = cx.* & 1;
                cx.* = st.nmps;
            } else {
                d = (cx.* & 1) ^ 1;
                cx.* = st.nlps;
            }
            mq.a = st.qe;
        } else {
            mq.c -= st.qe << 16;
            if (mq.a & 0x8000 != 0) return cx.* & 1;
            if (mq.a < st.qe) {
                d = (cx.* & 1) ^ 1;
                cx.* = st.nlps;
            } else {
                d = cx.* & 1;
                cx.* = st.nmps;
            }
        }
        while (true) {
            if (mq.ct == 0) mq.byteIn();
            mq.a <<= 1;
            mq.c <<= 1;
            mq.ct -= 1;
            if (mq.a & 0x8000 != 0) break;
        }
        return d;
    }
};

/// Raw (bypass) bits, MSB first; after an FF only 7 bits are used. The
/// segment ends with two FF bytes like an MQ segment.
const Raw = struct {
    data: []const u8 = &.{},
    pos: usize = 0,
    c: u32 = 0,
    ct: u5 = 0,

    fn init(r: *Raw, data: []const u8) void {
        r.* = .{ .data = data };
    }

    inline fn bit(r: *Raw) u32 {
        if (r.ct == 0) {
            if (r.c == 0xFF) {
                const b = r.data[r.pos];
                if (b > 0x8F) {
                    r.ct = 8;
                } else {
                    r.c = b;
                    r.pos += 1;
                    r.ct = 7;
                }
            } else {
                r.c = r.data[r.pos];
                r.pos += 1;
                r.ct = 8;
            }
        }
        r.ct -= 1;
        return (r.c >> r.ct) & 1;
    }
};

// Per-sample flags: significance of the eight neighbours, sign of the four
// direct ones, and the sample's own state.
const f_nw = 1 << 0;
const f_n = 1 << 1;
const f_ne = 1 << 2;
const f_w = 1 << 3;
const f_e = 1 << 4;
const f_sw = 1 << 5;
const f_s = 1 << 6;
const f_se = 1 << 7;
const f_sgn_n = 1 << 8;
const f_sgn_w = 1 << 9;
const f_sgn_e = 1 << 10;
const f_sgn_s = 1 << 11;
const f_sig = 1 << 12;
const f_refined = 1 << 13;
const f_visit = 1 << 14;
const f_neigh = 0xFF;
/// Vertically causal mode: the stripe below does not count.
const f_vsc_mask: u16 = ~@as(u16, f_sw | f_s | f_se | f_sgn_s);

const cx_rl = 17;
const cx_uni = 18;

/// Zero coding contexts (Table D.1) by orientation and neighbourhood.
const zc_lut: [4][256]u8 = blk: {
    @setEvalBranchQuota(20000);
    var t: [4][256]u8 = undefined;
    for (0..4) |o| {
        for (0..256) |f| {
            const bit = struct {
                fn b(x: bool) u32 {
                    return @intFromBool(x);
                }
            }.b;
            var h: u32 = bit(f & f_w != 0) + bit(f & f_e != 0);
            var v: u32 = bit(f & f_n != 0) + bit(f & f_s != 0);
            const d: u32 = bit(f & f_nw != 0) + bit(f & f_ne != 0) + bit(f & f_sw != 0) + bit(f & f_se != 0);
            if (o == 1) {
                // HL (horizontally high-pass): vertical neighbours lead.
                const tmp = h;
                h = v;
                v = tmp;
            }
            var n: u8 = 0;
            if (o == 3) {
                const hv = h + v;
                n = if (d >= 3) 8 else if (d == 2) (if (hv >= 1) 7 else 6) else if (d == 1) (if (hv >= 2) 5 else if (hv == 1) 4 else 3) else (if (hv >= 2) 2 else if (hv == 1) 1 else 0);
            } else {
                n = if (h == 2) 8 else if (h == 1) (if (v >= 1) 7 else if (d >= 1) 6 else 5) else if (v == 2) 4 else if (v == 1) 3 else if (d >= 2) 2 else if (d == 1) 1 else 0;
            }
            t[o][f] = n;
        }
    }
    break :blk t;
};

/// Sign coding (Tables D.2, D.3): context in the low bits, the bit to XOR
/// the decoded symbol with in bit 7. Indexed by flags & 0xFFF.
const sc_lut: [4096]u8 = blk: {
    @setEvalBranchQuota(100000);
    var t: [4096]u8 = undefined;
    for (0..4096) |f| {
        const contrib = struct {
            fn c(ff: usize, sig: usize, sgn: usize) i32 {
                if (ff & sig == 0) return 0;
                return if (ff & sgn != 0) -1 else 1;
            }
        }.c;
        const hc = std.math.clamp(contrib(f, f_w, f_sgn_w) + contrib(f, f_e, f_sgn_e), -1, 1);
        const vc = std.math.clamp(contrib(f, f_n, f_sgn_n) + contrib(f, f_s, f_sgn_s), -1, 1);
        var h = hc;
        var v = vc;
        var xor: u8 = 0;
        if (h < 0 or (h == 0 and v < 0)) {
            h = -h;
            v = -v;
            xor = 1;
        }
        const ctx: u8 = if (h == 0) (if (v == 0) 9 else 10) else (if (v == -1) 11 else if (v == 0) 12 else 13);
        t[f] = ctx | xor << 7;
    }
    break :blk t;
};

/// Largest code-block: 4096 samples, at most 1024 in either direction.
const max_block_flags = (1024 + 2) * (4 + 2);

const T1 = struct {
    flags: []u16 = &.{},
    /// Decoded values (see decodeBlock), also the HT decoder's output.
    data: []i64 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    stride: u32 = 0,
    mq: Mq = .{},
    raw: Raw = .{},
    cx: [19]u8 = undefined,
    orient: u2 = 0,
    vsc: bool = false,

    fn deinit(t: *T1, gpa: Allocator) void {
        gpa.free(t.flags);
        gpa.free(t.data);
    }

    fn start(t: *T1, gpa: Allocator, w: u32, h: u32, orient: u2, vsc: bool) Allocator.Error!void {
        if (t.flags.len == 0) {
            t.flags = try gpa.alloc(u16, max_block_flags);
            t.data = try gpa.alloc(i64, 4096);
        }
        t.w = w;
        t.h = h;
        t.stride = w + 2;
        t.orient = orient;
        t.vsc = vsc;
        @memset(t.flags[0 .. (w + 2) * (h + 2)], 0);
        @memset(t.data[0 .. w * h], 0);
        t.resetContexts();
    }

    fn resetContexts(t: *T1) void {
        @memset(&t.cx, 0);
        t.cx[0] = 4 * 2;
        t.cx[cx_rl] = 3 * 2;
        t.cx[cx_uni] = 46 * 2;
    }

    /// Marks sample `fi` significant and tells its neighbours.
    inline fn setSig(t: *T1, fi: usize, neg: bool) void {
        const s = t.stride;
        const f = t.flags;
        const sg: u16 = @intFromBool(neg);
        f[fi - s - 1] |= f_se;
        f[fi - s] |= f_s | sg << 11;
        f[fi - s + 1] |= f_sw;
        f[fi - 1] |= f_e | sg << 10;
        f[fi] |= f_sig;
        f[fi + 1] |= f_w | sg << 9;
        f[fi + s - 1] |= f_ne;
        f[fi + s] |= f_n | sg << 8;
        f[fi + s + 1] |= f_nw;
    }

    inline fn masked(t: *const T1, f: u16, row_in_stripe: u32) u16 {
        return if (t.vsc and row_in_stripe == 3) f & f_vsc_mask else f;
    }

    inline fn decodeSign(t: *T1, fm: u16, comptime raw: bool) bool {
        if (raw) return t.raw.bit() != 0;
        const sc = sc_lut[fm & 0xFFF];
        return (t.mq.decode(&t.cx[sc & 0x1F]) ^ (sc >> 7)) != 0;
    }

    /// Significance propagation pass at bit-plane `p`.
    fn sigPass(t: *T1, p: u6, comptime raw: bool) void {
        const one_half: i64 = @as(i64, 3) << p;
        const zc = &zc_lut[t.orient];
        var y0: u32 = 0;
        while (y0 < t.h) : (y0 += 4) {
            const ymax = @min(y0 + 4, t.h);
            for (0..t.w) |x| {
                var y = y0;
                while (y < ymax) : (y += 1) {
                    const fi = (y + 1) * t.stride + x + 1;
                    const f = t.flags[fi];
                    if (f & (f_sig | f_visit) != 0) continue;
                    const fm = t.masked(f, y - y0);
                    if (fm & f_neigh == 0) continue;
                    const bit = if (raw) t.raw.bit() else t.mq.decode(&t.cx[zc[fm & 0xFF]]);
                    if (bit != 0) {
                        const neg = t.decodeSign(fm, raw);
                        t.data[y * t.w + x] = if (neg) -one_half else one_half;
                        t.setSig(fi, neg);
                    }
                    t.flags[fi] |= f_visit;
                }
            }
        }
    }

    /// Magnitude refinement pass.
    fn refPass(t: *T1, p: u6, comptime raw: bool) void {
        const half: i64 = @as(i64, 1) << p;
        var y0: u32 = 0;
        while (y0 < t.h) : (y0 += 4) {
            const ymax = @min(y0 + 4, t.h);
            for (0..t.w) |x| {
                var y = y0;
                while (y < ymax) : (y += 1) {
                    const fi = (y + 1) * t.stride + x + 1;
                    const f = t.flags[fi];
                    if (f & (f_sig | f_visit) != f_sig) continue;
                    var bit: u32 = undefined;
                    if (raw) {
                        bit = t.raw.bit();
                    } else {
                        const fm = t.masked(f, y - y0);
                        const ctx: usize = if (f & f_refined != 0) 16 else if (fm & f_neigh != 0) 15 else 14;
                        bit = t.mq.decode(&t.cx[ctx]);
                    }
                    const delta = if (bit != 0) half else -half;
                    const di = y * t.w + x;
                    const v = t.data[di];
                    t.data[di] = if (v < 0) v - delta else v + delta;
                    t.flags[fi] |= f_refined;
                }
            }
        }
    }

    /// Cleanup pass, with run-length coding of empty columns.
    fn cleanPass(t: *T1, p: u6, segsym: bool) void {
        const one_half: i64 = @as(i64, 3) << p;
        const zc = &zc_lut[t.orient];
        const s = t.stride;
        var y0: u32 = 0;
        while (y0 < t.h) : (y0 += 4) {
            const ymax = @min(y0 + 4, t.h);
            for (0..t.w) |x| {
                const fi0 = (y0 + 1) * s + x + 1;
                var y = y0;
                if (ymax == y0 + 4) {
                    const any = t.flags[fi0] | t.flags[fi0 + s] | t.flags[fi0 + 2 * s] | t.masked(t.flags[fi0 + 3 * s], 3);
                    if (any & (f_sig | f_visit | f_neigh) == 0) {
                        if (t.mq.decode(&t.cx[cx_rl]) == 0) continue;
                        const r = t.mq.decode(&t.cx[cx_uni]) << 1 | t.mq.decode(&t.cx[cx_uni]);
                        y = y0 + r;
                        const fi = fi0 + r * s;
                        const neg = t.decodeSign(t.masked(t.flags[fi], r), false);
                        t.data[y * t.w + x] = if (neg) -one_half else one_half;
                        t.setSig(fi, neg);
                        y += 1;
                    }
                }
                while (y < ymax) : (y += 1) {
                    const fi = fi0 + (y - y0) * s;
                    const f = t.flags[fi];
                    if (f & (f_sig | f_visit) != 0) continue;
                    const fm = t.masked(f, y - y0);
                    if (t.mq.decode(&t.cx[zc[fm & 0xFF]]) != 0) {
                        const neg = t.decodeSign(fm, false);
                        t.data[y * t.w + x] = if (neg) -one_half else one_half;
                        t.setSig(fi, neg);
                    }
                }
                var yy = y0;
                while (yy < ymax) : (yy += 1) t.flags[fi0 + (yy - y0) * s] &= ~@as(u16, f_visit);
            }
        }
        if (segsym) {
            for (0..4) |_| _ = t.mq.decode(&t.cx[cx_uni]);
        }
    }
};

/// Pass kinds in order: a cleanup pass, then significance, refinement and
/// cleanup for each further bit-plane.
fn passKind(k: u32) enum { sig, ref, clean } {
    if (k == 0) return .clean;
    return switch ((k - 1) % 3) {
        0 => .sig,
        1 => .ref,
        else => .clean,
    };
}

/// Decodes a code-block and writes its dequantised coefficients.
fn decodeBlock(d: *Decoder, tc: *TileComp, band: *const Band, q: *const BandQuant, blk: *const Block, x0: u32, y0: u32, x1: u32, y1: u32, data: []const u8, chunks: []const Chunk) Allocator.Error!void {
    const w = x1 - x0;
    const h = y1 - y0;
    const numbps: u32 = blk.numbps;
    if (numbps == 0 or numbps > 97 or w == 0 or h == 0) return;
    // Values are kept with one fractional bit in an i64: bit-planes below
    // the top 61 (only there with large ROI shifts) are not decoded.
    const drop: u6 = @intCast(numbps -| 61);
    const t1 = &d.t1;
    try t1.start(d.gpa, w, h, band.orient, tc.style.cblk & style_vsc != 0);
    // Every bit-plane decoded (for trellis coded quantisation).
    var complete = false;
    if (blk.coder == .ht) {
        if (!try decodeHt(d, blk, w, h, numbps, drop, tc.style.cblk & style_vsc != 0, data, chunks)) return;
    } else {
        // Part 1 code-blocks of mixed tile-components have neither bypass
        // nor termination on each pass (the bits mean something else).
        var cblk = tc.style.cblk;
        if (cblk & style_ht != 0) cblk &= ~@as(u8, style_bypass | style_termall | style_ht | style_mixed);
        const passes = @min(blk.passes, 3 * (numbps - drop) - 2);
        complete = drop == 0 and passes == 3 * numbps - 2;
        d.work += @as(u64, w) * h * passes;
        var k: u32 = 0;
        var ci = blk.first;
        while (k < passes and ci != no_chunk) {
            // Gather one codeword segment.
            const want = segmentPasses(cblk, tc.style.bypass, k);
            d.seg_buf.clearRetainingCapacity();
            var got: u32 = 0;
            while (ci != no_chunk and got < want) {
                const ch = chunks[ci];
                try d.seg_buf.appendSlice(d.gpa, data[ch.start..][0..ch.len]);
                got += ch.passes;
                ci = ch.next;
            }
            try d.seg_buf.appendSlice(d.gpa, &.{ 0xFF, 0xFF });
            const raw = cblk & style_bypass != 0 and k >= tc.style.bypass and passKind(k) != .clean;
            if (raw) t1.raw.init(d.seg_buf.items) else t1.mq.init(d.seg_buf.items);
            const end = @min(passes, k + got);
            while (k < end) : (k += 1) {
                const p: u6 = @intCast((if (k == 0) numbps - 1 else numbps - 2 - (k - 1) / 3) - drop);
                switch (passKind(k)) {
                    .sig => if (raw) t1.sigPass(p, true) else t1.sigPass(p, false),
                    .ref => if (raw) t1.refPass(p, true) else t1.refPass(p, false),
                    .clean => t1.cleanPass(p, cblk & style_segsym != 0),
                }
                if (cblk & style_reset != 0 and !raw) t1.resetContexts();
            }
        }
    }

    const ox = band.xoff + (x0 - band.x0);
    const oy = band.yoff + (y0 - band.y0);
    const reversible = tc.kernel.reversible;
    const roi: u7 = @intCast(@min(tc.roi, 37));
    const vals = t1.data[0 .. @as(usize, w) * h];
    // ROI (Annex H): coefficients at or above 2^roi were shifted up.
    if (roi != 0 or drop != 0) for (vals) |*v| {
        var x: i128 = @as(i128, v.*) << drop;
        if (roi != 0 and @abs(x) >= @as(u128, 1) << (roi + 1)) x = if (x < 0) -(-x >> roi) else x >> roi;
        v.* = @intCast(std.math.clamp(x, std.math.minInt(i64), std.math.maxInt(i64)));
    };
    // Arbitrary ROI (Part 2 L.1): coefficients come down by their
    // region's scaling value less the code-block's s_min.
    if (tc.roimap.len > 0) for (0..h) |y| {
        const row = tc.roimap[(oy + y) * @as(usize, tc.w0) + ox ..][0..w];
        for (row, vals[y * w ..][0..w]) |m, *v| {
            const k: u6 = @intCast(@min(m -| blk.smin, 62));
            if (k != 0) v.* = if (v.* < 0) -(-v.* >> k) else v.* >> k;
        }
    };
    if (q.tcq and !reversible) {
        tcqBlock(vals, w, h, q.step, complete, tc.style.cblk & style_vsc != 0);
    } else if (!reversible) {
        // Values have one fractional bit: (|q| + r) * 2 (E-6, Part 2 C-3).
        const half = q.step * 0.5;
        const nz = q.nz * q.step;
        for (vals) |*v| {
            var f: f64 = @as(f64, @floatFromInt(v.*)) * half;
            if (nz != 0 and v.* != 0) f = if (f > 0) f - nz else f + nz;
            v.* = @bitCast(f);
        }
    } else {
        for (vals) |*v| v.* = @divTrunc(v.*, 2);
    }
    for (0..h) |y| {
        const src = vals[y * w ..][0..w];
        const at = (oy + y) * tc.w + ox;
        if (tc.wide) {
            @memcpy(tc.coefs64[at..][0..w], src);
        } else if (reversible) {
            for (src, tc.coefs[at..][0..w]) |v, *o| o.* = @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
        } else {
            for (src, tc.coefs[at..][0..w]) |v, *o| o.* = @bitCast(@as(f32, @floatCast(@as(f64, @bitCast(v)))));
        }
    }
}

/// Trellis coded quantisation (Part 2 D.4): `vals` hold indices with one
/// fractional bit and become f64 bit patterns. The full dequantisation
/// needs every bit-plane; otherwise the approximation of D.4.2.
fn tcqBlock(vals: []i64, w: u32, h: u32, step: f32, complete: bool, vsc: bool) void {
    _ = vsc;
    if (!complete) {
        // D.4.2: the index's least significant bit is dropped.
        for (vals) |*v| {
            const m = @abs(v.*) >> 1;
            const f: f64 = if (v.* == 0) 0 else (@as(f64, @floatFromInt(m & ~@as(u64, 1))) + 0.5) * step;
            v.* = @bitCast(if (v.* < 0) -f else f);
        }
        return;
    }
    // D.4.1 over the code-block in the scan order of D.1, with the step
    // of D-1.
    const delta: f64 = step * 0.5;
    var state: u3 = 0;
    var y0: u32 = 0;
    while (y0 < h) : (y0 += 4) {
        for (0..w) |x| {
            var y = y0;
            while (y < @min(y0 + 4, h)) : (y += 1) {
                const v = &vals[y * w + x];
                const m: i64 = @intCast(@abs(v.*) >> 1);
                var qk: i64 = if (v.* < 0) -m else m;
                const a1 = state & 2 != 0;
                if (a1 and (qk == 1 or qk == -1)) qk = -qk;
                // Union quantisers A0 and A1 (Figure D.2), in steps.
                const r: i64 = if (qk == 0) 0 else if (a1) (if (qk > 0) 2 * qk else 2 * qk + 1) else (if (qk > 0) 2 * qk - 1 else 2 * qk);
                const adj: f64 = if (@abs(qk) <= 2) 0.125 else 0;
                var f: f64 = @floatFromInt(r);
                if (r > 0) f -= adj else if (r < 0) f += adj;
                v.* = @bitCast(f * delta);
                state = tcq_next[state][@intCast(qk & 1)];
            }
        }
    }
}

/// Table D.5: the next trellis state for an even and an odd index.
const tcq_next = [8][2]u3{ .{ 0, 4 }, .{ 4, 0 }, .{ 1, 5 }, .{ 5, 1 }, .{ 6, 2 }, .{ 2, 6 }, .{ 7, 3 }, .{ 3, 7 } };

/// Decodes an HT code-block into d.t1.data (Part 15): the last HT set
/// with an HT cleanup segment, its bit-plane from the placeholder passes
/// and the HT sets before it (B.3). `numbps` is the number of coded
/// bit-planes, `drop` the low ones not kept. False when there is nothing
/// to decode.
fn decodeHt(d: *Decoder, blk: *const Block, w: u32, h: u32, numbps: u32, drop: u6, vsc: bool, data: []const u8, chunks: []const Chunk) Allocator.Error!bool {
    const base = 3 * @as(u32, blk.p0);
    // The last HT set whose cleanup segment is not empty.
    var best: ?u32 = null;
    var set: u32 = 0;
    var cup_len: u64 = 0;
    var pass: u32 = 0;
    var ci = blk.first;
    while (ci != no_chunk) : (ci = chunks[ci].next) {
        const ch = chunks[ci];
        pass += ch.passes;
        if (pass <= base) continue;
        const rel = pass - 1 - base;
        if (rel / 3 != set) {
            set = rel / 3;
            cup_len = 0;
        }
        if (rel % 3 == 0) {
            cup_len += ch.len;
            if (cup_len >= 2) best = set;
        }
    }
    const s = best orelse return false;
    // Its segments.
    d.seg_buf.clearRetainingCapacity();
    d.ref_buf.clearRetainingCapacity();
    pass = 0;
    ci = blk.first;
    while (ci != no_chunk) : (ci = chunks[ci].next) {
        const ch = chunks[ci];
        pass += ch.passes;
        if (pass <= base or (pass - 1 - base) / 3 != s) continue;
        const bytes = data[ch.start..][0..ch.len];
        if ((pass - 1 - base) % 3 == 0) {
            try d.seg_buf.appendSlice(d.gpa, bytes);
        } else try d.ref_buf.appendSlice(d.gpa, bytes);
    }
    const in_set = @min(3, blk.passes - base - 3 * s);
    const z: u8 = if (d.ref_buf.items.len == 0) 1 else @intCast(in_set);
    // The cleanup pass's bit-plane, counted from the least significant
    // coded one: its magnitude bits are the S_blk + 1 most significant.
    const skipped = @as(u32, blk.p0) + s;
    if (skipped >= numbps) return false;
    const lsb = @as(i32, @intCast(numbps - 1 - skipped)) - drop;
    d.work += try htj2k.decode(d.gpa, &d.ht, w, h, .{ .cup = d.seg_buf.items, .ref = d.ref_buf.items, .z = z }, vsc, lsb, d.t1.data);
    return true;
}

// Inverse wavelet transform (Annex F)

/// Columns transformed together by the vertical pass.
const lanes = 16;

fn splat(comptime T: type, v: anytype) T {
    return switch (@typeInfo(T)) {
        .vector => @splat(v),
        else => v,
    };
}

fn shr(comptime T: type, v: T, comptime n: u5) T {
    return switch (@typeInfo(T)) {
        .vector => |vi| v >> @as(@Vector(vi.len, u5), @splat(n)),
        else => v >> n,
    };
}

/// The one-dimensional synthesis (1D_SR) of i32 (5/3) or f32 (9/7)
/// samples, or vectors of them. `x[pad + k]` holds sample k of the
/// interleaved signal, k in 0..n, starting at absolute index i0 with
/// parity `cas`; there are `pad` free entries on either side.
fn Synthesis(comptime E: type) type {
    return struct {
        const reversible = E == i32;
        const pad = if (reversible) 2 else 4;

        /// Whole-sample symmetric extension (F.3.7).
        fn extend(comptime T: type, x: []T, n: usize) void {
            const period: isize = 2 * (@as(isize, @intCast(n)) - 1);
            for (1..pad + 1) |j| {
                x[pad - j] = x[pad + mirror(-@as(isize, @intCast(j)), period, n)];
                x[pad + n - 1 + j] = x[pad + mirror(@as(isize, @intCast(n - 1 + j)), period, n)];
            }
        }

        fn mirror(k: isize, period: isize, n: usize) usize {
            var m = @mod(k, period);
            if (m >= n) m = period - m;
            return @intCast(m);
        }

        /// First k >= lo with k ≡ parity (mod 2), as an index into x.
        fn first(lo: isize, parity: u1) usize {
            const k = if (@mod(lo, 2) == parity) lo else lo + 1;
            return @intCast(k + pad);
        }

        fn lift(comptime T: type, x: []T, n: usize, cas: u1) void {
            const ni: isize = @intCast(n);
            const odd: u1 = 1 - cas;
            if (reversible) {
                // Even (low-pass) positions in [-1, n], then odd in [0, n).
                // Damaged data can take sums out of range; they wrap.
                var e = first(-1, cas);
                while (e <= pad + n) : (e += 2) x[e] -%= shr(T, x[e - 1] +% x[e + 1] +% splat(T, 2), 2);
                e = first(0, odd);
                while (e < pad + n) : (e += 2) x[e] +%= shr(T, x[e - 1] +% x[e + 1], 1);
            } else {
                const k_low = splat(T, @as(f32, 1.230174104914001));
                const k_high = splat(T, @as(f32, 1.0 / 1.230174104914001));
                var e: usize = first(-pad, cas);
                while (e < 2 * pad + n) : (e += 2) x[e] *= k_low;
                e = first(-pad, odd);
                while (e < 2 * pad + n) : (e += 2) x[e] *= k_high;
                const steps = [4]struct { lo: isize, parity: u1, c: f32 }{
                    .{ .lo = -3, .parity = cas, .c = 0.443506852043971 },
                    .{ .lo = -2, .parity = odd, .c = 0.882911075530934 },
                    .{ .lo = -1, .parity = cas, .c = -0.052980118572961 },
                    .{ .lo = 0, .parity = odd, .c = -1.586134342059924 },
                };
                inline for (steps, 0..) |st, i| {
                    const c = splat(T, st.c);
                    const hi: isize = ni + 3 - @as(isize, i);
                    e = first(st.lo, st.parity);
                    const end: usize = @intCast(hi + pad);
                    while (e < end) : (e += 2) x[e] -= c * (x[e - 1] + x[e + 1]);
                }
            }
        }

        fn half(v: E) E {
            return if (reversible) @divTrunc(v, 2) else v * 0.5;
        }

        /// One row: `sn` low-pass samples followed by the high-pass ones.
        fn row(r: []E, sn_in: usize, cas: u1, x: []E) void {
            const n = r.len;
            if (n == 0) return;
            if (n == 1) {
                if (cas == 1) r[0] = half(r[0]);
                return;
            }
            const sn = @min(sn_in, n);
            const lo: usize = cas;
            const hi: usize = 1 - lo;
            var j: usize = 0;
            while (j < sn and lo + 2 * j < n) : (j += 1) x[pad + lo + 2 * j] = r[j];
            j = 0;
            while (sn + j < n and hi + 2 * j < n) : (j += 1) x[pad + hi + 2 * j] = r[sn + j];
            extend(E, x, n);
            lift(E, x, n, cas);
            @memcpy(r, x[pad..][0..n]);
        }

        const V = @Vector(lanes, E);

        fn load(s: []const E, m: usize) V {
            if (m == lanes) return s[0..lanes].*;
            var a: [lanes]E = @splat(0);
            @memcpy(a[0..m], s[0..m]);
            return a;
        }

        fn store(s: []E, m: usize, v: V) void {
            const a: [lanes]E = v;
            @memcpy(s[0..m], a[0..m]);
        }

        /// The columns of a w × n region, `lanes` at a time.
        fn columns(c: []E, stride: usize, w: usize, n: usize, sn_in: usize, cas: u1, x: []V) void {
            if (n == 0) return;
            const sn = @min(sn_in, n);
            var x0: usize = 0;
            while (x0 < w) : (x0 += lanes) {
                const m = @min(lanes, w - x0);
                if (n == 1) {
                    if (cas == 1) for (c[x0..][0..m]) |*v| {
                        v.* = half(v.*);
                    };
                    continue;
                }
                const lo: usize = cas;
                const hi: usize = 1 - lo;
                var j: usize = 0;
                while (j < sn and lo + 2 * j < n) : (j += 1) x[pad + lo + 2 * j] = load(c[j * stride + x0 ..], m);
                j = 0;
                while (sn + j < n and hi + 2 * j < n) : (j += 1) x[pad + hi + 2 * j] = load(c[(sn + j) * stride + x0 ..], m);
                extend(V, x, n);
                lift(V, x, n, cas);
                for (0..n) |k| store(c[k * stride + x0 ..], m, x[pad + k]);
            }
        }

        /// The inverse transform steps of resolutions 1 .. dres-1, in
        /// place.
        fn run(c: []E, stride: usize, res: []const Res, dres: u32, xs: []E, xv: []V) void {
            for (res[1..dres]) |rr| for (rr.ops) |op| {
                if (op.w == 0 or op.h == 0) continue;
                const base = @as(usize, op.y) * stride + op.x;
                if (op.split != .v) for (0..op.h) |y| row(c[base + y * stride ..][0..op.w], op.sn_x, op.cas_x, xs);
                if (op.split != .h) columns(c[base..], stride, op.w, op.h, op.sn_y, op.cas_y, xv);
            };
        }
    };
}

/// Synthesis of i64 (reversible) or f64 samples with any kernel (Part 2
/// Annexes G and H) and single sample overlap (Annex I.3).
fn Wide(comptime T: type) type {
    return struct {
        const reversible = T == i64;

        fn half(v: T) T {
            return if (reversible) @divTrunc(v, 2) else v * 0.5;
        }

        /// The sample that extended index e of an n-sample signal stands
        /// for (H.2.4): whole-sample symmetric, or constant per parity.
        fn extIndex(ws: bool, e: isize, n: usize) usize {
            const ni: isize = @intCast(n);
            if (e >= 0 and e < ni) return @intCast(e);
            if (ws) {
                const period = 2 * (ni - 1);
                var m = @mod(e, period);
                if (m >= ni) m = period - m;
                return @intCast(m);
            }
            if (e < 0) return if (@mod(e, 2) == 0) 0 else 1;
            return if (@mod(e - (ni - 1), 2) == 0) n - 1 else n - 2;
        }

        /// PSEO(i, lo, hi) of F-4.
        fn pseo(i: i64, lo: i64, hi: i64) i64 {
            if (hi - lo <= 1) return lo;
            const period = 2 * (hi - lo - 1);
            const m = @mod(i - lo, period);
            return lo + @min(m, period - m);
        }

        /// One line in sub-band order: `sn` low-pass samples, then the
        /// high-pass ones; the first sample is at index start. With dc != 0
        /// the SSO cells are dc samples wide. `x` has room for
        /// v.len + 2 * reach samples and `y` for v.len.
        fn line(k: *const Kernel, v: []T, sn_in: usize, start: u32, dc: u32, x: []T, y: []T) void {
            const n = v.len;
            if (n == 0) return;
            const cas: u1 = @intCast(start & 1);
            if (n == 1) {
                if (cas == 1) v[0] = half(v[0]);
                return;
            }
            const sn = @min(sn_in, n);
            const lo: usize = cas;
            const hi: usize = 1 - lo;
            var j: usize = 0;
            while (j < sn and lo + 2 * j < n) : (j += 1) y[lo + 2 * j] = v[j];
            j = 0;
            while (sn + j < n and hi + 2 * j < n) : (j += 1) y[hi + 2 * j] = v[sn + j];
            filter(k, y[0..n], start, dc, x);
            @memcpy(v, y[0..n]);
        }

        /// 1D_FILTR of Annexes G and H on interleaved samples.
        fn filter(k: *const Kernel, v: []T, start: u32, dc: u32, ext: []T) void {
            const n = v.len;
            const cas: u1 = @intCast(start & 1);
            if (!reversible) {
                const kk: f64 = k.k;
                for (v, 0..) |*s, i| s.* *= if ((i + cas) & 1 == 0) kk else 1 / kk;
            }
            if (dc != 0) return sso(k, v, start, dc);
            const r = k.reach;
            for (k.steps, 0..) |*st, j| {
                const m: u1 = k.minit ^ @as(u1, @truncate(j));
                @memcpy(ext[r..][0..n], v);
                for (0..r) |q| {
                    ext[r - 1 - q] = v[extIndex(k.ext_ws, -@as(isize, @intCast(q)) - 1, n)];
                    ext[r + n + q] = v[extIndex(k.ext_ws, @intCast(n + q), n)];
                }
                var i: usize = m ^ cas;
                while (i < n) : (i += 2) {
                    const at: isize = @intCast(r + i);
                    if (reversible) {
                        var sum: i64 = 0;
                        for (st.taps) |tp| sum +%= tp.ai *% ext[@intCast(at + tp.d)];
                        v[i] -%= (sum +% st.beta_i) >> st.eps;
                    } else {
                        var sum: f64 = 0;
                        for (st.taps) |tp| sum += tp.a * ext[@intCast(at + tp.d)];
                        v[i] -= sum;
                    }
                }
            }
        }

        /// 1D_FILTR_SSO (I.3.1.6): every sample is computed from its own
        /// cell, extended symmetrically at the cell's edges. Samples on
        /// the cell boundaries stay as they are (reversible, and odd
        /// positions), or at even positions undo the gain B_s / B_s-2
        /// that a constant signal gets at that step: the
        /// factors I-38 and I-45 show (I-13 as printed divides by B_s at
        /// every step, which the examples and the normalisation of G.2.1
        /// contradict).
        fn sso(k: *const Kernel, v: []T, start: u32, dc: u32) void {
            const n = v.len;
            const a0: i64 = start;
            const a1: i64 = a0 + @as(i64, @intCast(n));
            const ns = k.steps.len;
            var bs: [256]f64 = undefined;
            if (!reversible) {
                var p2: f64 = 1;
                var p1: f64 = 1;
                for (0..ns) |s| {
                    var sum: f64 = 0;
                    for (k.steps[ns - 1 - s].taps) |tp| sum += tp.a;
                    bs[s] = sum * p1 + p2;
                    p2 = p1;
                    p1 = bs[s];
                }
            }
            const dci: i64 = dc;
            for (k.steps, 0..) |*st, j| {
                const m: u1 = k.minit ^ @as(u1, @truncate(j));
                const s = ns - 1 - j;
                var i: usize = m ^ @as(u1, @intCast(start & 1));
                while (i < n) : (i += 2) {
                    const abs = a0 + @as(i64, @intCast(i));
                    if (@mod(abs, dci) == 0) {
                        // Cells of one sample make high-pass samples
                        // boundaries too; their gain B_s is about 0.
                        if (!reversible and @mod(abs, 2) == 0) {
                            const f = bs[s] / (if (s >= 2) bs[s - 2] else 1);
                            if (f != 0 and std.math.isFinite(f)) v[i] /= f;
                        }
                        continue;
                    }
                    const c0 = @divFloor(abs, dci) * dci;
                    const lo = @max(a0, c0);
                    const hi = @min(a1 - 1, c0 + dci) + 1;
                    if (reversible) {
                        var sum: i64 = 0;
                        for (st.taps) |tp| sum +%= tp.ai *% v[@intCast(pseo(abs + tp.d, lo, hi) - a0)];
                        v[i] -%= (sum +% st.beta_i) >> st.eps;
                    } else {
                        var sum: f64 = 0;
                        for (st.taps) |tp| sum += tp.a * v[@intCast(pseo(abs + tp.d, lo, hi) - a0)];
                        v[i] -= sum;
                    }
                }
            }
        }

        /// SSO cell size at decomposition level lev (I.3.1.1).
        fn cellSize(exp: u4, lev: u8) u32 {
            const e = @as(i32, exp) - (@as(i32, lev) - 1);
            return if (e <= 0) 1 else @as(u32, 1) << @intCast(e);
        }

        /// The inverse transform of a tile-component, in place.
        fn run(a: Allocator, tc: *TileComp) Allocator.Error!void {
            const c: []T = if (reversible) tc.coefs64 else floats64(tc.coefs64);
            const stride: usize = tc.w;
            const k = tc.kernel;
            const maxn: usize = @max(tc.w, tc.h);
            const x = try a.alloc(T, maxn + 2 * @as(usize, k.reach));
            const y = try a.alloc(T, maxn);
            const col = try a.alloc(T, maxn);
            const sso_on = tc.style.sso & 0x8000 != 0;
            const xc: u4 = @intCast(tc.style.sso & 15);
            const yc: u4 = @intCast(tc.style.sso >> 4 & 15);
            for (tc.res[1..tc.dres]) |rr| for (rr.ops) |op| {
                if (op.w == 0 or op.h == 0) continue;
                const base = @as(usize, op.y) * stride + op.x;
                if (op.split != .v) {
                    const dc: u32 = if (sso_on) cellSize(xc, op.lev) else 0;
                    for (0..op.h) |r| line(k, c[base + r * stride ..][0..op.w], op.sn_x, op.ax, dc, x, y);
                }
                if (op.split != .h) {
                    const dc: u32 = if (sso_on) cellSize(yc, op.lev) else 0;
                    for (0..op.w) |q| {
                        for (0..op.h) |r| col[r] = c[base + r * stride + q];
                        line(k, col[0..op.h], op.sn_y, op.ay, dc, x, y);
                        for (0..op.h) |r| c[base + r * stride + q] = col[r];
                    }
                }
            };
        }
    };
}

/// Samples visited by the inverse transform of a tile-component, weighted
/// by the kernel's taps, for the work budget.
fn synthesisWork(tc: *const TileComp) u64 {
    var n: u64 = 0;
    for (tc.res[1..tc.dres]) |rr| for (rr.ops) |op| {
        n += @as(u64, op.w) * op.h * (@as(u64, tc.kernel.taps) + tc.kernel.steps.len);
    };
    return n / 4;
}

// Tile decoding

/// A tile's bounds on the reference grid (B-7 to B-10; with TSSO the tiles
/// overlap by a sample, I-46 to I-49).
fn tileBounds(d: *const Decoder, p: u64, q: u64) [4]u32 {
    const s = d.siz;
    var b: [4]u64 = .{
        @max(s.tx0 + p * s.tw, s.x0),
        @max(s.ty0 + q * s.th, s.y0),
        @min(s.tx0 + (p + 1) * s.tw, s.x1),
        @min(s.ty0 + (q + 1) * s.th, s.y1),
    };
    if (d.tsso) |o| {
        b[0] = @max((s.tx0 + p * s.tw) -| (1 - @as(u64, o.h)), s.x0);
        b[1] = @max((s.ty0 + q * s.th) -| (1 - @as(u64, o.v)), s.y0);
        b[2] = @min(s.tx0 + (p + 1) * s.tw + o.h, s.x1);
        b[3] = @min(s.ty0 + (q + 1) * s.th + o.v, s.y1);
    }
    return .{ @intCast(b[0]), @intCast(b[1]), @intCast(b[2]), @intCast(b[3]) };
}

fn decodeTile(d: *Decoder, a: Allocator, index: u32, h: *TileHeader) (Allocator.Error || error{Skip})!void {
    const s = d.siz;
    const cod = h.params.cod orelse d.main.cod orelse return error.Skip;
    const p: u64 = index % s.ntx;
    const q: u64 = index / s.ntx;
    const tb = tileBounds(d, p, q);
    var t: Tile = .{
        .d = d,
        .a = a,
        .th = h,
        .x0 = tb[0],
        .y0 = tb[1],
        .x1 = tb[2],
        .y1 = tb[3],
        .cod = cod,
        .comps = try a.alloc(TileComp, s.comps.len),
        .pocs = if (h.params.pocs.items.len > 0) h.params.pocs.items else d.main.pocs.items,
        .body = undefined,
        .hdr = .{ .data = &.{} },
        .packed_headers = false,
    };
    defer t.chunks.deinit(d.gpa);
    defer t.pending.deinit(d.gpa);
    if (t.x0 >= t.x1 or t.y0 >= t.y1) return error.Skip;
    var nprec: u64 = 0;
    for (t.comps, 0..) |*tc, c| {
        const dec = (try d.decompFor(a, h, c)) orelse return error.Skip;
        const quant = d.quantFor(h, c) orelse return error.Skip;
        if (dec.spec.levels < d.reduce) return error.Skip;
        try t.initComp(tc, c, dec.style, quant, d.roiFor(h, c), dec.spec, dec.kernel, &nprec);
        tc.rois = try d.roisFor(a, h, c);
        tc.vms = d.vmsFor(h, c);
        try roiMask(d, a, tc);
    }

    t.body = .{ .data = try concat(a, h.parts.items, false) };
    if (h.ppt.items.len > 0) {
        t.packed_headers = true;
        var hdr: std.ArrayList(u8) = .empty;
        for (h.ppt.items) |part| try hdr.appendSlice(a, part);
        t.hdr = .{ .data = hdr.items };
    } else if (d.have_ppm) {
        t.packed_headers = true;
        t.hdr = .{ .data = try concat(a, h.parts.items, true) };
    }
    try t.readPackets();

    // Tier-1 and dequantisation.
    const data = t.body.data;
    for (t.comps) |*tc| {
        const top = tc.res[tc.dres - 1];
        tc.w = top.x1 - top.x0;
        tc.h = top.y1 - top.y0;
        const n = @as(usize, tc.w) * tc.h;
        tc.wide = wideCoefs(tc);
        if (tc.wide) {
            tc.coefs64 = try a.alloc(i64, n);
            @memset(tc.coefs64, 0);
        } else {
            tc.coefs = try a.alloc(i32, n);
            @memset(tc.coefs, 0);
        }
        const zx: i64 = tc.style.zx;
        const zy: i64 = tc.style.zy;
        for (tc.res[0..tc.dres]) |*res| {
            for (res.prec) |slot| {
                const prec = slot.p orelse continue;
                for (res.bands, prec.bands) |*band, *pb| {
                    for (0..pb.ny) |j| for (0..pb.nx) |i| {
                        const blk = &pb.blocks[j * pb.nx + i];
                        if (blk.first == no_chunk) continue;
                        if (d.work > d.budget) break;
                        // The code-block's part of the precinct (B.7, I.2.2).
                        const cx = pb.cx0 + @as(i64, @intCast(i));
                        const cy = pb.cy0 + @as(i64, @intCast(j));
                        const bx0: u32 = @intCast(@max(pb.x0, zx + cx * (@as(i64, 1) << band.cbw)));
                        const bx1: u32 = @intCast(@min(pb.x1, zx + (cx + 1) * (@as(i64, 1) << band.cbw)));
                        const by0: u32 = @intCast(@max(pb.y0, zy + cy * (@as(i64, 1) << band.cbh)));
                        const by1: u32 = @intCast(@min(pb.y1, zy + (cy + 1) * (@as(i64, 1) << band.cbh)));
                        if (bx0 >= bx1 or by0 >= by1) continue;
                        try decodeBlock(d, tc, band, &pb.quant, blk, bx0, by0, bx1, by1, data, t.chunks.items);
                    };
                }
            }
        }
        if (tc.vms) |*v| try visualMasking(d, a, tc, v);
    }

    // Inverse wavelet transforms.
    var maxdim: usize = 0;
    for (t.comps) |*tc| maxdim = @max(maxdim, tc.w, tc.h);
    const xs = try a.alloc(i32, maxdim + 8);
    const xv = try a.alloc(@Vector(lanes, i32), maxdim + 8);
    for (t.comps) |*tc| {
        if (tc.wide) {
            d.work += synthesisWork(tc);
            if (d.work > d.budget) return error.Skip;
            if (tc.kernel.reversible) try Wide(i64).run(a, tc) else try Wide(f64).run(a, tc);
        } else if (tc.kernel.reversible) {
            Synthesis(i32).run(tc.coefs, tc.w, tc.res, tc.dres, xs, xv);
        } else {
            Synthesis(f32).run(floats(tc.coefs), tc.w, tc.res, tc.dres, floats(xs), @ptrCast(xv));
        }
    }

    try components(d, a, &t, p, q);
}

/// Whether a tile-component needs i64 or f64 coefficients: kernels from
/// ATK marker segments, SSO, and samples or coefficients too deep for i32
/// and f32.
fn wideCoefs(tc: *const TileComp) bool {
    if (tc.kernel != &kernel_53 and tc.kernel != &kernel_97) return true;
    if (tc.style.sso & 0x8000 != 0 or tc.comp.prec > 16) return true;
    for (tc.res[0..tc.dres]) |res| for (res.bands) |b| {
        if (@as(u32, b.quant.mb) + tc.roi > 28) return true;
    };
    return false;
}

fn floats(s: []i32) []f32 {
    return @as([*]f32, @ptrCast(s.ptr))[0..s.len];
}

fn floats64(s: []i64) []f64 {
    return @as([*]f64, @ptrCast(s.ptr))[0..s.len];
}

/// The tile-parts' data, or their PPM packet headers, as one buffer.
fn concat(a: Allocator, parts: []const Part, ppm: bool) Allocator.Error![]const u8 {
    if (parts.len == 1) return if (ppm) parts[0].ppm orelse &.{} else parts[0].data;
    var out: std.ArrayList(u8) = .empty;
    for (parts) |part| try out.appendSlice(a, if (ppm) part.ppm orelse &.{} else part.data);
    return out.items;
}

// Part 2 regions of interest (Annex L) and visual masking (Annex E)

/// The ROI masks of L.3 for a tile-component at full resolution: each
/// region's mask on the reference grid (L-9, L-10), spread through the
/// lifting steps of the decomposition in the order of analysis (L-11,
/// L-13), then per coefficient the largest scaling value of the regions
/// that need it.
fn roiMask(d: *Decoder, a: Allocator, tc: *TileComp) (Allocator.Error || error{Skip})!void {
    for (tc.rois) |r| tc.roimax = @max(tc.roimax, @min(r.shift, 37));
    const w0: usize = tc.x1 - tc.x0;
    const h0: usize = tc.y1 - tc.y0;
    const n = w0 * h0;
    if (tc.rois.len == 0 or n == 0 or n > 4 * d.opts.max_samples) return;
    d.work += n * tc.rois.len * (@as(u64, tc.kernel.taps) + 4) / 2;
    if (d.work > d.budget) return error.Skip;
    const out = try a.alloc(u8, n);
    @memset(out, 0);
    const m = try a.alloc(u8, n);
    const line = try a.alloc(u8, @max(w0, h0));
    const tmp = try a.alloc(u8, @max(w0, h0));
    const sso_on = tc.style.sso & 0x8000 != 0;
    const xc: u4 = @intCast(tc.style.sso & 15);
    const yc: u4 = @intCast(tc.style.sso >> 4 & 15);
    for (tc.rois) |roi| {
        for (0..h0) |y| for (0..w0) |x| {
            const gx: i64 = (@as(i64, tc.x0) + @as(i64, @intCast(x))) * tc.comp.dx;
            const gy: i64 = (@as(i64, tc.y0) + @as(i64, @intCast(y))) * tc.comp.dy;
            const inside = if (roi.ellipse) blk: {
                // (ex/xb)² + (ey/yb)² ≤ 1 in integers: each product is
                // below 2^64, each square below 2^128.
                const ex = @abs(gx - roi.xa);
                const ey = @abs(gy - roi.ya);
                if (ex > roi.xb or ey > roi.yb) break :blk false;
                const p: u128 = @as(u128, roi.yb) * ex;
                const q: u128 = @as(u128, roi.xb) * ey;
                const r: u128 = @as(u128, roi.xb) * roi.yb;
                break :blk p * p +| q * q <= r * r;
            } else gx >= roi.xa and gx < @as(i64, roi.xa) + roi.xb and gy >= roi.ya and gy < @as(i64, roi.ya) + roi.yb;
            m[y * w0 + x] = @intFromBool(inside);
        };
        var r = tc.nres;
        while (r > 1) {
            r -= 1;
            const ops = tc.res[r].ops;
            var i = ops.len;
            while (i > 0) {
                i -= 1;
                const op = ops[i];
                if (op.w == 0 or op.h == 0) continue;
                const base = @as(usize, op.y) * w0 + op.x;
                if (op.split != .h) {
                    const dc: u32 = if (sso_on) Wide(i64).cellSize(yc, op.lev) else 0;
                    for (0..op.w) |q| {
                        for (0..op.h) |k| line[k] = m[base + k * w0 + q];
                        spread(tc.kernel, line[0..op.h], op.sn_y, op.ay, dc, tmp);
                        for (0..op.h) |k| m[base + k * w0 + q] = line[k];
                    }
                }
                if (op.split != .v) {
                    const dc: u32 = if (sso_on) Wide(i64).cellSize(xc, op.lev) else 0;
                    for (0..op.h) |k| spread(tc.kernel, m[base + k * w0 ..][0..op.w], op.sn_x, op.ax, dc, tmp);
                }
            }
        }
        for (out, m) |*o, v| {
            if (v != 0) o.* = @max(o.*, @min(roi.shift, 37));
        }
    }
    tc.roimap = out;
    tc.w0 = @intCast(w0);
}

/// One line of an ROI mask through the analysis lifting steps (L-11):
/// a needed sample needs the samples its update reads. Then the low-pass
/// samples go first, as in the sub-band layout.
fn spread(k: *const Kernel, v: []u8, sn: usize, start: u32, dc: u32, tmp: []u8) void {
    const n = v.len;
    if (n < 2) return;
    const cas: u1 = @intCast(start & 1);
    const a0: i64 = start;
    var j = k.steps.len;
    while (j > 0) {
        j -= 1;
        const m: u1 = k.minit ^ @as(u1, @truncate(j));
        var i: usize = m ^ cas;
        while (i < n) : (i += 2) {
            if (v[i] == 0) continue;
            const abs = a0 + @as(i64, @intCast(i));
            if (dc != 0) {
                const dci: i64 = dc;
                if (@mod(abs, dci) == 0) continue;
                const c0 = @divFloor(abs, dci) * dci;
                const lo = @max(a0, c0);
                const hi = @min(a0 + @as(i64, @intCast(n)) - 1, c0 + dci) + 1;
                for (k.steps[j].taps) |tp| v[@intCast(Wide(i64).pseo(abs + tp.d, lo, hi) - a0)] = 1;
            } else {
                for (k.steps[j].taps) |tp| v[Wide(i64).extIndex(k.ext_ws, @as(isize, @intCast(i)) + tp.d, n)] = 1;
            }
        }
    }
    // Deinterleave.
    var lo: usize = 0;
    var hi: usize = sn;
    for (v, 0..) |x, i| {
        if ((i + cas) & 1 == 0) {
            if (lo < n) tmp[lo] = x;
            lo += 1;
        } else {
            if (hi < n) tmp[hi] = x;
            hi += 1;
        }
    }
    @memcpy(v, tmp[0..n]);
}

/// s_max - s_min and s_min of each code-block in a precinct (L.1).
fn roiShifts(tc: *const TileComp, band: *const Band, pb: *PrecBand) void {
    const zx: i64 = tc.style.zx;
    const zy: i64 = tc.style.zy;
    for (0..pb.ny) |j| for (0..pb.nx) |i| {
        const cx = pb.cx0 + @as(i64, @intCast(i));
        const cy = pb.cy0 + @as(i64, @intCast(j));
        const bx0: u32 = @intCast(@max(pb.x0, zx + cx * (@as(i64, 1) << band.cbw)));
        const bx1: u32 = @intCast(@min(pb.x1, zx + (cx + 1) * (@as(i64, 1) << band.cbw)));
        const by0: u32 = @intCast(@max(pb.y0, zy + cy * (@as(i64, 1) << band.cbh)));
        const by1: u32 = @intCast(@min(pb.y1, zy + (cy + 1) * (@as(i64, 1) << band.cbh)));
        if (bx0 >= bx1 or by0 >= by1) continue;
        var lo: u8 = 255;
        var hi: u8 = 0;
        for (by0..by1) |y| {
            const row = tc.roimap[(band.yoff + (y - band.y0)) * @as(usize, tc.w0) + band.xoff + (bx0 - band.x0) ..][0 .. bx1 - bx0];
            for (row) |v| {
                lo = @min(lo, v);
                hi = @max(hi, v);
            }
        }
        const blk = &pb.blocks[j * pb.nx + i];
        blk.smin = lo;
        blk.sblock = hi - lo;
    };
}

/// Visual masking (E.3): E-4 in raster order over each sub-band of a
/// resolution at or above minlevel, with the causal neighbourhood's
/// x̂ values (E-5, E-6). Irreversible kernels only: reversible ones have
/// no quantisation step to mask.
fn visualMasking(d: *Decoder, a: Allocator, tc: *TileComp, v: *const Vms) (Allocator.Error || error{Skip})!void {
    if (tc.kernel.reversible) return;
    const coefs: []f64 = if (tc.wide) floats64(tc.coefs64) else &.{};
    const narrow: []f32 = if (tc.wide) &.{} else floats(tc.coefs);
    const an = std.math.pow(f64, 1000.0 / std.math.ldexp(@as(f64, 1), @as(i32, tc.comp.prec) - 1), v.beta);
    const win: usize = v.win;
    const inv_alpha = 1 / v.alpha;
    for (tc.res[0..tc.dres], 0..) |*res, r| {
        if (r < v.minlevel) continue;
        for (res.bands) |*band| {
            const bw: usize = band.x1 - band.x0;
            const bh: usize = band.y1 - band.y0;
            if (bw == 0 or bh == 0) continue;
            d.work += bw * bh * (win * (2 * win + 1) + win + 4) / 4;
            if (d.work > d.budget) return error.Skip;
            const nb = try a.alloc(f64, bw * bh);
            const g = std.math.ldexp(@as(f64, 1), band.gain);
            const step: f64 = band.quant.step;
            const mb: u32 = band.quant.mb;
            const keep: u64 = if (v.bits >= mb) std.math.maxInt(u64) else ~((@as(u64, 1) << @intCast(@min(mb - v.bits, 63))) - 1);
            const cw: i64 = @as(i64, 1) << band.cbw;
            const ch: i64 = @as(i64, 1) << band.cbh;
            for (0..bh) |y| for (0..bw) |x| {
                // The causal neighbourhood, within the sub-band and, when
                // asked, the code-block.
                var xl = x -| win;
                var xr = @min(x + win, bw - 1);
                var yt = y -| win;
                if (v.block_bounds) {
                    const ax: i64 = @as(i64, band.x0) + @as(i64, @intCast(x)) - tc.style.zx;
                    const ay: i64 = @as(i64, band.y0) + @as(i64, @intCast(y)) - tc.style.zy;
                    const cx0 = @divFloor(ax, cw) * cw + tc.style.zx - band.x0;
                    const cy0 = @divFloor(ay, ch) * ch + tc.style.zy - band.y0;
                    xl = @max(xl, @as(usize, @intCast(@max(cx0, 0))));
                    xr = @min(xr, @as(usize, @intCast(@max(cx0 + cw - 1, 0))));
                    yt = @max(yt, @as(usize, @intCast(@max(cy0, 0))));
                }
                var sum: f64 = 0;
                var phi: usize = 0;
                for (yt..y) |yy| {
                    for (nb[yy * bw + xl ..][0 .. xr - xl + 1]) |e| sum += e;
                    phi += xr - xl + 1;
                }
                for (nb[y * bw + xl ..][0 .. x - xl]) |e| sum += e;
                phi += x - xl;
                const factor = 1 + (if (phi > 0) an * sum / @as(f64, @floatFromInt(phi)) else 0);
                const at = (band.yoff + y) * tc.w + band.xoff + x;
                const z: f64 = if (tc.wide) coefs[at] else narrow[at];
                const mag = std.math.pow(f64, @abs(z) / g * factor, inv_alpha) * g;
                const out = if (z < 0) -mag else mag;
                if (tc.wide) coefs[at] = out else narrow[at] = @floatCast(out);
                const qi: u64 = @intFromFloat(@min(@floor(@abs(z) / step), 0x1p62));
                const qh: f64 = @floatFromInt(qi & keep);
                const xh = std.math.pow(f64, qh * step / g * factor, inv_alpha) * g;
                nb[y * bw + x] = std.math.pow(f64, xh / g, v.beta);
            };
        }
    }
}

// Component transforms and output

/// A tile's samples of a component during the component transforms, at
/// (x0, y0) in the component's coordinates at the decoded resolution.
const Samples = struct { v: []f64, x0: u32, y0: u32, w: u32, h: u32 };

/// An output component of the image: a codestream component, or with
/// Part 2 component transforms one that CBD describes (J.2).
const Out = struct {
    dx: u8,
    dy: u8,
    /// Depth after the component transform, and after the non-linearity
    /// (Annex K).
    before: Depth,
    depth: Depth,
};

/// The part of the plane a tile writes: its own samples, less those a
/// neighbour overlapping it under TSSO wins (I.4.3).
const Window = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

fn window(d: *const Decoder, p: u64, q: u64, dx: u8, dy: u8) Window {
    const r = d.reduce;
    const tb = tileBounds(d, p, q);
    var w: Window = .{
        .x0 = @intCast(ceilShr(ceilDiv(tb[0], dx), r)),
        .y0 = @intCast(ceilShr(ceilDiv(tb[1], dy), r)),
        .x1 = @intCast(ceilShr(ceilDiv(tb[2], dx), r)),
        .y1 = @intCast(ceilShr(ceilDiv(tb[3], dy), r)),
    };
    const o = d.tsso orelse return w;
    if (o.h == 0 and p > 0) {
        w.x0 = @max(w.x0, @as(u32, @intCast(ceilShr(ceilDiv(tileBounds(d, p - 1, q)[2], dx), r))));
    } else if (o.h == 1 and p + 1 < d.siz.ntx) {
        w.x1 = @min(w.x1, @as(u32, @intCast(ceilShr(ceilDiv(tileBounds(d, p + 1, q)[0], dx), r))));
    }
    if (o.v == 0 and q > 0) {
        w.y0 = @max(w.y0, @as(u32, @intCast(ceilShr(ceilDiv(tileBounds(d, p, q - 1)[3], dy), r))));
    } else if (o.v == 1 and q + 1 < d.siz.nty) {
        w.y1 = @min(w.y1, @as(u32, @intCast(ceilShr(ceilDiv(tileBounds(d, p, q + 1)[1], dy), r))));
    }
    return w;
}

/// The component transforms (Part 1 Annex G, Part 2 Annex J), DC offsets
/// (Part 2 Annex B) and non-linearities (Annex K) of a tile, into the
/// output planes.
fn components(d: *Decoder, a: Allocator, t: *Tile, p: u64, q: u64) (Allocator.Error || error{Skip})!void {
    const h = t.th;
    const cod = t.cod;
    const mco: ?[]const u8 = if (cod.mct & 6 != 0) h.params.mco orelse d.main.mco else null;
    const dco = h.params.dco orelse d.main.dco;
    var simple = mco == null and dco == null and !d.nlt and d.outs.len == t.comps.len;
    if (simple) for (t.comps, d.outs) |*tc, o| {
        // Component bit depths (CBD) may differ from the codestream's.
        simple = simple and !tc.wide and tc.comp.prec <= 16 and o.depth.prec == tc.comp.prec and o.depth.signed == tc.comp.signed;
    };
    if (simple) return simpleOutput(d, t, p, q);

    var cur = try a.alloc(?Samples, t.comps.len);
    for (t.comps, cur) |*tc, *o| o.* = try samplesOf(a, tc);
    if (mco) |stages| {
        var total: u64 = 0;
        for (stages, 0..) |idx, k| {
            const colls = (try h.params.collections(a, idx)) orelse (try d.main.collections(a, idx)) orelse continue;
            cur = try mctStage(d, a, h, cur, colls, if (k + 1 == stages.len) d.outs.len else 0, &total);
        }
    } else if (cod.mct & 1 != 0 and t.comps.len >= 3) {
        const c = t.comps[0..3];
        const rev = c[0].kernel.reversible;
        if (c[1].kernel.reversible == rev and c[2].kernel.reversible == rev) part1Mct(cur[0..3], rev);
    }

    for (d.outs, 0..) |out, n| {
        const smp = (if (n < cur.len) cur[n] else null) orelse continue;
        var off: f64 = 0;
        if (mco == null and dco != null) {
            if (n < dco.?.len) off = dco.?[n];
        } else if (!out.before.signed) off = std.math.ldexp(@as(f64, 1), out.before.prec - 1);
        const nlt = d.nltFor(h, n);
        const w = window(d, p, q, out.dx, out.dy);
        const plane = d.planes[n];
        const pw = d.plane_w[n];
        const px0: u32 = @intCast(ceilShr(ceilDiv(d.siz.x0, out.dx), d.reduce));
        const py0: u32 = @intCast(ceilShr(ceilDiv(d.siz.y0, out.dy), d.reduce));
        const x0 = @max(w.x0, smp.x0);
        const y0 = @max(w.y0, smp.y0);
        const x1 = @min(w.x1, smp.x0 + smp.w, px0 + pw);
        const y1 = @min(w.y1, smp.y0 + smp.h, py0 + d.plane_h[n]);
        if (x0 >= x1 or y0 >= y1 or x0 < px0 or y0 < py0) continue;
        for (y0..y1) |y| {
            const src = smp.v[(y - smp.y0) * smp.w ..];
            const dst = plane[(y - py0) * pw ..];
            for (x0..x1) |x| {
                var v = src[x - smp.x0] + off;
                if (nlt) |nl| v = nonLinear(nl, v, out.before, out.depth);
                dst[x - px0] = toPlane(v, out.depth);
            }
        }
    }
}

/// A sample at `depth` as the unsigned 16-bit value the planes hold.
fn toPlane(v: f64, dep: Depth) u16 {
    const p: u6 = @intCast(dep.prec);
    const half = std.math.ldexp(@as(f64, 1), p - 1);
    const lo: f64 = if (dep.signed) -half else 0;
    const hi: f64 = (if (dep.signed) half else 2 * half) - 1;
    const r = std.math.clamp(if (std.math.isNan(v)) 0 else @round(v), lo, hi);
    var u: u64 = @intFromFloat(if (dep.signed) r + half else r);
    if (p > 16) u = @min((u + (@as(u64, 1) << (p - 17))) >> (p - 16), 0xFFFF);
    return @intCast(u);
}

/// Part 1's DC level shift and component transforms, straight from the
/// coefficients: the usual case.
fn simpleOutput(d: *Decoder, t: *Tile, p: u64, q: u64) void {
    const s = d.siz;
    if (t.cod.mct & 1 != 0 and t.comps.len >= 3) {
        const c = t.comps[0..3];
        const same = c[1].w == c[0].w and c[2].w == c[0].w and c[1].h == c[0].h and c[2].h == c[0].h and
            c[1].kernel.reversible == c[0].kernel.reversible and c[2].kernel.reversible == c[0].kernel.reversible;
        if (same and c[0].kernel.reversible) {
            for (c[0].coefs, c[1].coefs, c[2].coefs) |*y, *u, *v| {
                const g = y.* -% ((u.* +% v.*) >> 2);
                y.* = v.* +% g;
                v.* = u.* +% g;
                u.* = g;
            }
        } else if (same) {
            for (floats(c[0].coefs), floats(c[1].coefs), floats(c[2].coefs)) |*y, *u, *v| {
                const r = y.* + 1.402 * v.*;
                const g = y.* - 0.34413 * u.* - 0.71414 * v.*;
                const b = y.* + 1.772 * u.*;
                y.* = r;
                u.* = g;
                v.* = b;
            }
        }
    }
    for (t.comps, 0..) |*tc, ci| {
        const comp = tc.comp;
        const prec: u5 = @intCast(comp.prec);
        const mid: i32 = @as(i32, 1) << (prec - 1);
        const lo: i32 = if (comp.signed) -mid else 0;
        const hi: i32 = if (comp.signed) mid - 1 else 2 * mid - 1;
        const shift: i32 = if (comp.signed) 0 else mid;
        const offset: i32 = if (comp.signed) mid else 0;
        const top = tc.res[tc.dres - 1];
        const px0: u32 = @intCast(ceilShr(ceilDiv(s.x0, comp.dx), d.reduce));
        const py0: u32 = @intCast(ceilShr(ceilDiv(s.y0, comp.dy), d.reduce));
        const w = window(d, p, q, comp.dx, comp.dy);
        const x0 = @max(w.x0, top.x0);
        const y0 = @max(w.y0, top.y0);
        const x1 = @min(w.x1, top.x1);
        const y1 = @min(w.y1, top.y1);
        if (x0 >= x1 or y0 >= y1) continue;
        const pw = d.plane_w[ci];
        const plane = d.planes[ci];
        for (y0..y1) |y| {
            const dst = plane[(y - py0) * pw + (x0 - px0) ..][0 .. x1 - x0];
            const src = tc.coefs[(y - top.y0) * tc.w + (x0 - top.x0) ..][0 .. x1 - x0];
            if (tc.kernel.reversible) {
                for (src, dst) |v, *o| o.* = @intCast(std.math.clamp(v +| shift, lo, hi) + offset);
            } else {
                for (floats(src), dst) |f, *o| {
                    const r: i32 = if (f > -1e9 and f < 1e9) @intFromFloat(@round(f)) else 0;
                    o.* = @intCast(std.math.clamp(r + shift, lo, hi) + offset);
                }
            }
        }
    }
}

fn samplesOf(a: Allocator, tc: *const TileComp) Allocator.Error!Samples {
    const top = tc.res[tc.dres - 1];
    const v = try a.alloc(f64, @as(usize, tc.w) * tc.h);
    if (tc.wide and tc.kernel.reversible) {
        for (v, tc.coefs64) |*o, x| o.* = @floatFromInt(x);
    } else if (tc.wide) {
        for (v, floats64(tc.coefs64)) |*o, x| o.* = x;
    } else if (tc.kernel.reversible) {
        for (v, tc.coefs) |*o, x| o.* = @floatFromInt(x);
    } else {
        for (v, floats(tc.coefs)) |*o, x| o.* = x;
    }
    return .{ .v = v, .x0 = top.x0, .y0 = top.y0, .w = tc.w, .h = tc.h };
}

fn int(v: f64) i64 {
    return std.math.lossyCast(i64, @round(v));
}

/// @divFloor for the integer component transforms, whose array values a
/// file can drive to any i64: a zero divisor gives 0 and minInt / -1
/// wraps, instead of trapping.
fn divFloorWrap(n: i64, m: i64) i64 {
    if (m == 0) return 0;
    if (m == -1) return 0 -% n;
    return @divFloor(n, m);
}

/// Part 1's RCT or ICT (G.2, G.3) on f64 samples.
fn part1Mct(c: []?Samples, reversible: bool) void {
    const y = c[0] orelse return;
    const u = c[1] orelse return;
    const v = c[2] orelse return;
    if (u.v.len != y.v.len or v.v.len != y.v.len) return;
    for (y.v, u.v, v.v) |*a, *b, *e| {
        if (reversible) {
            const g = int(a.*) -% (int(b.*) +% int(e.*) >> 2);
            a.* = @floatFromInt(int(e.*) +% g);
            e.* = @floatFromInt(int(b.*) +% g);
            b.* = @floatFromInt(g);
        } else {
            const r = a.* + 1.402 * e.*;
            const g = a.* - 0.34413 * b.* - 0.71414 * e.*;
            const bl = a.* + 1.772 * b.*;
            a.* = r;
            b.* = g;
            e.* = bl;
        }
    }
}

/// One stage of the multiple component transform (J.2.2): the component
/// collections of an MCC marker segment, from intermediate components
/// `cur` to the next ones. Null components are zero (J.2.3.1).
fn mctStage(d: *Decoder, a: Allocator, h: *const TileHeader, cur: []const ?Samples, colls: []const Collection, min_out: usize, total: *u64) (Allocator.Error || error{Skip})![]?Samples {
    var n: usize = min_out;
    for (colls) |cl| for (cl.outputs) |o| {
        n = @max(n, @as(usize, o) + 1);
    };
    const next = try a.alloc(?Samples, n);
    @memset(next, null);
    for (colls) |*cl| {
        const g: Samples = for (cl.inputs) |i| {
            if (i < cur.len) if (cur[i]) |sm| break sm;
        } else continue;
        const len = g.v.len;
        total.* += len * cl.outputs.len;
        if (total.* > 2 * d.opts.max_samples) return error.Skip;
        d.work += len * cl.inputs.len * cl.outputs.len / 4;
        if (d.work > d.budget) return error.Skip;
        var zeros: []const f64 = &.{};
        const ins = try a.alloc([]const f64, cl.inputs.len);
        for (cl.inputs, ins) |i, *in| {
            const ok = i < cur.len and cur[i] != null and cur[i].?.w == g.w and cur[i].?.h == g.h;
            if (ok) {
                in.* = cur[i].?.v;
            } else {
                if (zeros.len == 0) {
                    const z = try a.alloc(f64, len);
                    @memset(z, 0);
                    zeros = z;
                }
                in.* = zeros;
            }
        }
        const outs = try a.alloc([]f64, cl.outputs.len);
        for (outs) |*o| o.* = try a.alloc(f64, len);
        switch (cl.kind) {
            3 => try waveletMct(d, a, h, cl, ins, outs),
            else => try arrayMct(d, a, h, cl, ins, outs),
        }
        for (cl.outputs, outs) |o, v| next[o] = .{ .v = v, .x0 = g.x0, .y0 = g.y0, .w = g.w, .h = g.h };
    }
    return next;
}

/// The array-based transforms of J.3.1: decorrelation and dependency,
/// irreversible and reversible.
fn arrayMct(d: *const Decoder, a: Allocator, h: *const TileHeader, cl: *const Collection, ins: []const []const f64, outs: [][]f64) Allocator.Error!void {
    const nin = ins.len;
    const nout = outs.len;
    const kind: u2 = if (cl.kind == 0) 0 else 1;
    const t: []const f64 = if (cl.matrix == 0) &.{} else h.params.array(cl.matrix, kind) orelse d.main.array(cl.matrix, kind) orelse &.{};
    const off: []const f64 = if (cl.offset == 0) &.{} else h.params.array(cl.offset, 2) orelse d.main.array(cl.offset, 2) orelse &.{};
    const at = struct {
        fn f(s: []const f64, i: usize) f64 {
            return if (i < s.len) s[i] else 0;
        }
    }.f;
    const len = if (nin > 0) ins[0].len else 0;
    const n = @min(nin, nout);
    const pv = try a.alloc(i64, n + 1);
    const wv = try a.alloc(f64, nout);
    for (0..len) |x| {
        if (cl.kind == 1 and !cl.reversible) {
            // J-2: W = T C + o; the identity without an array.
            for (0..nout) |i| {
                var sum = at(off, i);
                if (cl.matrix == 0) {
                    if (i < nin) sum += ins[i][x];
                } else for (0..nin) |j| {
                    sum += at(t, i * nin + j) * ins[j][x];
                }
                wv[i] = sum;
            }
        } else if (cl.kind == 1) {
            // J-4 to J-6: N + 1 single element steps; N = M.
            for (0..n) |i| pv[i] = int(ins[i][x]);
            if (cl.matrix != 0 and n > 0) {
                for (0..n + 1) |l| {
                    const col = if (l < n) n - 1 - l else n - 1;
                    const td = int(at(t, l * n + col));
                    if (td == 0) continue;
                    var sum: i64 = 0;
                    for (0..n) |i| {
                        if (i != col) sum +%= int(at(t, l * n + i)) *% pv[i];
                    }
                    // 2 td wraps to 0 for td = minInt.
                    const fl = divFloorWrap(2 *% sum +% td, 2 *% td);
                    if (l < n) {
                        pv[col] = pv[col] -% fl;
                    } else {
                        pv[col] = std.math.sign(td) *% (pv[col] -% fl);
                    }
                }
            }
            for (0..nout) |i| wv[i] = (if (i < n) @as(f64, @floatFromInt(pv[i])) else 0) + at(off, i);
        } else if (!cl.reversible) {
            // J-11, J-12: W_j = sum t_ji W_i + C_j + o_j.
            for (0..nout) |j| {
                var sum = (if (j < nin) ins[j][x] else 0) + at(off, j);
                if (cl.matrix != 0) for (0..j) |i| {
                    sum += at(t, j * (j - 1) / 2 + i) * wv[i];
                };
                wv[j] = sum;
            }
        } else {
            // J-14, J-15, with t_jj scaling the partial sums.
            for (0..nout) |j| {
                const y = (if (j < nin) int(ins[j][x]) else 0) +% int(at(off, j));
                if (j == 0 or cl.matrix == 0) {
                    pv[@min(j, n)] = y;
                    wv[j] = @floatFromInt(y);
                    continue;
                }
                const row = j * (j + 1) / 2 - 1;
                const tjj = int(at(t, row + j));
                var sum: i64 = @divFloor(tjj, 2);
                for (0..j) |i| sum +%= int(at(t, row + i)) *% int(wv[i]);
                const v = divFloorWrap(sum, tjj) +% y;
                wv[j] = @floatFromInt(v);
            }
        }
        for (outs, wv) |o, v| o[x] = v;
    }
}

/// The wavelet-based transform of J.3.2: at each sample position the
/// collection's components are the sub-bands of a one-dimensional
/// decomposition over [Omcc, Omcc + M).
fn waveletMct(d: *Decoder, a: Allocator, h: *const TileHeader, cl: *const Collection, ins: []const []const f64, outs: [][]f64) (Allocator.Error || error{Skip})!void {
    const m = outs.len;
    if (ins.len != m or m == 0) return error.Skip;
    const k: *const Kernel = switch (cl.matrix) {
        0 => &kernel_97,
        1 => &kernel_53,
        else => h.params.kernel(cl.matrix) orelse d.main.kernel(cl.matrix) orelse return error.Skip,
    };
    const off: []const f64 = if (cl.offset == 0) &.{} else h.params.array(cl.offset, 2) orelse d.main.array(cl.offset, 2) orelse &.{};
    const levels: u6 = @intCast(@min(cl.levels, 32));
    const o0: u64 = cl.origin;
    const o1: u64 = o0 + m;
    const len = ins[0].len;
    d.work += len * m * (@as(u64, k.taps) + 1) / 4;
    if (d.work > d.budget) return error.Skip;
    const x = try a.alloc(i64, m + 2 * @as(usize, k.reach));
    const y = try a.alloc(i64, m);
    const v = try a.alloc(i64, m);
    for (0..len) |px| {
        for (v, ins) |*e, in| e.* = if (k.reversible) int(in[px]) else @bitCast(in[px]);
        // The low-pass part grows level by level, the high-pass bands
        // following it in the order of J.3.2.1.
        var lev: u6 = levels;
        var nl: usize = ceilShr(o1, lev) - ceilShr(o0, lev);
        while (lev > 0) : (lev -= 1) {
            const first = ceilShr(o0, lev - 1);
            const n: usize = ceilShr(o1, lev - 1) - first;
            const sig = v[0..n];
            if (k.reversible) {
                Wide(i64).line(k, sig, nl, @intCast(first), 0, x, y);
            } else {
                Wide(f64).line(k, floats64(sig), nl, @intCast(first), 0, floats64(x), floats64(y));
            }
            nl = n;
        }
        for (outs, v, 0..) |o, e, j| o[px] = (if (k.reversible) @as(f64, @floatFromInt(e)) else @as(f64, @bitCast(e))) + (if (j < off.len) off[j] else 0);
    }
}

/// The reverse non-linearity of Annex K for a sample of depth `by`, giving
/// one of depth `bz`.
fn nonLinear(n: *const Nlt, v: f64, by: Depth, bz: Depth) f64 {
    const ly = std.math.ldexp(@as(f64, 1), by.prec);
    const lz = std.math.ldexp(@as(f64, 1), bz.prec);
    switch (n.typ) {
        1 => {
            // K-2 on normalised values (K-3).
            const fy = if (by.signed) ly / 2 - 1 else ly - 1;
            const fz = if (bz.signed) lz / 2 - 1 else lz - 1;
            const yv = v / fy;
            const z = if (yv > n.t)
                std.math.pow(f64, (yv + n.gb) / n.ga, 1 / n.e)
            else if (yv < -n.t)
                -std.math.pow(f64, (-yv + n.gb) / n.ga, 1 / n.e)
            else
                yv / n.s;
            return z * fz;
        },
        2, 4 => {
            // K-6 to K-9.
            // parseNlt keeps dmin < dmax; @min and @max cannot trap anyway.
            const ynorm = @max(n.dmin, @min((if (by.signed) v + ly / 2 else v) / (ly - 1), n.dmax));
            const pts = n.lut.len;
            const delta = (n.dmax - n.dmin) / @as(f64, @floatFromInt(pts - 1));
            const kf = @floor((ynorm - n.dmin) / delta);
            const k: usize = @intFromFloat(std.math.clamp(kf, 0, @as(f64, @floatFromInt(pts - 2))));
            const dk = n.dmin + @as(f64, @floatFromInt(k)) * delta;
            const z = n.lut[k] + (ynorm - dk) / delta * (n.lut[k + 1] - n.lut[k]);
            var out = if (bz.signed) z * (lz - 1) - lz / 2 else z * (lz - 1);
            if (n.typ == 4 and bz.signed) {
                out = @round(out);
                if (out < 0) out = -out - lz / 2 - 1;
            }
            return out;
        },
        3 => {
            // Two's complement to sign-magnitude ordering and back.
            if (by.signed and v < 0) return -@round(v) - ly / 2 - 1;
            return v;
        },
        else => return v,
    }
}

// Output

/// A channel of the output: an output component, or a palette column
/// indexed by one.
const Source = struct {
    comp: usize,
    /// Palette column values, already unsigned and at most 16 bits.
    lut: ?[]const u32 = null,
    /// Precision of the values (at most 16), and of the channel itself.
    prec: u8,
    full: u8,
    signed: bool,
};

fn assemble(gpa: Allocator, d: *Decoder, jp2: *const Jp2) Error!Image {
    const size = d.reducedSize(d.reduce);
    const width: u32 = @intCast(size[0]);
    const height: u32 = @intCast(size[1]);
    const outs = d.outs;
    const a = d.arena;

    // Channels: the components, or what the component mapping box makes
    // of them through the palette.
    var srcs: std.ArrayList(Source) = .empty;
    if (if (d.opts.palette) jp2.cmap else null) |cmap| {
        for (cmap) |e| {
            if (e.comp >= outs.len) continue;
            if (e.palette) {
                const pal = jp2.palette orelse continue;
                if (e.column >= pal.columns) continue;
                const bits = pal.bits[e.column];
                const lut = try a.alloc(u32, pal.entries);
                for (lut, 0..) |*v, i| {
                    var raw = pal.values[i * pal.columns + e.column];
                    if (pal.signed[e.column]) raw ^= @as(u64, 1) << @intCast(bits - 1);
                    v.* = @intCast(if (bits > 16) raw >> @intCast(bits - 16) else raw);
                }
                try srcs.append(a, .{ .comp = e.comp, .lut = lut, .prec = @min(bits, 16), .full = bits, .signed = pal.signed[e.column] });
            } else {
                const dep = outs[e.comp].depth;
                try srcs.append(a, .{ .comp = e.comp, .prec = @min(dep.prec, 16), .full = dep.prec, .signed = dep.signed });
            }
        }
    }
    if (srcs.items.len == 0) {
        for (outs, 0..) |o, i| try srcs.append(a, .{ .comp = i, .prec = @min(o.depth.prec, 16), .full = o.depth.prec, .signed = o.depth.signed });
    }
    const nsrc = srcs.items.len;
    const src = srcs.items;

    // Channel definitions or an opacity box: colour channels by
    // association, and opacity, straight, premultiplied or keyed.
    var sel: std.ArrayList(usize) = .empty;
    var alpha: Alpha = .none;
    var alpha_src: usize = 0;
    var key: ?[]const u32 = null;
    if (jp2.opacity) |o| {
        if (o.typ < 2 and nsrc >= 2) {
            alpha = if (o.typ == 1) .premultiplied else .straight;
            alpha_src = nsrc - 1;
        } else if (o.typ == 2 and o.nch == nsrc and d.opts.chroma_key) {
            key = try chromaKey(a, o.key, src);
        }
    } else if (jp2.cdef) |cdef| {
        for (1..nsrc + 1) |assoc| {
            for (cdef) |e| {
                if (e.typ == 0 and e.assoc == assoc and e.channel < nsrc) {
                    try sel.append(a, e.channel);
                    break;
                }
            }
        }
        for (cdef) |e| {
            if ((e.typ == 1 or e.typ == 2) and e.channel < nsrc) {
                alpha = if (e.typ == 2) .premultiplied else .straight;
                alpha_src = e.channel;
                break;
            }
        }
    }
    if (sel.items.len == 0) {
        for (0..nsrc) |i| {
            if (alpha != .none and i == alpha_src) continue;
            try sel.append(a, i);
        }
    }
    const ncolor = sel.items.len;
    if (ncolor == 0 or ncolor > max_components) return error.InvalidJpx;
    if (alpha != .none) try sel.append(a, alpha_src);
    if (key != null) alpha = .straight;
    const ch = sel.items;
    const nsel = ch.len;
    const nout = nsel + @intFromBool(key != null);

    // The colour space: of the colour specifications in order, the first
    // that fits the colour channels, an ICC profile the caller can use or a
    // colour space jpxcolour converts. With none the channel count decides
    // (Space.unknown).
    var space: Space = .unknown;
    var icc: ?[]const u8 = null;
    var conv: jpxcolour.Converter = .{};
    var chans: [4]jpxcolour.Channel = undefined;
    const nch = @min(ncolor, 4);
    for (0..nch) |i| chans[i] = .{ .prec = src[ch[i]].prec, .full = src[ch[i]].full, .signed = src[ch[i]].signed };
    for (jp2.colours) |c| {
        if (c.method == 2 or c.method == 3) {
            if (d.opts.icc_usable) |chk| if (!chk.func(chk.ctx, c.icc, ncolor)) continue;
            space = .icc;
            icc = c.icc;
            break;
        }
        const spec: jpxcolour.Spec = .{
            .method = c.method,
            .enumcs = c.enumcs,
            .ep = c.ep,
            .primaries = c.primaries,
            .transfer = c.transfer,
            .matrix = c.matrix,
            .full_range = c.full_range,
        };
        conv = jpxcolour.Converter.init(spec, chans[0..nch]) orelse continue;
        space = switch (conv.target) {
            .gray => .gray,
            .rgb => .srgb,
            .cmyk => .cmyk,
        };
        break;
    }
    // Channels the conversion writes, at the precision of the first.
    const nconv: usize = conv.converts();

    var bits: u8 = 1;
    for (ch) |si| bits = @max(bits, src[si].prec);
    const wide = bits > 8;
    const out_max: u32 = (@as(u32, 1) << @intCast(bits)) - 1;
    const total = @as(usize, width) * height * nout;
    const data = try gpa.alloc(u8, if (wide) 2 * total else total);
    errdefer gpa.free(data);

    // Nearest component sample for every output column, per channel.
    const x0r = ceilShr(d.siz.x0, d.reduce);
    const y0r = ceilShr(d.siz.y0, d.reduce);
    const xmaps = try a.alloc([]u32, nsel);
    for (xmaps, ch) |*m, si| {
        const c = src[si].comp;
        const dx = outs[c].dx;
        const cx0 = ceilShr(ceilDiv(d.siz.x0, dx), d.reduce);
        m.* = try a.alloc(u32, width);
        for (m.*, 0..) |*v, x| {
            const cx = (x0r + x) / dx;
            v.* = @intCast(std.math.clamp(@as(i64, @intCast(cx)) - @as(i64, @intCast(cx0)), 0, d.plane_w[c] - 1));
        }
    }
    var precs: [4]u8 = .{ 8, 8, 8, 8 };
    for (0..@min(nconv, nsel)) |o| precs[o] = src[ch[o]].prec;
    const row = try a.alloc(u32, @as(usize, width) * nout);
    for (0..height) |y| {
        for (0..nsel) |o| {
            const s = src[ch[o]];
            const c = s.comp;
            const dy = outs[c].dy;
            const cy0 = ceilShr(ceilDiv(d.siz.y0, dy), d.reduce);
            const cy: usize = @intCast(std.math.clamp(@as(i64, @intCast((y0r + y) / dy)) - @as(i64, @intCast(cy0)), 0, d.plane_h[c] - 1));
            const prow = d.planes[c][cy * d.plane_w[c] ..][0..d.plane_w[c]];
            const xm = xmaps[o];
            if (s.lut) |lut| {
                for (0..width) |x| row[x * nout + o] = lut[@min(prow[xm[x]], lut.len - 1)];
            } else {
                for (0..width) |x| row[x * nout + o] = prow[xm[x]];
            }
        }
        if (key) |k| {
            var i: usize = 0;
            while (i < row.len) : (i += nout) {
                const px = row[i..][0..nsel];
                row[i + nsel] = if (std.mem.eql(u32, px, k)) 0 else out_max;
            }
        }
        if (nconv > 0) {
            const conv_max = std.math.ldexp(@as(f64, 1), precs[0]) - 1;
            var i: usize = 0;
            while (i < row.len) : (i += nout) conv.apply(row[i..][0..nconv], conv_max);
        }
        const out = data[y * width * nout * @as(usize, if (wide) 2 else 1) ..];
        for (0..nout) |o| {
            const p = if (o >= nsel) bits else if (o < nconv) precs[0] else src[ch[o]].prec;
            const in_max: u32 = (@as(u32, 1) << @intCast(p)) - 1;
            var x: usize = o;
            while (x < row.len) : (x += nout) {
                var v = @min(row[x], in_max);
                if (in_max != out_max) v = @intCast((@as(u64, v) * out_max + in_max / 2) / in_max);
                if (wide) {
                    out[2 * x] = @intCast(v >> 8);
                    out[2 * x + 1] = @truncate(v);
                } else out[x] = @intCast(v);
            }
        }
    }
    return .{
        .width = width,
        .height = height,
        .color_channels = @intCast(ncolor),
        .alpha = alpha,
        .bits = @intCast(bits),
        .data = data,
        .space = space,
        .icc = icc,
        .reduced = d.reduce,
    };
}

/// The chroma key of an Opacity box as the unsigned values of the
/// channels: each value is padded to whole bytes, signed ones with the
/// sign bit (M.11.7.6); null when the box is short.
fn chromaKey(a: Allocator, b: []const u8, src: []const Source) Allocator.Error!?[]const u32 {
    const out = try a.alloc(u32, src.len);
    var pos: usize = 0;
    for (src, out) |s, *o| {
        const n: usize = (@as(usize, s.full) + 7) / 8;
        if (b.len - pos < n) return null;
        var raw: u64 = 0;
        for (b[pos..][0..n]) |byte| raw = raw << 8 | byte;
        pos += n;
        const p: u6 = @intCast(s.full);
        raw &= (@as(u64, 1) << p) - 1;
        if (s.signed) raw ^= @as(u64, 1) << (p - 1);
        if (p > 16) raw = if (s.lut != null) raw >> (p - 16) else @min((raw + (@as(u64, 1) << (p - 17))) >> (p - 16), 0xFFFF);
        o.* = @intCast(raw);
    }
    return out;
}

// Tests

const testing = std.testing;

const fixture_dir = "tests/fixtures/images/jpx";

fn openFixtureDir() !std.Io.Dir {
    return std.Io.Dir.cwd().openDir(testing.io, fixture_dir, .{}) catch error.SkipZigTest;
}

fn readFixture(dir: std.Io.Dir, name: []const u8) ![]u8 {
    return dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
}

/// A line of references.txt (written by scripts/make_jpx_fixtures.py).
const Reference = struct {
    file: []const u8,
    reduce: u5,
    width: u32,
    height: u32,
    channels: u8,
    bits: u5,
    /// SHA-256 of the samples, or null when FILE[.rN].pam has them.
    sha256: ?[32]u8,
    /// Largest and mean difference allowed from the PAM samples; `inner`
    /// compares only pixels whose reference samples are not 0 or the
    /// maximum (the reference clipped them).
    max: u32 = 2,
    mean: f64 = 0.1,
    inner: bool = false,

    fn parse(line: []const u8) !Reference {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        var r: Reference = undefined;
        r.file = it.next() orelse return error.BadReference;
        r.reduce = try std.fmt.parseInt(u5, it.next() orelse return error.BadReference, 10);
        r.width = try std.fmt.parseInt(u32, it.next() orelse return error.BadReference, 10);
        r.height = try std.fmt.parseInt(u32, it.next() orelse return error.BadReference, 10);
        r.channels = try std.fmt.parseInt(u8, it.next() orelse return error.BadReference, 10);
        r.bits = try std.fmt.parseInt(u5, it.next() orelse return error.BadReference, 10);
        const sum = it.next() orelse return error.BadReference;
        r.sha256 = null;
        if (!std.mem.eql(u8, sum, "-")) {
            var digest: [32]u8 = undefined;
            _ = try std.fmt.hexToBytes(&digest, sum);
            r.sha256 = digest;
        }
        r.max = 2;
        r.mean = 0.1;
        r.inner = false;
        while (it.next()) |opt| {
            if (std.mem.startsWith(u8, opt, "max=")) {
                r.max = try std.fmt.parseInt(u32, opt[4..], 10);
            } else if (std.mem.startsWith(u8, opt, "mean=")) {
                r.mean = try std.fmt.parseFloat(f64, opt[5..]);
            } else if (std.mem.eql(u8, opt, "inner")) {
                r.inner = true;
            } else return error.BadReference;
        }
        return r;
    }

    fn options(r: Reference) Options {
        return .{ .reduce_to = if (r.reduce > 0) .{ r.width, r.height } else null };
    }
};

/// The samples of a PAM file written by the fixture script.
fn pamSamples(bytes: []const u8) ![]const u8 {
    const end = std.mem.indexOf(u8, bytes, "ENDHDR\n") orelse return error.BadReference;
    return bytes[end + 7 ..];
}

/// Fails unless `got` is within `ref.max` of `want` everywhere (samples of
/// 1 or 2 bytes) and within `ref.mean` on average; with `ref.inner` only
/// pixels (of `channels` samples) whose reference samples are all inside
/// 0..top count.
fn expectNear(ref: Reference, got: []const u8, want: []const u8, wide: bool, channels: usize, top: u32) !void {
    if (got.len != want.len) {
        std.debug.print("{s}: {d} bytes, reference has {d}\n", .{ ref.file, got.len, want.len });
        return error.TestUnexpectedResult;
    }
    const n = if (wide) got.len / 2 else got.len;
    var max: u32 = 0;
    var sum: u64 = 0;
    var count: usize = 0;
    var px: usize = 0;
    while (px + channels <= n) : (px += channels) {
        if (ref.inner) {
            var clipped = false;
            for (px..px + channels) |i| {
                const w = sampleAt(want, wide, i);
                clipped = clipped or w == 0 or w == top;
            }
            if (clipped) continue;
        }
        for (px..px + channels) |i| {
            const g = sampleAt(got, wide, i);
            const w = sampleAt(want, wide, i);
            const diff = if (g > w) g - w else w - g;
            max = @max(max, diff);
            sum += diff;
            count += 1;
        }
    }
    const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(@max(count, 1)));
    if (max > ref.max or mean > ref.mean or (ref.inner and count * 2 < n)) {
        std.debug.print("{s}: max difference {d}, mean {d:.3} over {d} of {d} samples\n", .{ ref.file, max, mean, count, n });
        return error.TestUnexpectedResult;
    }
}

test "fixtures match OpenJPEG (tests/fixtures/images/jpx)" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    const list = try readFixture(dir, "references.txt");
    defer gpa.free(list);
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        const ref = try Reference.parse(line);
        const bytes = try readFixture(dir, ref.file);
        defer gpa.free(bytes);
        var img = decode(gpa, bytes, ref.options()) catch |err| {
            std.debug.print("{s}: {t}\n", .{ ref.file, err });
            return err;
        };
        defer img.deinit(gpa);
        errdefer std.debug.print("{s} (reduced {d})\n", .{ ref.file, ref.reduce });
        try testing.expectEqual(ref.width, img.width);
        try testing.expectEqual(ref.height, img.height);
        try testing.expectEqual(ref.channels, img.channels());
        try testing.expectEqual(ref.bits, img.bits);
        try testing.expectEqual(ref.reduce, img.reduced);
        if (ref.sha256) |want| {
            var got: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(img.data, &got, .{});
            try testing.expectEqualSlices(u8, &want, &got);
        } else {
            var buf: [64]u8 = undefined;
            const name = if (ref.reduce > 0)
                try std.fmt.bufPrint(&buf, "{s}.r{d}.pam", .{ ref.file, ref.reduce })
            else
                try std.fmt.bufPrint(&buf, "{s}.pam", .{ref.file});
            const pam = try readFixture(dir, name);
            defer gpa.free(pam);
            // OpenJPEG computes the 9/7 wavelet in a different order; colour
            // conversions round differently.
            const top = (@as(u32, 1) << img.bits) - 1;
            try expectNear(ref, img.data, try pamSamples(pam), img.bits > 8, img.channels(), top);
        }
        count += 1;
    }
    try testing.expect(count >= 40);
}

/// Cases of srgb colour spaces with three colour channels.
fn srgbCases(comptime files: anytype) [files.len]ColourCase {
    var out: [files.len]ColourCase = undefined;
    inline for (files, 0..) |f, i| out[i] = .{ .file = f, .space = .srgb, .color = 3 };
    return out;
}

const ColourCase = struct { file: []const u8, space: Space, color: u8, alpha: Alpha = .none };

test "JP2 colour specifications, palettes and channel definitions" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    const cases = [_]ColourCase{
        .{ .file = "rev53.j2k", .space = .unknown, .color = 3 },
        .{ .file = "cmyk.j2k", .space = .unknown, .color = 4 },
        .{ .file = "rgb.jp2", .space = .srgb, .color = 3 },
        .{ .file = "grey.jp2", .space = .gray, .color = 1 },
        .{ .file = "cmyk.jp2", .space = .cmyk, .color = 4 },
        .{ .file = "sycc.jp2", .space = .srgb, .color = 3 },
        .{ .file = "icc.jp2", .space = .icc, .color = 3 },
        .{ .file = "rgba.jp2", .space = .srgb, .color = 3, .alpha = .straight },
        .{ .file = "premul.jp2", .space = .srgb, .color = 3, .alpha = .premultiplied },
        .{ .file = "abgr.jp2", .space = .srgb, .color = 3, .alpha = .straight },
        .{ .file = "palette.jp2", .space = .srgb, .color = 3 },
        .{ .file = "palette12.jp2", .space = .gray, .color = 1 },
        // JPX: an ICC profile outranking sRGB (and three unusable
        // specifications) by precedence; the first compositing layer's
        // colour group, palette and opacity; a chroma key; an ICC profile
        // and a palette put together from cross-referenced fragments.
        .{ .file = "frag.jpx", .space = .icc, .color = 3 },
        .{ .file = "layer.jpx", .space = .srgb, .color = 3, .alpha = .straight },
        .{ .file = "key.jpx", .space = .srgb, .color = 3, .alpha = .straight },
        .{ .file = "cref.jpx", .space = .icc, .color = 3 },
        // Colour spaces converted (jpxcolour.zig).
        .{ .file = "bilevel.jpx", .space = .gray, .color = 1 },
        .{ .file = "ycck.jpx", .space = .cmyk, .color = 4 },
        .{ .file = "scrgb_grey.jpx", .space = .gray, .color = 1 },
        .{ .file = "h273_grey.jpx", .space = .gray, .color = 1 },
    } ++ srgbCases(.{
        "cmy.jpx",           "ycc601.jpx",   "ycc601v.jpx",    "ycc1.jpx",     "ypbpr709.jpx", "ypbpr50.jpx",
        "cicp709.jpx",       "photoycc.jpx", "lab.jpx",        "lab_ep.jpx",   "lab_ct.jpx",   "jab.jpx",
        "romm.jpx",          "esrgb.jpx",    "esycc.jpx",      "scrgb.jpx",    "h273_gbr.jpx", "h273_ycgco.jpx",
        "h273_ycgco_re.jpx", "h273_cl.jpx",  "h273_ictcp.jpx", "h273_hlg.jpx", "h273_ipt.jpx", "h273_p3.jpx",
        "h273_ydzdx.jpx",
    });
    for (cases) |c| {
        const bytes = try readFixture(dir, c.file);
        defer gpa.free(bytes);
        var img = try decode(gpa, bytes, .{});
        defer img.deinit(gpa);
        errdefer std.debug.print("{s}\n", .{c.file});
        try testing.expectEqual(c.space, img.space);
        try testing.expectEqual(c.color, img.color_channels);
        try testing.expectEqual(c.alpha, img.alpha);
        if (c.space == .icc) {
            const icc = img.icc orelse return error.TestUnexpectedResult;
            try testing.expectEqual(@as(usize, be32(icc, 0)), icc.len);
            try testing.expectEqualStrings("acsp", icc[36..40]);
        } else try testing.expectEqual(null, img.icc);
    }

    // Without the palette the channel is the 6-bit index component.
    const bytes = try readFixture(dir, "palette.jp2");
    defer gpa.free(bytes);
    var img = try decode(gpa, bytes, .{ .palette = false });
    defer img.deinit(gpa);
    try testing.expectEqual(1, img.channels());
    try testing.expectEqual(6, img.bits);
    for (0..img.height) |y| for (0..img.width) |x| {
        try testing.expectEqual((x * 3 / 4 + y / 2) % 40, img.data[y * img.width + x]);
    };
}

test "JPX fragment lists: assembly, other files and the copy budget" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = "0123456789abcdef";
    var flst: [2 + 3 * 14]u8 = undefined;
    std.mem.writeInt(u16, flst[0..2], 3, .big);
    const frags = [3][3]u32{ .{ 10, 3, 0 }, .{ 0, 2, 0 }, .{ 15, 1, 0 } };
    for (frags, 0..) |f, i| {
        const e = flst[2 + 14 * i ..][0..14];
        std.mem.writeInt(u64, e[0..8], f[0], .big);
        std.mem.writeInt(u32, e[8..12], f[1], .big);
        std.mem.writeInt(u16, e[12..14], @intCast(f[2]), .big);
    }
    var budget: u64 = 100;
    try testing.expectEqualStrings("abc01f", (try fragments(arena, file, &flst, &budget)).?);
    try testing.expectEqual(94, budget);
    // Over budget: nothing is copied.
    budget = 5;
    try testing.expectEqual(null, try fragments(arena, file, &flst, &budget));
    try testing.expectEqual(5, budget);
    // A fragment in another file (data reference 1), and one past the end.
    budget = 100;
    std.mem.writeInt(u16, flst[2 + 14 + 12 ..][0..2], 1, .big);
    try testing.expectEqual(null, try fragments(arena, file, &flst, &budget));
    std.mem.writeInt(u16, flst[2 + 14 + 12 ..][0..2], 0, .big);
    std.mem.writeInt(u32, flst[2 + 28 + 8 ..][0..4], 2, .big);
    try testing.expectEqual(null, try fragments(arena, file, &flst, &budget));
    // A single fragment is a slice of the file.
    std.mem.writeInt(u16, flst[0..2], 1, .big);
    const one = (try fragments(arena, file, &flst, &budget)).?;
    try testing.expectEqual(@intFromPtr(file.ptr) + 10, @intFromPtr(one.ptr));
}

test "JPX colour specifications: methods, precedence and approximation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Method, precedence, approximation, then the method's data.
    const enum_srgb = "\x01\x00\x01\x00\x00\x00\x10";
    try testing.expectEqual(16, parseColour(enum_srgb).?.enumcs);
    try testing.expectEqual(19, parseColour("\x01\x00\x01\x00\x00\x00\x13").?.enumcs); // CIEJab
    try testing.expectEqual(null, parseColour("\x04\x00\x01" ++ &@as([16]u8, @splat(0)))); // vendor
    try testing.expectEqual(null, parseColour("\x07\x00\x01\x00\x00\x00\x10")); // unknown method
    const cicp = parseColour("\x05\x00\x02\x00\x09\x00\x10\x00\x0E\x80").?;
    try testing.expectEqual(9, cicp.primaries);
    try testing.expectEqual(16, cicp.transfer);
    try testing.expectEqual(14, cicp.matrix);
    try testing.expectEqual(2, cicp.approx);
    try testing.expect(cicp.full_range);
    try testing.expectEqual(-2, parseColour("\x02\xFE\x01profile").?.prec);

    // Highest precedence first, then the best approximation, then file
    // order: CIEJab (5), sRGB (3, approximation 1), CMYK (3, 1), YCC (3,
    // 3), grey (1).
    const colr = "\x00\x00\x00\x0Fcolr";
    const hdr = colr ++ "\x01\x01\x01\x00\x00\x00\x11" ++ colr ++ "\x01\x05\x02\x00\x00\x00\x13" ++
        colr ++ "\x01\x03\x03\x00\x00\x00\x03" ++ colr ++ "\x01\x03\x01\x00\x00\x00\x10" ++
        colr ++ "\x01\x03\x01\x00\x00\x00\x0C";
    const file = "\x00\x00\x00\x53jp2h" ++ hdr ++ "\x00\x00\x00\x10jp2c\xFF\x4F\xFF\x51\x00\x00\x00\x00";
    const f = try parseFile(arena, file);
    var order: [5]u32 = undefined;
    for (f.jp2.colours, &order) |c, *o| o.* = c.enumcs;
    try testing.expectEqualSlices(u32, &.{ 19, 16, 12, 3, 17 }, &order);
}

test "unpremultiply" {
    var data = [_]u8{ 10, 20, 30, 40, 0, 0, 0, 0, 255, 128, 0, 255 };
    var img: Image = .{ .width = 3, .height = 1, .color_channels = 3, .alpha = .premultiplied, .bits = 8, .data = &data, .space = .srgb, .icc = null, .reduced = 0 };
    unpremultiply(&img);
    try testing.expectEqual(.straight, img.alpha);
    try testing.expectEqualSlices(u8, &.{ 64, 128, 191, 40, 0, 0, 0, 0, 255, 128, 0, 255 }, &data);
}

test "reduced decoding and the sample limit" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    const bytes = try readFixture(dir, "irr97.j2k");
    defer gpa.free(bytes);
    try testing.expectEqual(Info{ .width = 37, .height = 29, .components = 3, .bits = 8 }, try info(bytes));
    // Never smaller than asked for.
    for ([_][2]u32{ .{ 37, 29 }, .{ 20, 1 }, .{ 19, 15 }, .{ 10, 8 }, .{ 1, 1 } }, [_]u5{ 0, 0, 1, 2, 3 }) |want, reduce| {
        var img = try decode(gpa, bytes, .{ .reduce_to = want });
        defer img.deinit(gpa);
        try testing.expectEqual(reduce, img.reduced);
        try testing.expect(img.width >= @min(want[0], 37) or reduce == 3);
    }
    // Too many samples: dropped levels.
    var img = try decode(gpa, bytes, .{ .max_samples = 3 * 19 * 15 });
    defer img.deinit(gpa);
    try testing.expectEqual(1, img.reduced);
    try testing.expectError(error.ImageTooLarge, decode(gpa, bytes, .{ .max_samples = 3 * 5 * 4 - 1 }));
    try testing.expectError(error.ImageTooLarge, decode(gpa, bytes, .{ .max_pixels = 4 }));
}

test "ATK marker segments with T.801 Tables G.2 and G.6 decode like Part 1's 5/3 and 9/7" {
    // The ATK marker segment lists lifting steps in reconstruction order
    // (s = NLS - 1 first), as OpenJPH 0.33 reads them too. In that order
    // Table G.2 (reversible 5-3) and Table G.6 (irreversible 9-7) are Part
    // 1's kernels: OpenJPEG's codestreams, rewritten to name them through
    // ATK (Rsiz, the COD transform and the marker segment), decode the same.
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    // Satk: index 2, coefficients i16 or f64, whole-sample symmetric,
    // reversible or not, symmetric extension; K; NLS; the steps.
    const g2 = [_]u8{ 0x59, 0x02, 2, 2, 0x00, 0x02, 1, 0x00, 0x01, 1, 0x00, 0x01, 1, 0xFF, 0xFF };
    var g6: [2 + 8 + 1 + 4 * 9]u8 = undefined;
    g6[0] = 0x4B;
    g6[1] = 0x02;
    std.mem.writeInt(u64, g6[2..10], @bitCast(@as(f64, 1.230174104914001)), .big);
    g6[10] = 4;
    for ([_]f64{ 0.443506852043971, 0.882911075530934, -0.052980118572961, -1.586134342059924 }, 0..) |a, i| {
        g6[11 + 9 * i] = 1;
        std.mem.writeInt(u64, g6[12 + 9 * i ..][0..8], @bitCast(a), .big);
    }
    const Case = struct { file: []const u8, atk: []const u8, tol: u32 };
    for ([_]Case{ .{ .file = "rev53.j2k", .atk = &g2, .tol = 0 }, .{ .file = "irr97.j2k", .atk = &g6, .tol = 1 } }) |c| {
        const bytes = try readFixture(dir, c.file);
        defer gpa.free(bytes);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const cod = std.mem.indexOf(u8, bytes, "\xFF\x52").?;
        const cod_end = cod + 2 + be16(bytes, cod + 2);
        try out.appendSlice(gpa, bytes[0..cod_end]);
        // Part 2 with arbitrary and whole-sample symmetric kernels.
        out.items[6] = 0x80;
        out.items[7] = 0xC0;
        out.items[cod + 13] = 2;
        try out.appendSlice(gpa, &.{ 0xFF, 0x79 });
        try out.appendSlice(gpa, &.{ 0, @intCast(c.atk.len + 2) });
        try out.appendSlice(gpa, c.atk);
        try out.appendSlice(gpa, bytes[cod_end..]);
        var want = try decode(gpa, bytes, .{});
        defer want.deinit(gpa);
        var got = try decode(gpa, out.items, .{});
        defer got.deinit(gpa);
        try testing.expectEqual(want.data.len, got.data.len);
        for (want.data, got.data) |a, b| try testing.expect(@abs(@as(i32, a) - b) <= c.tol);
    }
}

test "deep components and damaged styles" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    const bytes = try readFixture(dir, "rev53.j2k");
    defer gpa.free(bytes);
    const copy = try gpa.dupe(u8, bytes);
    defer gpa.free(copy);
    // Components deeper than 16 bits come out as 16-bit samples.
    @memcpy(copy, bytes);
    const siz = 4;
    try testing.expectEqual(0x51, copy[siz - 1]);
    copy[siz + 2 + 36] = 19;
    var deep = try decode(gpa, copy, .{});
    defer deep.deinit(gpa);
    try testing.expectEqual(16, deep.bits);
    // Part 1 code-blocks read as HT code-blocks, alone or mixed: nonsense,
    // decoded as far as it goes.
    for ([_]u8{ style_ht, style_ht | style_mixed }) |style| {
        @memcpy(copy, bytes);
        const cod = std.mem.indexOf(u8, copy, "\xFF\x52").?;
        copy[cod + 4 + 8] |= style;
        if (decode(gpa, copy, .{})) |img| {
            var m = img;
            m.deinit(gpa);
        } else |_| {}
    }
    // Not JPEG 2000 at all.
    try testing.expectError(error.InvalidJpx, decode(gpa, "\xFF\x4F\xFF\x52\x00\x02", .{}));
    try testing.expectError(error.InvalidJpx, decode(gpa, "", .{}));
    try testing.expectError(error.InvalidJpx, decode(gpa, "\x00\x00\x00\x0CjP  \r\n\x87\n", .{}));
}

/// The MQ coder of Annex C, for the decoder tests.
const MqEncoder = struct {
    a: u32 = 0x8000,
    c: u32 = 0,
    ct: u32 = 12,
    /// Starts with a byte before the output, as in the standard.
    out: std.ArrayList(u8) = .empty,

    fn init(gpa: Allocator) !MqEncoder {
        var e: MqEncoder = .{};
        try e.out.append(gpa, 0);
        return e;
    }

    fn byteOut(e: *MqEncoder, gpa: Allocator) !void {
        const b = &e.out.items[e.out.items.len - 1];
        if (b.* == 0xFF) {
            try e.out.append(gpa, @truncate(e.c >> 20));
            e.c &= 0xFFFFF;
            e.ct = 7;
        } else if (e.c < 0x8000000) {
            try e.out.append(gpa, @truncate(e.c >> 19));
            e.c &= 0x7FFFF;
            e.ct = 8;
        } else {
            b.* += 1;
            if (b.* == 0xFF) {
                e.c &= 0x7FFFFFF;
                try e.out.append(gpa, @truncate(e.c >> 20));
                e.c &= 0xFFFFF;
                e.ct = 7;
            } else {
                try e.out.append(gpa, @truncate(e.c >> 19));
                e.c &= 0x7FFFF;
                e.ct = 8;
            }
        }
    }

    fn renorm(e: *MqEncoder, gpa: Allocator) !void {
        while (true) {
            e.a <<= 1;
            e.c <<= 1;
            e.ct -= 1;
            if (e.ct == 0) try e.byteOut(gpa);
            if (e.a & 0x8000 != 0) break;
        }
    }

    fn encode(e: *MqEncoder, gpa: Allocator, cx: *u8, d: u32) !void {
        const st = mq_table[cx.*];
        e.a -= st.qe;
        if (d == cx.* & 1) {
            if (e.a & 0x8000 != 0) {
                e.c += st.qe;
                return;
            }
            if (e.a < st.qe) e.a = st.qe else e.c += st.qe;
            cx.* = st.nmps;
        } else {
            if (e.a < st.qe) e.c += st.qe else e.a = st.qe;
            cx.* = st.nlps;
        }
        try e.renorm(gpa);
    }

    fn flush(e: *MqEncoder, gpa: Allocator) ![]u8 {
        const temp = e.c + e.a;
        e.c |= 0xFFFF;
        if (e.c >= temp) e.c -= 0x8000;
        e.c <<= @intCast(e.ct);
        try e.byteOut(gpa);
        e.c <<= @intCast(e.ct);
        try e.byteOut(gpa);
        if (e.out.items[e.out.items.len - 1] == 0xFF) _ = e.out.pop();
        // The decoder reads past the end into a pair of FF bytes.
        try e.out.appendSlice(gpa, &.{ 0xFF, 0xFF });
        const bytes = try e.out.toOwnedSlice(gpa);
        std.mem.copyForwards(u8, bytes, bytes[1..]);
        return gpa.realloc(bytes, bytes.len - 1);
    }
};

test "MQ decoder reads what the Annex C encoder writes" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x4d51);
    const rand = prng.random();
    for (0..60) |round| {
        const n = 1 + rand.uintLessThan(usize, 3000);
        const symbols = try gpa.alloc(u8, n);
        defer gpa.free(symbols);
        const ctxs = try gpa.alloc(u8, n);
        defer gpa.free(ctxs);
        // Skewed symbols, so the states move both ways.
        const bias = rand.uintLessThan(u32, 100);
        for (symbols, ctxs) |*s, *c| {
            s.* = @intFromBool(rand.uintLessThan(u32, 100) < bias);
            c.* = rand.uintLessThan(u8, 19);
        }
        var enc = try MqEncoder.init(gpa);
        var ecx: [19]u8 = @splat(0);
        ecx[18] = 46 * 2;
        for (symbols, ctxs) |s, c| try enc.encode(gpa, &ecx[c], s);
        const data = try enc.flush(gpa);
        defer gpa.free(data);
        var mq: Mq = .{};
        mq.init(data);
        var dcx: [19]u8 = @splat(0);
        dcx[18] = 46 * 2;
        for (symbols, ctxs, 0..) |s, c, i| {
            const got = mq.decode(&dcx[c]);
            if (got != s) {
                std.debug.print("round {d}: symbol {d} of {d} differs\n", .{ round, i, n });
                return error.TestUnexpectedResult;
            }
        }
        try testing.expectEqualSlices(u8, &ecx, &dcx);
    }
}

test "raw segments skip the bit after FF" {
    var r: Raw = .{};
    r.init("\xFF\x7F\x80\xFF\xFF");
    var bits: [32]u8 = undefined;
    for (&bits) |*b| b.* = @intCast(r.bit());
    // FF, then the 7 bits of 7F, 80, then ones from the FF FF end.
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1 }, &bits);
}

/// Packet header bits with bit stuffing, for the tests.
const BitWriter = struct {
    out: std.ArrayList(u8) = .empty,
    byte: u8 = 0,
    free: u4 = 8,

    fn put(w: *BitWriter, gpa: Allocator, v: u32, n: u5) !void {
        var i = n;
        while (i > 0) {
            i -= 1;
            w.free -= 1;
            w.byte |= @as(u8, @intCast((v >> i) & 1)) << @intCast(w.free);
            if (w.free == 0) try w.flushByte(gpa);
        }
    }

    fn flushByte(w: *BitWriter, gpa: Allocator) !void {
        try w.out.append(gpa, w.byte);
        w.free = if (w.byte == 0xFF) 7 else 8;
        w.byte = 0;
    }

    fn finish(w: *BitWriter, gpa: Allocator) ![]u8 {
        if (w.free < 8 and (w.free != 7 or w.out.items.len == 0 or w.out.items[w.out.items.len - 1] != 0xFF or w.byte != 0)) try w.flushByte(gpa);
        if (w.out.items.len > 0 and w.out.items[w.out.items.len - 1] == 0xFF) try w.out.append(gpa, 0);
        return w.out.toOwnedSlice(gpa);
    }
};

test "packet header bits: stuffing, pass counts and code lengths" {
    const gpa = testing.allocator;
    var w: BitWriter = .{};
    // Every pass count (Table B.4), each followed by a marker bit.
    for (1..165) |n| {
        const v: u32 = @intCast(n);
        switch (n) {
            1 => try w.put(gpa, 0, 1),
            2 => try w.put(gpa, 0b10, 2),
            3...5 => try w.put(gpa, 0b1100 | (v - 3), 4),
            6...36 => try w.put(gpa, (0b1111 << 5) | (v - 6), 9),
            else => try w.put(gpa, (0b111111111 << 7) | (v - 37), 16),
        }
        try w.put(gpa, @intCast(n & 1), 1);
    }
    try w.put(gpa, 0xFFFF, 16);
    const data = try w.finish(gpa);
    defer gpa.free(data);
    try testing.expect(std.mem.indexOf(u8, data, "\xFF") != null);
    var br: Bits = .{ .data = data, .pos = 0 };
    for (1..165) |n| {
        try testing.expectEqual(n, numPasses(&br));
        try testing.expectEqual(n & 1, br.bit());
    }
    try testing.expectEqual(0xFFFF, br.bits(16));
    br.finish();
    try testing.expect(!br.overrun);
    try testing.expectEqual(data.len, br.pos);

    // Segment lengths: Lblock + floor(log2(passes)) bits.
    try testing.expectEqual(0, floorLog2(1));
    try testing.expectEqual(1, floorLog2(3));
    try testing.expectEqual(5, floorLog2(37));
    // Codeword segments of the bypass and termination styles.
    try testing.expectEqual(10, segmentPasses(style_bypass, 10, 0));
    try testing.expectEqual(1, segmentPasses(style_bypass, 10, 9));
    try testing.expectEqual(2, segmentPasses(style_bypass, 10, 10));
    try testing.expectEqual(1, segmentPasses(style_bypass, 10, 12));
    try testing.expectEqual(2, segmentPasses(style_bypass, 10, 13));
    try testing.expectEqual(1, segmentPasses(style_bypass | style_termall, 10, 3));
    try testing.expectEqual(std.math.maxInt(u32), segmentPasses(style_reset, 10, 40));
    // Part 2 Annex P (SXcod 1): raw passes from the second bit-plane.
    try testing.expectEqual(1, segmentPasses(style_bypass, 1, 0));
    try testing.expectEqual(2, segmentPasses(style_bypass, 1, 1));
    try testing.expectEqual(1, segmentPasses(style_bypass, 1, 3));
    try testing.expectEqual(2, segmentPasses(style_bypass, 4, 4));
}

test "tag trees decode what B.10.2 encodes" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x7467);
    const rand = prng.random();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for (0..40) |_| {
        const w = 1 + rand.uintLessThan(u32, 9);
        const h = 1 + rand.uintLessThan(u32, 9);
        var enc: TagTree = try .init(a, w, h);
        // Leaf values, and every parent the minimum of its children.
        for (0..h) |y| for (0..w) |x| {
            enc.value[y * w + x] = rand.uintLessThan(u32, 6);
        };
        for (1..enc.levels) |k| {
            const cw = enc.w[k - 1];
            const ch = (enc.off[k] - enc.off[k - 1]) / cw;
            for (0..ch) |y| for (0..cw) |x| {
                const p = &enc.value[enc.off[k] + (y / 2) * enc.w[k] + x / 2];
                const v = enc.value[enc.off[k - 1] + y * cw + x];
                p.* = if (p.* == TagTree.unknown) v else @min(p.*, v);
            };
        }
        const known = try a.alloc(bool, enc.value.len);
        @memset(known, false);
        var bw: BitWriter = .{};
        defer bw.out.deinit(gpa);
        // Encode with rising thresholds, every leaf each round.
        for (1..8) |t| {
            for (0..h) |y| for (0..w) |x| {
                var path: [34]usize = undefined;
                for (0..enc.levels) |k| {
                    const sh: u5 = @intCast(k);
                    path[k] = enc.off[k] + (y >> sh) * enc.w[k] + (x >> sh);
                }
                var low: u32 = 0;
                var k = enc.levels;
                while (k > 0) {
                    k -= 1;
                    const i = path[k];
                    if (low > enc.low[i]) enc.low[i] = low else low = enc.low[i];
                    while (low < t) {
                        if (low >= enc.value[i]) {
                            if (!known[i]) {
                                try bw.put(gpa, 1, 1);
                                known[i] = true;
                            }
                            break;
                        }
                        try bw.put(gpa, 0, 1);
                        low += 1;
                    }
                    enc.low[i] = low;
                }
            };
        }
        const data = try bw.finish(gpa);
        defer gpa.free(data);
        var dec: TagTree = try .init(a, w, h);
        var br: Bits = .{ .data = data, .pos = 0 };
        for (1..8) |t| {
            for (0..h) |y| for (0..w) |x| {
                const below = dec.decode(&br, @intCast(x), @intCast(y), @intCast(t));
                try testing.expectEqual(enc.value[y * w + x] < t, below);
            };
        }
        try testing.expect(!br.overrun);
    }
}

/// Forward 1D_SD (F.4.8) of samples at absolute positions start, start + 1, ...:
/// returns the low-pass then the high-pass coefficients.
fn testAnalysis(comptime E: type, gpa: Allocator, x: []const E, start: usize) ![]E {
    const S = Synthesis(E);
    const n = x.len;
    const out = try gpa.alloc(E, n);
    if (n == 1) {
        out[0] = if (start & 1 == 1) x[0] * 2 else x[0];
        return out;
    }
    const buf = try gpa.alloc(E, n + 2 * S.pad);
    defer gpa.free(buf);
    @memcpy(buf[S.pad..][0..n], x);
    const cas: u1 = @intCast(start & 1);
    const odd: u1 = 1 - cas;
    S.extend(E, buf, n);
    if (E == i32) {
        var e = S.first(-1, odd);
        while (e < S.pad + n + 1) : (e += 2) buf[e] -= (buf[e - 1] + buf[e + 1]) >> 1;
        e = S.first(0, cas);
        while (e < S.pad + n) : (e += 2) buf[e] += (buf[e - 1] + buf[e + 1] + 2) >> 2;
    } else {
        const steps = [4]struct { lo: isize, parity: u1, c: f32 }{
            .{ .lo = -3, .parity = odd, .c = -1.586134342059924 },
            .{ .lo = -2, .parity = cas, .c = -0.052980118572961 },
            .{ .lo = -1, .parity = odd, .c = 0.882911075530934 },
            .{ .lo = 0, .parity = cas, .c = 0.443506852043971 },
        };
        for (steps, 0..) |st, i| {
            var e = S.first(st.lo, st.parity);
            const end: usize = @intCast(@as(isize, @intCast(n)) + 3 - @as(isize, @intCast(i)) + S.pad);
            while (e < end) : (e += 2) buf[e] += st.c * (buf[e - 1] + buf[e + 1]);
        }
        for (S.pad..S.pad + n) |k| {
            const parity: u1 = @intCast((k - S.pad + cas) & 1);
            buf[k] = if (parity == 0) buf[k] / 1.230174104914001 else buf[k] * 1.230174104914001;
        }
    }
    var lo: usize = 0;
    const sn = (n + 1 - cas) / 2;
    var hi: usize = sn;
    for (0..n) |k| {
        if ((k + cas) & 1 == 0) {
            out[lo] = buf[S.pad + k];
            lo += 1;
        } else {
            out[hi] = buf[S.pad + k];
            hi += 1;
        }
    }
    return out;
}

test "5/3 synthesis inverts the analysis exactly" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x53);
    const rand = prng.random();
    var x: [80]i32 = undefined;
    var work: [80 + 8]i32 = undefined;
    for (1..71) |n| {
        for (0..2) |start| {
            for (x[0..n]) |*v| v.* = rand.intRangeAtMost(i32, -300, 300);
            const coefs = try testAnalysis(i32, gpa, x[0..n], start);
            defer gpa.free(coefs);
            Synthesis(i32).row(coefs, (n + 1 - start) / 2, @intCast(start), &work);
            try testing.expectEqualSlices(i32, x[0..n], coefs);
        }
    }
    // Known values: a step, low-pass first.
    var c = [_]i32{ 0, 0, 10, 10, 0, 0, 0, 0 };
    Synthesis(i32).row(&c, 4, 0, &work);
    try testing.expectEqualSlices(i32, &.{ 0, 0, 0, 5, 10, 10, 10, 10 }, &c);
}

test "9/7 synthesis inverts the analysis" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x97);
    const rand = prng.random();
    var x: [80]f32 = undefined;
    var work: [80 + 8]f32 = undefined;
    for (1..71) |n| {
        for (0..2) |start| {
            for (x[0..n]) |*v| v.* = @floatFromInt(rand.intRangeAtMost(i32, -300, 300));
            const coefs = try testAnalysis(f32, gpa, x[0..n], start);
            defer gpa.free(coefs);
            Synthesis(f32).row(coefs, (n + 1 - start) / 2, @intCast(start), &work);
            for (x[0..n], coefs) |want, got| try testing.expectApproxEqAbs(want, got, 0.01);
        }
    }
}

test "vertical synthesis matches the row transform" {
    var prng = std.Random.DefaultPrng.init(0x7c);
    const rand = prng.random();
    const w = 37;
    const h = 23;
    var m: [w * h]i32 = undefined;
    var t: [w * h]i32 = undefined;
    var xs: [64]i32 = undefined;
    var xv: [64]@Vector(lanes, i32) = undefined;
    for (0..2) |cas| {
        for (&m) |*v| v.* = rand.intRangeAtMost(i32, -500, 500);
        // Transposed copy, transformed row by row.
        for (0..h) |y| for (0..w) |x| {
            t[x * h + y] = m[y * w + x];
        };
        Synthesis(i32).columns(&m, w, w, h, 12 - cas, @intCast(cas), &xv);
        for (0..w) |x| Synthesis(i32).row(t[x * h ..][0..h], 12 - cas, @intCast(cas), &xs);
        for (0..h) |y| for (0..w) |x| {
            try testing.expectEqual(t[x * h + y], m[y * w + x]);
        };
    }
}

test "truncated files decode what is there" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    for ([_][]const u8{ "rev53.j2k", "irr97.j2k", "tiles.j2k", "ppm.j2k", "tp_order.j2k", "styles.j2k", "rgba.jp2", "palette.jp2", "sub420.j2k", "ht_tiles.j2k", "ht_sets.j2k", "ht_mixed.j2k", "p2_atk.j2k", "p2_tsso.j2k", "p2_mct.j2k", "p2_wmct.j2k", "frag.jpx", "key.jpx" }) |name| {
        const bytes = try readFixture(dir, name);
        defer gpa.free(bytes);
        const cs = std.mem.indexOf(u8, bytes, "\xFF\x4F\xFF\x51").?;
        const siz_end = cs + 4 + be16(bytes, cs + 4);
        const want = try decode(gpa, bytes, .{});
        var full = want;
        defer full.deinit(gpa);
        // Part 2 main header segments (CBD, MCO, NLT) change the channels.
        const main_end = if (std.mem.startsWith(u8, name, "p2_")) std.mem.indexOf(u8, bytes, "\xFF\x90").? else 0;
        var cut: usize = 0;
        while (cut <= bytes.len) : (cut += if (cut < siz_end + 64) 1 else 7) {
            if (decode(gpa, bytes[0..cut], .{})) |img| {
                var i = img;
                defer i.deinit(gpa);
                errdefer std.debug.print("{s} cut at {d}\n", .{ name, cut });
                try testing.expectEqual(full.width, i.width);
                if (cut >= main_end) try testing.expectEqual(full.data.len, i.data.len);
            } else |err| {
                // Once SIZ is complete there is always an image (the JP2
                // header boxes may still be cut short).
                if (cut >= siz_end and !(!std.mem.endsWith(u8, name, ".j2k") and err == error.InvalidJpx)) {
                    std.debug.print("{s} cut at {d}: {t}\n", .{ name, cut, err });
                    return err;
                }
            }
        }
    }
}

test "corrupted fixtures never crash" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    const names = [_][]const u8{
        "rev53.j2k",      "irr97.j2k",      "tiles.j2k",    "rpcl.j2k",     "ppm.j2k",        "ppt.j2k",
        "tp_order.j2k",   "styles.j2k",     "styles97.j2k", "coc_qcc.j2k",  "roi.j2k",        "sub_mixed.j2k",
        "signed12.j2k",   "rgba.jp2",       "palette.jp2",  "sycc.jp2",     "ht_irr.j2k",     "ht_tiles.j2k",
        "ht_refine.j2k",  "ht_vsc.j2k",     "ht_sets.j2k",  "ht_mixed.j2k", "p2_atk.j2k",     "p2_arb_irr.j2k",
        "p2_sso_irr.j2k", "p2_tsso.j2k",    "p2_vms.j2k",   "p2_tcq.j2k",   "p2_qpd.j2k",     "p2_roi_irr.j2k",
        "p2_deep38.j2k",  "p2_mct_irr.j2k", "p2_mct2.j2k",  "p2_wmct.j2k",  "p2_nlt_lut.j2k", "p2_dco.j2k",
        "frag.jpx",       "layer.jpx",      "key.jpx",      "cref.jpx",     "lab_ep.jpx",     "ycck.jpx",
    };
    var files: [names.len][]u8 = undefined;
    var header_ends: [names.len]usize = undefined;
    for (names, 0..) |name, i| {
        files[i] = try readFixture(dir, name);
        header_ends[i] = std.mem.indexOf(u8, files[i], "\xFF\x90").? + 14;
    }
    defer for (files) |b| gpa.free(b);
    var prng = std.Random.DefaultPrng.init(0x6a7078);
    const rand = prng.random();
    // Bytes of marker codes (Part 1, HT and Part 2), style bits and limits.
    const special = [_]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x0F, 0x10, 0x20, 0x40, 0x4F, 0x50, 0x51, 0x52, 0x59, 0x5A, 0x5B, 0x5C, 0x70, 0x71, 0x72, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7F, 0x80, 0x81, 0x8F, 0x90, 0x91, 0x92, 0x93, 0xC0, 0xD9, 0xFE, 0xFF };
    const opts: Options = .{ .max_samples = 1 << 16, .max_pixels = 1 << 16 };
    const work = try gpa.alloc(u8, 1 << 14);
    defer gpa.free(work);
    for (0..5000) |iter| {
        const which = iter % names.len;
        const src = files[which];
        var len = src.len;
        @memcpy(work[0..len], src);
        for (0..1 + rand.uintLessThan(usize, 6)) |_| {
            // Half the edits hit the headers, where every byte matters.
            const pos = if (rand.boolean()) rand.uintLessThan(usize, header_ends[which]) else rand.uintLessThan(usize, len);
            work[pos] = if (rand.boolean()) special[rand.uintLessThan(usize, special.len)] else rand.int(u8);
        }
        if (rand.uintLessThan(u8, 4) == 0) len = rand.uintLessThan(usize, len + 1);
        var o = opts;
        if (rand.boolean()) o.reduce_to = .{ rand.uintLessThan(u32, 40), rand.uintLessThan(u32, 40) };
        if (decode(gpa, work[0..len], o)) |img| {
            var i = img;
            try testing.expectEqual(@as(usize, i.width) * i.height * i.channels() * @as(usize, if (i.bits > 8) 2 else 1), i.data.len);
            i.deinit(gpa);
        } else |_| {}
        _ = info(work[0..len]) catch {};
    }
}

test "garbage input never crashes" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    const opts: Options = .{ .max_samples = 1 << 16, .max_pixels = 1 << 16 };
    var work: [3000]u8 = undefined;
    // A valid main header for a 64x64 image of three components in 2x2
    // tiles, then random tile-parts.
    const head = "\xFF\x4F\xFF\x51\x00\x2F\x00\x00\x00\x00\x00\x40\x00\x00\x00\x40\x00\x00\x00\x00\x00\x00\x00\x00" ++
        "\x00\x00\x00\x20\x00\x00\x00\x20\x00\x00\x00\x00\x00\x00\x00\x00\x00\x03\x07\x01\x01\x07\x01\x01\x07\x01\x01" ++
        "\xFF\x52\x00\x0C\x06\x00\x00\x03\x01\x03\x02\x02\x00\x01" ++
        "\xFF\x5C\x00\x13\x40\x40\x48\x48\x50\x48\x48\x50\x48\x48\x50\x48\x48\x50\x48\x48\x50";
    for (0..600) |iter| {
        var len = rand.uintLessThan(usize, work.len);
        rand.bytes(work[0..len]);
        if (iter % 2 == 0) {
            @memcpy(work[0..head.len], head);
            var pos: usize = head.len;
            while (pos + 14 < work.len and rand.uintLessThan(u8, 8) != 0) {
                const n = 14 + rand.uintLessThan(usize, 300);
                if (pos + n > work.len) break;
                @memcpy(work[pos..][0..4], "\xFF\x90\x00\x0A");
                std.mem.writeInt(u16, work[pos + 4 ..][0..2], rand.uintLessThan(u16, 5), .big);
                std.mem.writeInt(u32, work[pos + 6 ..][0..4], @intCast(n), .big);
                work[pos + 10] = rand.uintLessThan(u8, 3);
                work[pos + 11] = 0;
                @memcpy(work[pos + 12 ..][0..2], "\xFF\x93");
                pos += n;
            }
            len = @max(len, pos);
        }
        if (decode(gpa, work[0..len], opts)) |img| {
            var i = img;
            i.deinit(gpa);
        } else |_| {}
    }
}

/// `src` (a codestream) with the main header's marker segments passed
/// through `edit`, which returns the segment to keep (marker and length
/// included).
fn editMainHeader(gpa: Allocator, src: []const u8, edit: *const fn (Allocator, []const u8) anyerror![]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try out.appendSlice(gpa, src[0..2]);
    var pos: usize = 2;
    while (src[pos + 1] != 0x90) {
        const seg = src[pos..][0 .. 2 + be16(src, pos + 2)];
        try out.appendSlice(gpa, try edit(arena_state.allocator(), seg));
        pos += seg.len;
    }
    try out.appendSlice(gpa, src[pos..]);
    return out.toOwnedSlice(gpa);
}

/// An MCT marker segment with an array of f32 or i16 values.
fn testMct(a: Allocator, imct: u16, comptime T: type, values: []const T) ![]const u8 {
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, &.{ 0xFF, 0x74, 0, 0, 0, 0 });
    std.mem.writeInt(u16, try body.addManyAsArray(a, 2), imct, .big);
    try body.appendSlice(a, &.{ 0, 0 });
    const U = if (T == f32) u32 else u16;
    for (values) |v| std.mem.writeInt(U, try body.addManyAsArray(a, @sizeOf(T)), @bitCast(v), .big);
    std.mem.writeInt(u16, body.items[2..4], @intCast(body.items.len - 2), .big);
    return body.items;
}

test "component transform arrays at the limits of i64" {
    try testing.expectEqual(0, divFloorWrap(7, 0));
    try testing.expectEqual(std.math.minInt(i64), divFloorWrap(std.math.minInt(i64), -1));
    try testing.expectEqual(-4, divFloorWrap(7, -2));
    try testing.expectEqual(3, divFloorWrap(7, 2));

    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    // Decorrelation values that int() makes minInt: 2 td wrapped to 0, a
    // division by zero.
    const mct = try readFixture(dir, "p2_mct.j2k");
    defer gpa.free(mct);
    const div0 = try editMainHeader(gpa, mct, struct {
        fn f(a: Allocator, seg: []const u8) anyerror![]const u8 {
            if (seg[1] != 0x74 or be16(seg, 6) & 0xFF != 1) return seg;
            return testMct(a, 0x0800 | 0x0100 | 1, f32, &@as([12]f32, @splat(-1e19)));
        }
    }.f);
    defer gpa.free(div0);
    // A dependency transform with maxInt and -1 in its array, a missing
    // first input and an offset of -1: minInt / -1.
    const dep = try readFixture(dir, "p2_dep.j2k");
    defer gpa.free(dep);
    const minint = try editMainHeader(gpa, dep, struct {
        fn f(a: Allocator, seg: []const u8) anyerror![]const u8 {
            if (seg[1] == 0x74) {
                if (be16(seg, 6) & 0xFF == 3) return testMct(a, 0x0800 | 3, f32, &.{ 1e19, -1, 1, 1, 1 });
                return testMct(a, 0x0200 | 4, i16, &.{ -1, 0, 0 });
            }
            if (seg[1] != 0x75) return seg;
            const copy = try a.dupe(u8, seg);
            const i = std.mem.indexOf(u8, copy, "\x00\x03\x00\x01\x02").?;
            copy[i + 2] = 99;
            return copy;
        }
    }.f);
    defer gpa.free(minint);
    for ([_][]const u8{ div0, minint }) |bytes| {
        var img = try decode(gpa, bytes, .{});
        img.deinit(gpa);
    }
}

/// A codestream of one 8-bit component: SIZ, COD (`layers`, no
/// decomposition levels, 4x4 code-blocks), QCD, then one tile-part whose
/// packet data is `packets` bytes of 0x80.
fn testLayers(gpa: Allocator, w: u32, h: u32, layers: u16, packets: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\xFF\x4F\xFF\x51\x00\x29\x00\x00");
    for ([_]u32{ w, h, 0, 0, w, h, 0, 0 }) |v| std.mem.writeInt(u32, try out.addManyAsArray(gpa, 4), v, .big);
    try out.appendSlice(gpa, "\x00\x01\x07\x01\x01");
    try out.appendSlice(gpa, &.{ 0xFF, 0x52, 0, 12, 0, 0, @intCast(layers >> 8), @intCast(layers & 0xFF), 0, 0, 0, 0, 0, 1 });
    try out.appendSlice(gpa, "\xFF\x5C\x00\x04\x40\x40");
    try out.appendSlice(gpa, "\xFF\x90\x00\x0A\x00\x00\x00\x00\x00\x00\x00\x01\xFF\x93");
    try out.appendNTimes(gpa, 0x80, packets);
    try out.appendSlice(gpa, "\xFF\xD9");
    return out.toOwnedSlice(gpa);
}

test "packet headers pay for every code-block they visit" {
    const gpa = testing.allocator;
    // 65535 layers of one-byte packets over a precinct of 64 x 64
    // code-blocks: each packet visited all 4096 for one unit of work.
    const bytes = try testLayers(gpa, 256, 256, 65535, 65535);
    defer gpa.free(bytes);
    const budget = 1 << 22;
    var img = try decodeBudget(gpa, bytes, .{}, budget);
    img.deinit(gpa);
    // Stopped by the budget, some 64 packets in.
    try testing.expect(last_work > budget);
}

test "progressions over components without precincts" {
    const gpa = testing.allocator;
    // 300 components sub-sampled so that the first tile has no sample of
    // any, and 32 POC entries over 65535 layers, 33 resolutions and all
    // components: 2 * 10^10 empty iterations.
    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(gpa);
    const nc = 300;
    try cs.appendSlice(gpa, "\xFF\x4F\xFF\x51");
    std.mem.writeInt(u16, try cs.addManyAsArray(gpa, 2), 38 + 3 * nc, .big);
    try cs.appendSlice(gpa, "\x00\x00");
    for ([_]u32{ 256, 1, 1, 0, 254, 1, 1, 0 }) |v| std.mem.writeInt(u32, try cs.addManyAsArray(gpa, 4), v, .big);
    std.mem.writeInt(u16, try cs.addManyAsArray(gpa, 2), nc, .big);
    for (0..nc) |_| try cs.appendSlice(gpa, &.{ 7, 255, 1 });
    try cs.appendSlice(gpa, "\xFF\x52\x00\x0C\x00\x00\xFF\xFF\x00\x00\x04\x04\x00\x01");
    try cs.appendSlice(gpa, "\xFF\x5C\x00\x04\x40\x40");
    try cs.appendSlice(gpa, &.{ 0xFF, 0x5F, 0x01, 0x22 });
    for (0..32) |_| try cs.appendSlice(gpa, &.{ 0, 0, 0, 0xFF, 0xFF, 33, 0, 0, 0 });
    try cs.appendSlice(gpa, "\xFF\x90\x00\x0A\x00\x00\x00\x00\x00\x0E\x00\x01\xFF\x93\xFF\xD9");
    if (decode(gpa, cs.items, .{})) |img| {
        var i = img;
        i.deinit(gpa);
    } else |err| try testing.expectEqual(error.InvalidJpx, err);
    // The pairs of resolutions and components were scanned once per entry.
    try testing.expect(last_work >= 32 * 33 * nc and last_work < 1 << 20);
}

test {
    _ = htj2k;
    _ = jpxcolour;
}
