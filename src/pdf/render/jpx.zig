//! JPEG 2000 decoder for JPXDecode image streams (ISO/IEC 15444-1).
//!
//! Reads raw codestreams (J2K) and JP2/JPX files. In a file the boxes are
//! walked for the colour specification (enumerated sRGB, greyscale, sYCC
//! and CMYK; ICC profiles are handed to the caller), palettes (pclr with
//! cmap), channel definitions (cdef: channel order and opacity) and the
//! first contiguous codestream box; other boxes are ignored.
//!
//! The codestream decoder implements Part 1: any image, tile and component
//! geometry (offsets, sub-sampled components), signed and unsigned
//! components of 1 to 16 bits, tiles and tile-parts in any order, COD, COC,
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
//! Part 2 extensions (custom component transforms and wavelet kernels) are
//! not implemented and components deeper than 16 bits return
//! error.Unsupported.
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
const Allocator = std.mem.Allocator;
const htj2k = @import("htj2k.zig");

pub const Error = error{ InvalidJpx, Unsupported, ImageTooLarge } || Allocator.Error;

/// Images with more components return error.Unsupported (the format allows
/// 16384; PDF colour spaces have at most 32 plus an opacity channel).
pub const max_components = 64;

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
};

pub const Space = enum {
    /// No usable colour specification (a raw codestream, or an unknown
    /// enumerated space): the channel count decides.
    unknown,
    gray,
    /// sRGB, and sYCC, which is converted to RGB.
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
    /// palettes are expanded, channel definitions applied and sYCC is
    /// converted to RGB. Without channel definitions every channel counts.
    color_channels: u8,
    /// An opacity channel follows the colour channels.
    alpha: Alpha = .none,
    /// Bits per sample (1-16), the same for every channel. Samples are
    /// unsigned: signed components are offset by half their range.
    bits: u5,
    /// Interleaved samples, rows top to bottom: one byte per sample when
    /// bits ≤ 8, two (big-endian) otherwise.
    data: []u8,
    space: Space = .unknown,
    /// The ICC profile of a colour specification box (space == .icc),
    /// pointing into the input bytes.
    icc: ?[]const u8 = null,
    /// Resolution levels dropped (Options): the image is about 2^reduced
    /// times smaller than its full size.
    reduced: u5 = 0,

    pub fn channels(img: Image) usize {
        return @as(usize, img.color_channels) + @intFromBool(img.alpha != .none);
    }

    pub fn deinit(img: *Image, gpa: Allocator) void {
        gpa.free(img.data);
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
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try parseFile(arena, bytes);
    if (file.codestream.len > std.math.maxInt(u32)) return error.ImageTooLarge;
    var d: Decoder = .{ .gpa = gpa, .arena = arena, .bytes = file.codestream, .opts = opts };
    defer d.deinit();
    d.budget = (1 << 28) + 1024 * @as(u64, bytes.len);
    try d.readMainHeader();
    try d.readTileParts();
    try d.setup();
    try d.decodeTiles();
    return assemble(gpa, &d, &file.jp2);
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

// JP2 boxes

const box_jp2h = 0x6A703268;
const box_jp2c = 0x6A703263;
const box_colr = 0x636F6C72;
const box_pclr = 0x70636C72;
const box_cmap = 0x636D6170;
const box_cdef = 0x63646566;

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

/// What the JP2 header says about the codestream's components.
const Jp2 = struct {
    /// colr METH: 0 when there is no usable colour specification.
    method: u8 = 0,
    enumcs: u32 = 0,
    icc: ?[]const u8 = null,
    palette: ?Palette = null,
    cmap: ?[]const Cmap = null,
    cdef: ?[]const Cdef = null,
};

const File = struct {
    codestream: []const u8,
    jp2: Jp2 = .{},
};

fn parseFile(arena: Allocator, bytes: []const u8) Error!File {
    if (bytes.len >= 4 and be32(bytes, 0) == 0xFF4FFF51) return .{ .codestream = bytes };
    var file: File = .{ .codestream = &.{} };
    var found = false;
    var have_header = false;
    var pos: usize = 0;
    while (nextBox(bytes, &pos)) |box| {
        switch (box.typ) {
            box_jp2h => if (!have_header) {
                have_header = true;
                try parseJp2Header(arena, box.body, &file.jp2);
            },
            box_jp2c => if (!found) {
                found = true;
                file.codestream = box.body;
            },
            else => {},
        }
        if (found and have_header) break;
    }
    if (!found or file.codestream.len < 4 or be32(file.codestream, 0) != 0xFF4FFF51) {
        // Not a JP2 file (or a damaged one): look for the codestream itself.
        const i = std.mem.indexOf(u8, bytes, "\xFF\x4F\xFF\x51") orelse return error.InvalidJpx;
        file.codestream = bytes[i..];
    }
    return file;
}

fn parseJp2Header(arena: Allocator, body: []const u8, jp2: *Jp2) Allocator.Error!void {
    var pos: usize = 0;
    var have_colr = false;
    while (nextBox(body, &pos)) |box| {
        const b = box.body;
        switch (box.typ) {
            box_colr => if (!have_colr and b.len >= 3) {
                // Only the first specification counts (JP2); JPX readers
                // may pick another one, which this one does not.
                switch (b[0]) {
                    1 => if (b.len >= 7) {
                        jp2.method = 1;
                        jp2.enumcs = be32(b, 3);
                        have_colr = true;
                    },
                    2, 3 => {
                        jp2.method = b[0];
                        jp2.icc = b[3..];
                        have_colr = true;
                    },
                    else => {},
                }
            },
            box_pclr => if (jp2.palette == null) {
                jp2.palette = try parsePalette(arena, b);
            },
            box_cmap => if (jp2.cmap == null and b.len >= 4) {
                const n = b.len / 4;
                const m = try arena.alloc(Cmap, n);
                for (m, 0..) |*e, i| e.* = .{ .comp = be16(b, 4 * i), .palette = b[4 * i + 2] == 1, .column = b[4 * i + 3] };
                jp2.cmap = m;
            },
            box_cdef => if (jp2.cdef == null and b.len >= 2) {
                const n = @min(be16(b, 0), (b.len - 2) / 6);
                const c = try arena.alloc(Cdef, n);
                for (c, 0..) |*e, i| e.* = .{ .channel = be16(b, 2 + 6 * i), .typ = be16(b, 4 + 6 * i), .assoc = be16(b, 6 + 6 * i) };
                jp2.cdef = c;
            },
            else => {},
        }
    }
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
};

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
    if (nc == 0 or body.len < 36 + 3 * @as(usize, nc)) return error.InvalidJpx;
    if (nc > max_components) return error.Unsupported;
    const ntx = ceilDiv(x1 - tx0, tw);
    const nty = ceilDiv(y1 - ty0, th);
    // Isot is 16 bits and 65535 is reserved.
    if (ntx * nty > 65535) return error.InvalidJpx;
    const comps = try arena.alloc(Comp, nc);
    for (comps, 0..) |*c, i| {
        const s = body[36 + 3 * i];
        c.* = .{ .prec = (s & 0x7F) + 1, .signed = s & 0x80 != 0, .dx = body[37 + 3 * i], .dy = body[38 + 3 * i] };
        if (c.dx == 0 or c.dy == 0 or c.prec > 38) return error.InvalidJpx;
        if (c.prec > 16) return error.Unsupported;
    }
    return .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1, .tx0 = tx0, .ty0 = ty0, .tw = tw, .th = th, .ntx = @intCast(ntx), .nty = @intCast(nty), .comps = comps };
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
    levels: u8 = 0,
    /// Code-block width and height exponents.
    xcb: u8 = 6,
    ycb: u8 = 6,
    cblk: u8 = 0,
    reversible: bool = true,
    /// Precinct size exponents per resolution: PPx | PPy << 4.
    precincts: [33]u8 = @splat(0xFF),
};

const Cod = struct {
    order: u8 = 0,
    layers: u16 = 1,
    mct: bool = false,
    sop: bool = false,
    eph: bool = false,
    style: Style = .{},
};

const Quant = struct {
    /// 0 no quantisation, 1 scalar derived, 2 scalar expounded.
    style: u8 = 0,
    guard: u8 = 2,
    n: u8 = 0,
    exp: [97]u8 = @splat(0),
    mant: [97]u16 = @splat(0),
};

const Poc = struct { rs: u8, cs: u16, lye: u16, re: u8, ce: u16, order: u8 };

fn parseStyle(sp: []const u8, custom_precincts: bool) Error!Style {
    if (sp.len < 5) return error.InvalidJpx;
    if (sp[0] > 32 or sp[1] > 8 or sp[2] > 8 or sp[1] + sp[2] > 8) return error.InvalidJpx;
    var s: Style = .{
        .levels = sp[0],
        .xcb = sp[1] + 2,
        .ycb = sp[2] + 2,
        .cblk = sp[3],
    };
    s.reversible = switch (sp[4]) {
        0 => false,
        1 => true,
        else => return error.Unsupported, // Part 2 wavelet kernels
    };
    if (custom_precincts) {
        if (sp.len < 5 + @as(usize, s.levels) + 1) return error.InvalidJpx;
        for (0..@as(usize, s.levels) + 1) |r| {
            var v = sp[5 + r];
            // Only the lowest resolution may have 1-sample precincts.
            if (r > 0) {
                if (v & 0x0F == 0) v |= 0x01;
                if (v & 0xF0 == 0) v |= 0x10;
            }
            s.precincts[r] = v;
        }
    }
    return s;
}

fn parseCod(body: []const u8) Error!Cod {
    if (body.len < 5) return error.InvalidJpx;
    const scod = body[0];
    const c: Cod = .{
        .order = body[1],
        .layers = be16(body, 2),
        .mct = body[4] != 0,
        .sop = scod & 2 != 0,
        .eph = scod & 4 != 0,
        .style = try parseStyle(body[5..], scod & 1 != 0),
    };
    if (c.order > 4 or c.layers == 0) return error.InvalidJpx;
    return c;
}

fn parseQuant(body: []const u8) Error!Quant {
    if (body.len < 1) return error.InvalidJpx;
    var q: Quant = .{ .style = body[0] & 0x1F, .guard = body[0] >> 5 };
    switch (q.style) {
        0 => {
            const n = @min(body.len - 1, 97);
            if (n == 0) return error.InvalidJpx;
            for (0..n) |i| q.exp[i] = body[1 + i] >> 3;
            q.n = @intCast(n);
        },
        1, 2 => {
            const n = @min((body.len - 1) / 2, @as(usize, if (q.style == 1) 1 else 97));
            if (n == 0) return error.InvalidJpx;
            for (0..n) |i| {
                const v = be16(body, 1 + 2 * i);
                q.exp[i] = @intCast(v >> 11);
                q.mant[i] = v & 0x7FF;
            }
            q.n = @intCast(n);
        },
        else => return error.InvalidJpx,
    }
    return q;
}

/// Coding parameters of the main header or of one tile.
const Params = struct {
    cod: ?*Cod = null,
    coc: []?*Style = &.{},
    qcd: ?*Quant = null,
    qcc: []?*Quant = &.{},
    /// ROI shift per component; null where no RGN marker set one.
    rgn: []?u8 = &.{},
    pocs: std.ArrayList(Poc) = .empty,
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
                error.OutOfMemory, error.Unsupported => return err,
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
                c.* = try parseCod(body);
                p.cod = c;
            },
            0x53 => {
                var pos: usize = 0;
                const ci = d.compIndex(body, &pos) orelse return error.InvalidJpx;
                if (body.len < pos + 1) return error.InvalidJpx;
                const s = try a.create(Style);
                s.* = try parseStyle(body[pos + 1 ..], body[pos] & 1 != 0);
                if (p.coc.len == 0) {
                    p.coc = try a.alloc(?*Style, nc);
                    @memset(p.coc, null);
                }
                p.coc[ci] = s;
            },
            0x5C => {
                const q = try a.create(Quant);
                q.* = try parseQuant(body);
                p.qcd = q;
            },
            0x5D => {
                var pos: usize = 0;
                const ci = d.compIndex(body, &pos) orelse return error.InvalidJpx;
                const q = try a.create(Quant);
                q.* = try parseQuant(body[pos..]);
                if (p.qcc.len == 0) {
                    p.qcc = try a.alloc(?*Quant, nc);
                    @memset(p.qcc, null);
                }
                p.qcc[ci] = q;
            },
            0x5E => {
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
            else => {},
        }
    }

    /// Records the tile-parts and parses their headers. Stops quietly at
    /// the first damage it cannot step over.
    fn readTileParts(d: *Decoder) Error!void {
        const b = d.bytes;
        var pos = d.tiles_pos;
        while (pos + 12 <= b.len) {
            if (b[pos] != 0xFF or b[pos + 1] != 0x90 or be16(b, pos + 2) != 10) {
                if (b[pos] == 0xFF and b[pos + 1] == 0xD9) break;
                // Damaged: resume at the next plausible SOT.
                pos = findSot(b, pos + 1) orelse break;
                continue;
            }
            const start = pos;
            const isot = be16(b, pos + 4);
            const psot = be32(b, pos + 6);
            pos += 12;
            var end: usize = b.len;
            if (psot != 0) {
                if (psot < 14) {
                    pos = findSot(b, start + 1) orelse break;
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
                        error.OutOfMemory, error.Unsupported => return err,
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
        if (d.main.coc.len > c) if (d.main.coc[c]) |s| return s;
        if (d.main.cod) |cod| return &cod.style;
        return null;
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

    /// Decoded size of the image at `reduce` levels down.
    fn reducedSize(d: *const Decoder, reduce: u32) [2]u64 {
        const s = d.siz;
        return .{ ceilShr(s.x1, reduce) - ceilShr(s.x0, reduce), ceilShr(s.y1, reduce) - ceilShr(s.y0, reduce) };
    }

    fn compSize(d: *const Decoder, c: usize, reduce: u32) [2]u64 {
        const s = d.siz;
        const comp = s.comps[c];
        return .{
            ceilShr(ceilDiv(s.x1, comp.dx), reduce) - ceilShr(ceilDiv(s.x0, comp.dx), reduce),
            ceilShr(ceilDiv(s.y1, comp.dy), reduce) - ceilShr(ceilDiv(s.y0, comp.dy), reduce),
        };
    }

    /// Whether the image and every component have samples at `reduce`
    /// levels down (and every level above).
    fn usable(d: *const Decoder, reduce: u32) bool {
        var r: u32 = 0;
        while (r <= reduce) : (r += 1) {
            const sz = d.reducedSize(r);
            if (sz[0] == 0 or sz[1] == 0) return false;
            for (0..d.siz.comps.len) |c| {
                const cs = d.compSize(c, r);
                if (cs[0] == 0 or cs[1] == 0) return false;
            }
        }
        return true;
    }

    fn samples(d: *const Decoder, reduce: u32) u64 {
        var n: u64 = 0;
        for (0..d.siz.comps.len) |c| {
            const sz = d.compSize(c, reduce);
            n += sz[0] * sz[1];
        }
        return n;
    }

    /// Picks the resolution and allocates the component planes.
    fn setup(d: *Decoder) Error!void {
        // Every tile-component must have the levels to drop.
        var min_levels: u32 = 32;
        for (0..d.siz.comps.len) |c| {
            if (d.styleFor(null, c)) |s| min_levels = @min(min_levels, s.levels);
        }
        for (d.tiles) |t| {
            const h = t orelse continue;
            if (h.parts.items.len == 0) continue;
            for (0..d.siz.comps.len) |c| {
                if (d.styleFor(h, c)) |s| min_levels = @min(min_levels, s.levels);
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
        const nc = d.siz.comps.len;
        d.planes = try d.gpa.alloc([]u16, nc);
        @memset(d.planes, &.{});
        d.plane_w = try d.arena.alloc(u32, nc);
        d.plane_h = try d.arena.alloc(u32, nc);
        for (0..nc) |c| {
            const sz = d.compSize(c, reduce);
            d.plane_w[c] = @intCast(sz[0]);
            d.plane_h[c] = @intCast(sz[1]);
            d.planes[c] = try d.gpa.alloc(u16, sz[0] * sz[1]);
            // What a tile without data decodes to.
            @memset(d.planes[c], @as(u16, 1) << @intCast(d.siz.comps[c].prec - 1));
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

/// Offset of the next "FF 90 00 0A" after `from`.
fn findSot(b: []const u8, from: usize) ?usize {
    var p = from;
    while (p + 4 <= b.len) : (p += 1) {
        p = std.mem.indexOfScalarPos(u8, b, p, 0xFF) orelse return null;
        if (p + 4 <= b.len and b[p + 1] == 0x90 and b[p + 2] == 0 and b[p + 3] == 10) return p;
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
    /// Coefficients at resolution dres - 1 (i32, or f32 bit patterns for
    /// the 9/7 wavelet), w × h in the usual subband layout before the
    /// inverse transform and in image order after it.
    w: u32 = 0,
    h: u32 = 0,
    coefs: []i32 = &.{},
};

const Res = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    /// Precinct size exponents.
    ppx: u5,
    ppy: u5,
    /// pw × ph precincts, the first one at (pgx, pgy) in precinct units.
    pw: u32,
    ph: u32,
    pgx: u32,
    pgy: u32,
    /// Code-block size exponents (in subband coordinates).
    cbw: u5,
    cbh: u5,
    nbands: u8,
    bands: [3]Band,
    prec: []PrecSlot,
};

const Band = struct {
    /// 0 LL, 1 HL, 2 LH, 3 HH.
    orient: u2,
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    /// Where the subband starts in TileComp.coefs.
    xoff: u32,
    yoff: u32,
    /// Magnitude bit-planes Mb (without the ROI shift).
    mb: u8,
    /// Quantisation step (9/7 only).
    step: f32,
};

const PrecSlot = struct {
    p: ?*Precinct = null,
    /// Layer of the precinct's next packet.
    next_layer: u16 = 0,
};

const Precinct = struct {
    bands: [3]PrecBand,
};

const PrecBand = struct {
    /// Code-blocks nx × ny, the first one at (cx0, cy0) in code-block units.
    cx0: u32 = 0,
    cy0: u32 = 0,
    nx: u32 = 0,
    ny: u32 = 0,
    incl: TagTree = .{},
    zbp: TagTree = .{},
    blocks: []Block = &.{},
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
/// style_bypass the first ten passes form one segment and then each pair
/// of raw passes and each cleanup pass are segments of their own.
fn segmentPasses(cblk: u8, k: u32) u32 {
    if (cblk & style_termall != 0) return 1;
    if (cblk & style_bypass != 0) {
        if (k < 10) return 10 - k;
        return if ((k - 10) % 3 == 0) 2 else 1;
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

    fn initComp(t: *Tile, tc: *TileComp, c: usize, style: *const Style, quant: *const Quant, roi: u8, nprec: *u64) (Allocator.Error || error{Skip})!void {
        const comp = t.d.siz.comps[c];
        const levels: u32 = style.levels;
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
        };
        for (tc.res, 0..) |*res, ri| {
            const r: u32 = @intCast(ri);
            const shift = levels - r;
            const pp = style.precincts[r];
            res.* = .{
                .x0 = @intCast(ceilShr(tc.x0, shift)),
                .y0 = @intCast(ceilShr(tc.y0, shift)),
                .x1 = @intCast(ceilShr(tc.x1, shift)),
                .y1 = @intCast(ceilShr(tc.y1, shift)),
                .ppx = @intCast(pp & 15),
                .ppy = @intCast(pp >> 4),
                .pw = 0,
                .ph = 0,
                .pgx = 0,
                .pgy = 0,
                .cbw = undefined,
                .cbh = undefined,
                .nbands = if (r == 0) 1 else 3,
                .bands = undefined,
                .prec = &.{},
            };
            if (res.x1 > res.x0 and res.y1 > res.y0) {
                res.pgx = res.x0 >> res.ppx;
                res.pgy = res.y0 >> res.ppy;
                res.pw = @intCast(ceilShr(res.x1, res.ppx) - res.pgx);
                res.ph = @intCast(ceilShr(res.y1, res.ppy) - res.pgy);
            }
            const n = @as(u64, res.pw) * res.ph;
            nprec.* += n;
            if (nprec.* > max_precincts) return error.Skip;
            t.d.work += n;
            const cell_x: u5 = if (r == 0) res.ppx else res.ppx - 1;
            const cell_y: u5 = if (r == 0) res.ppy else res.ppy - 1;
            res.cbw = @intCast(@min(style.xcb, cell_x));
            res.cbh = @intCast(@min(style.ycb, cell_y));
            res.prec = try t.a.alloc(PrecSlot, @intCast(n));
            @memset(res.prec, .{});
            for (0..res.nbands) |bi| {
                const orient: u2 = if (r == 0) 0 else @intCast(bi + 1);
                const xob: u32 = orient & 1;
                const yob: u32 = orient >> 1;
                var band: Band = undefined;
                band.orient = orient;
                if (r == 0) {
                    band.x0 = res.x0;
                    band.y0 = res.y0;
                    band.x1 = res.x1;
                    band.y1 = res.y1;
                    band.xoff = 0;
                    band.yoff = 0;
                } else {
                    const nb = levels - r + 1;
                    band.x0 = bandCoord(tc.x0, nb, xob);
                    band.y0 = bandCoord(tc.y0, nb, yob);
                    band.x1 = bandCoord(tc.x1, nb, xob);
                    band.y1 = bandCoord(tc.y1, nb, yob);
                    const low = tc.res[r - 1];
                    band.xoff = if (xob == 1) low.x1 - low.x0 else 0;
                    band.yoff = if (yob == 1) low.y1 - low.y0 else 0;
                }
                const qi: usize = if (r == 0) 0 else 1 + 3 * (r - 1) + bi;
                var e: i32 = undefined;
                var mant: u16 = 0;
                const last = @as(usize, quant.n) - 1;
                switch (quant.style) {
                    1 => {
                        // Derived: E-5, with nb = levels - r + 1 (levels for LL).
                        e = @as(i32, quant.exp[0]) - (if (r == 0) 0 else @as(i32, @intCast(r)) - 1);
                        mant = quant.mant[0];
                    },
                    else => {
                        e = quant.exp[@min(qi, last)];
                        mant = quant.mant[@min(qi, last)];
                    },
                }
                e = @max(e, 0);
                band.mb = @intCast(std.math.clamp(@as(i32, quant.guard) + e - 1, 0, 60));
                const gain: i32 = switch (orient) {
                    0 => 0,
                    1, 2 => 1,
                    3 => 2,
                };
                const rb = @as(i32, comp.prec) + gain;
                band.step = std.math.ldexp(1.0 + @as(f32, @floatFromInt(mant)) / 2048.0, rb - e);
                res.bands[bi] = band;
            }
        }
    }

    /// Allocates a precinct's code-blocks and tag trees at its first packet.
    fn newPrecinct(t: *Tile, res: *const Res, r: u32, pi: usize) Stop!*Precinct {
        const prec = try t.a.create(Precinct);
        const i: u64 = pi % res.pw;
        const j: u64 = pi / res.pw;
        for (0..res.nbands) |bi| {
            const band = &res.bands[bi];
            const pb = &prec.bands[bi];
            pb.* = .{};
            const cell_x: u6 = if (r == 0) res.ppx else res.ppx - 1;
            const cell_y: u6 = if (r == 0) res.ppy else res.ppy - 1;
            const px0 = @max(band.x0, (res.pgx + i) << cell_x);
            const px1 = @min(band.x1, (res.pgx + i + 1) << cell_x);
            const py0 = @max(band.y0, (res.pgy + j) << cell_y);
            const py1 = @min(band.y1, (res.pgy + j + 1) << cell_y);
            if (px0 >= px1 or py0 >= py1) continue;
            pb.cx0 = @intCast(px0 >> res.cbw);
            pb.cy0 = @intCast(py0 >> res.cbh);
            pb.nx = @intCast(ceilShr(px1, res.cbw) - pb.cx0);
            pb.ny = @intCast(ceilShr(py1, res.cbh) - pb.cy0);
            const n = @as(usize, pb.nx) * pb.ny;
            t.d.work += n;
            t.blocks += n;
            if (t.blocks > max_blocks) return error.Stop;
            pb.incl = try .init(t.a, pb.nx, pb.ny);
            pb.zbp = try .init(t.a, pb.nx, pb.ny);
            pb.blocks = try t.a.alloc(Block, n);
            @memset(pb.blocks, .{});
        }
        return prec;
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
        for (progs) |pg| {
            const lye = @min(pg.lye, t.cod.layers);
            const ce = @min(pg.ce, t.comps.len);
            const re = @min(pg.re, 33);
            if (pg.cs >= ce or pg.rs >= re or lye == 0) continue;
            switch (pg.order) {
                0 => for (0..lye) |l| {
                    for (pg.rs..re) |r| for (pg.cs..ce) |c| try t.allPrecincts(@intCast(l), c, r);
                },
                1 => for (pg.rs..re) |r| {
                    for (0..lye) |l| for (pg.cs..ce) |c| try t.allPrecincts(@intCast(l), c, r);
                },
                else => try t.byPosition(pg, lye, ce, re),
            }
        }
    }

    fn allPrecincts(t: *Tile, l: u16, c: usize, r: usize) Stop!void {
        const tc = &t.comps[c];
        if (r >= tc.nres) return;
        for (0..tc.res[r].prec.len) |p| try t.packet(l, c, r, p);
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
                const levelno: u32 = tc.nres - 1 - @as(u32, @intCast(r));
                for (0..res.ph) |j| for (0..res.pw) |i| {
                    t.d.work += 1;
                    try entries.append(gpa, .{
                        .x = hitPos(res.x0, res.ppx, res.pgx, i, levelno, tc.comp.dx, t.x0),
                        .y = hitPos(res.y0, res.ppy, res.pgy, j, levelno, tc.comp.dy, t.y0),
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
                const np = try t.newPrecinct(res, @intCast(r), p);
                slot.p = np;
                break :blk np;
            };
            try t.header(&br, tc, res, prec, l);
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
    fn header(t: *Tile, br: *Bits, tc: *const TileComp, res: *const Res, prec: *Precinct, l: u16) Stop!void {
        const cblk = tc.style.cblk;
        const ht = cblk & style_ht != 0;
        for (0..res.nbands) |bi| {
            const pb = &prec.bands[bi];
            const mb: u32 = @as(u32, res.bands[bi].mb) + tc.roi;
            for (0..pb.ny) |j| for (0..pb.nx) |i| {
                const blk = &pb.blocks[j * pb.nx + i];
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
                        if (z > mb or br.overrun) return error.Stop;
                    }
                    if (z > mb) return error.Stop;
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
                            const n = @min(left, segmentPasses(style, total));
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
/// precinct's start scaled back to the reference grid.
fn hitPos(r0: u32, pp: u5, pg: u32, i: usize, levelno: u32, sub: u8, t0: u32) u64 {
    const mask = (@as(u64, 1) << pp) - 1;
    if (i == 0 and r0 & mask != 0) return t0;
    const sh: u7 = @intCast(@as(u32, pp) + levelno);
    const v = ((@as(u128, pg) + i) << sh) * sub;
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
fn decodeBlock(d: *Decoder, tc: *TileComp, band: *const Band, blk: *const Block, x0: u32, y0: u32, x1: u32, y1: u32, data: []const u8, chunks: []const Chunk) Allocator.Error!void {
    const w = x1 - x0;
    const h = y1 - y0;
    const numbps: u32 = blk.numbps;
    if (numbps == 0 or numbps > 97 or w == 0 or h == 0) return;
    // Values are kept with one fractional bit in an i64: bit-planes below
    // the top 61 (only there with large ROI shifts) are not decoded.
    const drop: u6 = @intCast(numbps -| 61);
    const t1 = &d.t1;
    try t1.start(d.gpa, w, h, band.orient, tc.style.cblk & style_vsc != 0);
    if (blk.coder == .ht) {
        if (!try decodeHt(d, blk, w, h, numbps, drop, tc.style.cblk & style_vsc != 0, data, chunks)) return;
    } else {
        // Part 1 code-blocks of mixed tile-components have neither bypass
        // nor termination on each pass (the bits mean something else).
        var cblk = tc.style.cblk;
        if (cblk & style_ht != 0) cblk &= ~@as(u8, style_bypass | style_termall | style_ht | style_mixed);
        const passes = @min(blk.passes, 3 * (numbps - drop) - 2);
        d.work += @as(u64, w) * h * passes;
        var k: u32 = 0;
        var ci = blk.first;
        while (k < passes and ci != no_chunk) {
            // Gather one codeword segment.
            const want = segmentPasses(cblk, k);
            d.seg_buf.clearRetainingCapacity();
            var got: u32 = 0;
            while (ci != no_chunk and got < want) {
                const ch = chunks[ci];
                try d.seg_buf.appendSlice(d.gpa, data[ch.start..][0..ch.len]);
                got += ch.passes;
                ci = ch.next;
            }
            try d.seg_buf.appendSlice(d.gpa, &.{ 0xFF, 0xFF });
            const raw = cblk & style_bypass != 0 and k >= 10 and passKind(k) != .clean;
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
    const step = band.step * 0.5;
    const reversible = tc.style.reversible;
    const roi: u7 = @intCast(@min(tc.roi, 37));
    for (0..h) |y| {
        const src = t1.data[y * w ..][0..w];
        const dst = tc.coefs[(oy + y) * tc.w + ox ..][0..w];
        if (roi == 0 and drop == 0) {
            if (reversible) {
                for (src, dst) |v, *o| o.* = @intCast(std.math.clamp(@divTrunc(v, 2), std.math.minInt(i32), std.math.maxInt(i32)));
            } else {
                for (src, dst) |v, *o| o.* = @bitCast(@as(f32, @floatFromInt(v)) * step);
            }
            continue;
        }
        // ROI: coefficients at or above 2^roi were shifted up (Annex H).
        for (src, dst) |v0, *o| {
            var v: i128 = @as(i128, v0) << drop;
            if (roi != 0 and @abs(v) >= @as(u128, 1) << (roi + 1)) v = if (v < 0) -(-v >> roi) else v >> roi;
            o.* = if (reversible)
                @intCast(std.math.clamp(@divTrunc(v, 2), std.math.minInt(i32), std.math.maxInt(i32)))
            else
                @bitCast(@as(f32, @floatFromInt(v)) * step);
        }
    }
}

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

        /// Synthesises resolutions 1 .. dres-1 in place.
        fn run(c: []E, stride: usize, res: []const Res, dres: u32, xs: []E, xv: []V) void {
            for (1..dres) |r| {
                const rr = res[r];
                const rl = res[r - 1];
                const w: usize = rr.x1 - rr.x0;
                const h: usize = rr.y1 - rr.y0;
                if (w == 0 or h == 0) continue;
                const cas_x: u1 = @intCast(rr.x0 & 1);
                const cas_y: u1 = @intCast(rr.y0 & 1);
                for (0..h) |y| row(c[y * stride ..][0..w], rl.x1 - rl.x0, cas_x, xs);
                columns(c, stride, w, h, rl.y1 - rl.y0, cas_y, xv);
            }
        }
    };
}

// Tile decoding

fn decodeTile(d: *Decoder, a: Allocator, index: u32, h: *TileHeader) (Allocator.Error || error{Skip})!void {
    const s = d.siz;
    const cod = h.params.cod orelse d.main.cod orelse return error.Skip;
    const p: u64 = index % s.ntx;
    const q: u64 = index / s.ntx;
    var t: Tile = .{
        .d = d,
        .a = a,
        .x0 = @intCast(@max(s.tx0 + p * s.tw, s.x0)),
        .y0 = @intCast(@max(s.ty0 + q * s.th, s.y0)),
        .x1 = @intCast(@min(s.tx0 + (p + 1) * s.tw, s.x1)),
        .y1 = @intCast(@min(s.ty0 + (q + 1) * s.th, s.y1)),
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
        const style = d.styleFor(h, c) orelse return error.Skip;
        const quant = d.quantFor(h, c) orelse return error.Skip;
        if (style.levels < d.reduce) return error.Skip;
        try t.initComp(tc, c, style, quant, d.roiFor(h, c), &nprec);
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
        tc.coefs = try a.alloc(i32, @as(usize, tc.w) * tc.h);
        @memset(tc.coefs, 0);
        for (tc.res[0..tc.dres]) |*res| {
            for (res.prec) |slot| {
                const prec = slot.p orelse continue;
                for (0..res.nbands) |bi| {
                    const band = &res.bands[bi];
                    const pb = &prec.bands[bi];
                    for (0..pb.ny) |j| for (0..pb.nx) |i| {
                        const blk = &pb.blocks[j * pb.nx + i];
                        if (blk.first == no_chunk) continue;
                        if (d.work > d.budget) break;
                        const cx: u64 = pb.cx0 + i;
                        const cy: u64 = pb.cy0 + j;
                        const bx0: u32 = @intCast(@max(band.x0, cx << res.cbw));
                        const bx1: u32 = @intCast(@min(band.x1, (cx + 1) << res.cbw));
                        const by0: u32 = @intCast(@max(band.y0, cy << res.cbh));
                        const by1: u32 = @intCast(@min(band.y1, (cy + 1) << res.cbh));
                        if (bx0 >= bx1 or by0 >= by1) continue;
                        try decodeBlock(d, tc, band, blk, bx0, by0, bx1, by1, data, t.chunks.items);
                    };
                }
            }
        }
    }

    // Inverse wavelet transforms.
    var maxdim: usize = 0;
    for (t.comps) |*tc| maxdim = @max(maxdim, tc.w, tc.h);
    const xs = try a.alloc(i32, maxdim + 8);
    const xv = try a.alloc(@Vector(lanes, i32), maxdim + 8);
    for (t.comps) |*tc| {
        if (tc.style.reversible) {
            Synthesis(i32).run(tc.coefs, tc.w, tc.res, tc.dres, xs, xv);
        } else {
            Synthesis(f32).run(floats(tc.coefs), tc.w, tc.res, tc.dres, floats(xs), @ptrCast(xv));
        }
    }

    // Component transform (Annex G).
    if (cod.mct and t.comps.len >= 3) {
        const c = t.comps[0..3];
        const same = c[1].w == c[0].w and c[2].w == c[0].w and c[1].h == c[0].h and c[2].h == c[0].h and
            c[1].style.reversible == c[0].style.reversible and c[2].style.reversible == c[0].style.reversible;
        if (same and c[0].style.reversible) {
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

    // DC level shift, clipping and the component planes.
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
        const pw = d.plane_w[ci];
        const plane = d.planes[ci];
        for (0..tc.h) |y| {
            const dst = plane[(top.y0 - py0 + y) * pw + (top.x0 - px0) ..][0..tc.w];
            const src = tc.coefs[y * tc.w ..][0..tc.w];
            if (tc.style.reversible) {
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

fn floats(s: []i32) []f32 {
    return @as([*]f32, @ptrCast(s.ptr))[0..s.len];
}

/// The tile-parts' data, or their PPM packet headers, as one buffer.
fn concat(a: Allocator, parts: []const Part, ppm: bool) Allocator.Error![]const u8 {
    if (parts.len == 1) return if (ppm) parts[0].ppm orelse &.{} else parts[0].data;
    var out: std.ArrayList(u8) = .empty;
    for (parts) |part| try out.appendSlice(a, if (ppm) part.ppm orelse &.{} else part.data);
    return out.items;
}

// Output

/// A channel of the output: a component, or a palette column indexed by one.
const Source = struct {
    comp: usize,
    /// Palette column values, already unsigned and at most 16 bits.
    lut: ?[]const u32 = null,
    prec: u8,
};

fn assemble(gpa: Allocator, d: *Decoder, jp2: *const Jp2) Error!Image {
    const size = d.reducedSize(d.reduce);
    const width: u32 = @intCast(size[0]);
    const height: u32 = @intCast(size[1]);
    const comps = d.siz.comps;
    const a = d.arena;

    // Channels: the components, or what the component mapping box makes
    // of them through the palette.
    var srcs: [max_components]Source = undefined;
    var nsrc: usize = 0;
    if (if (d.opts.palette) jp2.cmap else null) |cmap| {
        for (cmap) |e| {
            if (nsrc == max_components) break;
            if (e.comp >= comps.len) continue;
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
                srcs[nsrc] = .{ .comp = e.comp, .lut = lut, .prec = @min(bits, 16) };
            } else {
                srcs[nsrc] = .{ .comp = e.comp, .prec = comps[e.comp].prec };
            }
            nsrc += 1;
        }
    }
    if (nsrc == 0) {
        for (comps, 0..) |c, i| srcs[i] = .{ .comp = i, .prec = c.prec };
        nsrc = comps.len;
    }

    // Channel definitions: colour channels by association, and opacity.
    var sel: [max_components]usize = undefined;
    var ncolor: usize = 0;
    var alpha: Alpha = .none;
    var alpha_src: usize = 0;
    if (jp2.cdef) |cdef| {
        for (1..nsrc + 1) |assoc| {
            for (cdef) |e| {
                if (e.typ == 0 and e.assoc == assoc and e.channel < nsrc) {
                    sel[ncolor] = e.channel;
                    ncolor += 1;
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
    if (ncolor == 0) {
        for (0..nsrc) |i| {
            if (alpha != .none and i == alpha_src) continue;
            sel[ncolor] = i;
            ncolor += 1;
        }
    }
    if (ncolor == 0) return error.InvalidJpx;
    // A channel definition box may name a channel twice.
    if (ncolor == max_components) alpha = .none;
    const nout = ncolor + @intFromBool(alpha != .none);
    if (alpha != .none) sel[ncolor] = alpha_src;

    var space: Space = .unknown;
    var sycc = false;
    switch (jp2.method) {
        1 => switch (jp2.enumcs) {
            12 => space = .cmyk,
            16 => space = .srgb,
            17 => space = .gray,
            18 => if (ncolor >= 3) {
                space = .srgb;
                sycc = true;
            },
            else => {},
        },
        2, 3 => space = .icc,
        else => {},
    }

    var bits: u8 = 1;
    for (sel[0..nout]) |si| bits = @max(bits, srcs[si].prec);
    const wide = bits > 8;
    const out_max: u32 = (@as(u32, 1) << @intCast(bits)) - 1;
    const total = @as(usize, width) * height * nout;
    const data = try gpa.alloc(u8, if (wide) 2 * total else total);
    errdefer gpa.free(data);

    // Nearest component sample for every output column, per channel.
    const x0r = ceilShr(d.siz.x0, d.reduce);
    const y0r = ceilShr(d.siz.y0, d.reduce);
    const xmaps = try a.alloc([]u32, nout);
    for (xmaps, sel[0..nout]) |*m, si| {
        const c = srcs[si].comp;
        const dx = comps[c].dx;
        const cx0 = ceilShr(ceilDiv(d.siz.x0, dx), d.reduce);
        m.* = try a.alloc(u32, width);
        for (m.*, 0..) |*v, x| {
            const cx = (x0r + x) / dx;
            v.* = @intCast(std.math.clamp(@as(i64, @intCast(cx)) - @as(i64, @intCast(cx0)), 0, d.plane_w[c] - 1));
        }
    }
    const row = try a.alloc(u32, @as(usize, width) * nout);
    for (0..height) |y| {
        for (0..nout) |o| {
            const s = srcs[sel[o]];
            const c = s.comp;
            const dy = comps[c].dy;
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
        if (sycc) yccToRgb(row, nout, srcs[sel[0]].prec, srcs[sel[1]].prec, srcs[sel[2]].prec);
        const out = data[y * width * nout * @as(usize, if (wide) 2 else 1) ..];
        for (0..nout) |o| {
            const p = if (sycc and o < 3) srcs[sel[0]].prec else srcs[sel[o]].prec;
            const in_max: u32 = (@as(u32, 1) << @intCast(p)) - 1;
            var x: usize = o;
            while (x < row.len) : (x += nout) {
                var v = row[x];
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
        .icc = if (space == .icc) jp2.icc else null,
        .reduced = d.reduce,
    };
}

/// sYCC to sRGB in place for the first three channels of a row, the way
/// OpenJPEG's tools convert it.
fn yccToRgb(row: []u32, n: usize, py: u8, pb: u8, pr: u8) void {
    const max: i32 = (@as(i32, 1) << @intCast(py)) - 1;
    const ob: i32 = @as(i32, 1) << @intCast(pb - 1);
    const or_: i32 = @as(i32, 1) << @intCast(pr - 1);
    var i: usize = 0;
    while (i + 2 < row.len) : (i += n) {
        const y: i32 = @intCast(row[i]);
        const cb: f32 = @floatFromInt(@as(i32, @intCast(row[i + 1])) - ob);
        const cr: f32 = @floatFromInt(@as(i32, @intCast(row[i + 2])) - or_);
        const r = y + @as(i32, @intFromFloat(1.402 * cr));
        const g = y - @as(i32, @intFromFloat(0.344 * cb + 0.714 * cr));
        const b = y + @as(i32, @intFromFloat(1.772 * cb));
        row[i] = @intCast(std.math.clamp(r, 0, max));
        row[i + 1] = @intCast(std.math.clamp(g, 0, max));
        row[i + 2] = @intCast(std.math.clamp(b, 0, max));
    }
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

/// Fails unless `got` is within `tol` of `want` everywhere (samples of 1 or
/// 2 bytes) and within 0.1 on average.
fn expectNear(name: []const u8, got: []const u8, want: []const u8, wide: bool, tol: u32) !void {
    if (got.len != want.len) {
        std.debug.print("{s}: {d} bytes, reference has {d}\n", .{ name, got.len, want.len });
        return error.TestUnexpectedResult;
    }
    const n = if (wide) got.len / 2 else got.len;
    var max: u32 = 0;
    var sum: u64 = 0;
    for (0..n) |i| {
        const g = sampleAt(got, wide, i);
        const w = sampleAt(want, wide, i);
        const diff = if (g > w) g - w else w - g;
        max = @max(max, diff);
        sum += diff;
    }
    if (max > tol or sum * 10 > n) {
        std.debug.print("{s}: max difference {d}, total {d} over {d} samples\n", .{ name, max, sum, n });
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
            // OpenJPEG computes the 9/7 wavelet in a different order.
            try expectNear(ref.file, img.data, try pamSamples(pam), img.bits > 8, 2);
        }
        count += 1;
    }
    try testing.expect(count >= 40);
}

test "JP2 colour specifications, palettes and channel definitions" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    const Want = struct { file: []const u8, space: Space, color: u8, alpha: Alpha = .none };
    const cases = [_]Want{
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
    };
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

test "unsupported features" {
    const gpa = testing.allocator;
    var dir = try openFixtureDir();
    defer dir.close(testing.io);
    const bytes = try readFixture(dir, "rev53.j2k");
    defer gpa.free(bytes);
    const copy = try gpa.dupe(u8, bytes);
    defer gpa.free(copy);
    // Components deeper than 16 bits.
    @memcpy(copy, bytes);
    const siz = 4;
    try testing.expectEqual(0x51, copy[siz - 1]);
    copy[siz + 2 + 36] = 19;
    try testing.expectError(error.Unsupported, decode(gpa, copy, .{}));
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
    try testing.expectEqual(10, segmentPasses(style_bypass, 0));
    try testing.expectEqual(1, segmentPasses(style_bypass, 9));
    try testing.expectEqual(2, segmentPasses(style_bypass, 10));
    try testing.expectEqual(1, segmentPasses(style_bypass, 12));
    try testing.expectEqual(2, segmentPasses(style_bypass, 13));
    try testing.expectEqual(1, segmentPasses(style_bypass | style_termall, 3));
    try testing.expectEqual(std.math.maxInt(u32), segmentPasses(style_reset, 40));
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
    for ([_][]const u8{ "rev53.j2k", "irr97.j2k", "tiles.j2k", "ppm.j2k", "tp_order.j2k", "styles.j2k", "rgba.jp2", "palette.jp2", "sub420.j2k", "ht_tiles.j2k", "ht_sets.j2k", "ht_mixed.j2k" }) |name| {
        const bytes = try readFixture(dir, name);
        defer gpa.free(bytes);
        const cs = std.mem.indexOf(u8, bytes, "\xFF\x4F\xFF\x51").?;
        const siz_end = cs + 4 + be16(bytes, cs + 4);
        const want = try decode(gpa, bytes, .{});
        var full = want;
        defer full.deinit(gpa);
        var cut: usize = 0;
        while (cut <= bytes.len) : (cut += if (cut < siz_end + 64) 1 else 7) {
            if (decode(gpa, bytes[0..cut], .{})) |img| {
                var i = img;
                defer i.deinit(gpa);
                try testing.expectEqual(full.width, i.width);
                try testing.expectEqual(full.data.len, i.data.len);
            } else |err| {
                // Once SIZ is complete there is always an image (the JP2
                // header boxes may still be cut short).
                if (cut >= siz_end and !(std.mem.endsWith(u8, name, ".jp2") and err == error.InvalidJpx)) {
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
    const names = [_][]const u8{ "rev53.j2k", "irr97.j2k", "tiles.j2k", "rpcl.j2k", "ppm.j2k", "ppt.j2k", "tp_order.j2k", "styles.j2k", "styles97.j2k", "coc_qcc.j2k", "roi.j2k", "sub_mixed.j2k", "signed12.j2k", "rgba.jp2", "palette.jp2", "sycc.jp2", "ht_irr.j2k", "ht_tiles.j2k", "ht_refine.j2k", "ht_vsc.j2k", "ht_sets.j2k", "ht_mixed.j2k" };
    var files: [names.len][]u8 = undefined;
    var header_ends: [names.len]usize = undefined;
    for (names, 0..) |name, i| {
        files[i] = try readFixture(dir, name);
        header_ends[i] = std.mem.indexOf(u8, files[i], "\xFF\x90").? + 14;
    }
    defer for (files) |b| gpa.free(b);
    var prng = std.Random.DefaultPrng.init(0x6a7078);
    const rand = prng.random();
    const special = [_]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x0F, 0x10, 0x20, 0x40, 0x4F, 0x51, 0x52, 0x5C, 0x7F, 0x80, 0x8F, 0x90, 0x91, 0x92, 0x93, 0xD9, 0xFE, 0xFF };
    const opts: Options = .{ .max_samples = 1 << 16, .max_pixels = 1 << 16 };
    const work = try gpa.alloc(u8, 1 << 14);
    defer gpa.free(work);
    for (0..3000) |iter| {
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

test {
    _ = htj2k;
}
