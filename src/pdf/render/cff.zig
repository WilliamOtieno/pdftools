//! Compact Font Format (Adobe Technical Note #5176) with Type 2 charstrings
//! (#5177): bare CFF font sets as embedded in PDF (FontFile3 /Type1C and
//! /CIDFontType0C), OpenType 'CFF ' tables (an OTTO wrapper is unwrapped)
//! and the renderer's substitute fonts.
//!
//! The first font of the set is parsed, name-keyed or CID-keyed. Outlines
//! come out in em units: the FontMatrix (in CID-keyed fonts combined with
//! the glyph's Font DICT matrix) is applied.
//!
//!   var font = try cff.Font.parse(gpa, bytes);
//!   defer font.deinit();
//!   const gid = font.gidForName("A") orelse 0;
//!   try font.glyphPath(gid, &path);
//!   const advance = font.advanceWidth(gid);
//!
//! Font data is untrusted: every read is bounds-checked, and the
//! charstring interpreter caps its stack (48), subroutine nesting (10),
//! executed operators and outline points. A failed glyph leaves the path
//! as it was.

const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");
const encnames = @import("encnames.zig");
const type1 = @import("type1.zig");

/// InvalidFont: the data is not a usable CFF font. UnsupportedFont: CFF2 or
/// an unknown CharstringType. BadCharstring: one glyph's charstring is
/// malformed or exceeds a limit. GlyphNotFound: glyph id out of range.
pub const Error = error{ InvalidFont, UnsupportedFont, BadCharstring, GlyphNotFound } || Allocator.Error;

/// Type 2 argument stack limit.
const max_stack = 48;
/// Type 2 transient array size.
const transient_size = 32;
/// FDSelect stores FD indices as bytes.
const max_fds = 256;
const no_glyph = std.math.maxInt(u16);
const default_matrix: geom.Matrix = .{ .a = 0.001, .d = 0.001 };

fn readU16(d: []const u8, pos: usize) u16 {
    return std.mem.readInt(u16, d[pos..][0..2], .big);
}

fn readU32(d: []const u8, pos: usize) u32 {
    return std.mem.readInt(u32, d[pos..][0..4], .big);
}

/// A CFF INDEX: count, offset size, offsets, data.
const Index = struct {
    buf: []const u8,
    count: u32 = 0,
    off_size: u8 = 1,
    off_pos: usize = 0,
    /// Offsets are relative to this position (the byte before the data).
    base: usize = 0,
    /// First byte after the INDEX.
    end: usize = 0,

    fn empty(buf: []const u8) Index {
        return .{ .buf = buf };
    }

    fn parse(buf: []const u8, pos: usize) Error!Index {
        if (pos > buf.len or buf.len - pos < 2) return error.InvalidFont;
        const count = readU16(buf, pos);
        if (count == 0) return .{ .buf = buf, .end = pos + 2 };
        if (buf.len - pos < 3) return error.InvalidFont;
        const off_size = buf[pos + 2];
        if (off_size < 1 or off_size > 4) return error.InvalidFont;
        const off_pos = pos + 3;
        const off_len = (@as(usize, count) + 1) * off_size;
        if (buf.len - off_pos < off_len) return error.InvalidFont;
        var ix: Index = .{ .buf = buf, .count = count, .off_size = off_size, .off_pos = off_pos, .base = off_pos + off_len - 1 };
        const last = ix.offset(count);
        if (last < 1 or last > buf.len - ix.base) return error.InvalidFont;
        ix.end = ix.base + last;
        return ix;
    }

    fn offset(ix: *const Index, i: u32) usize {
        const p = ix.off_pos + @as(usize, i) * ix.off_size;
        var v: usize = 0;
        for (ix.buf[p..][0..ix.off_size]) |b| v = v << 8 | b;
        return v;
    }

    /// Element `i`, or null if absent or its offsets are inconsistent.
    fn get(ix: *const Index, i: usize) ?[]const u8 {
        if (i >= ix.count) return null;
        const a = ix.offset(@intCast(i));
        const b = ix.offset(@intCast(i + 1));
        if (a < 1 or b < a or ix.base + b > ix.end) return null;
        return ix.buf[ix.base + a .. ix.base + b];
    }
};

// ---------------------------------------------------------------------------
// DICT data

const DictEntry = struct { op: u16, args: []const f64 };

/// Iterates the operators of a DICT with their operands.
const Dict = struct {
    data: []const u8,
    pos: usize = 0,
    stack: [max_stack]f64 = undefined,
    n: usize = 0,

    fn next(d: *Dict) Error!?DictEntry {
        d.n = 0;
        while (d.pos < d.data.len) {
            const b0 = d.data[d.pos];
            d.pos += 1;
            if (b0 <= 21) {
                var op: u16 = b0;
                if (b0 == 12) {
                    if (d.pos >= d.data.len) return error.InvalidFont;
                    op = 0x0C00 | @as(u16, d.data[d.pos]);
                    d.pos += 1;
                }
                return .{ .op = op, .args = d.stack[0..d.n] };
            }
            const rest = d.data.len - d.pos;
            const v: f64 = switch (b0) {
                28 => blk: {
                    if (rest < 2) return error.InvalidFont;
                    d.pos += 2;
                    break :blk @floatFromInt(std.mem.readInt(i16, d.data[d.pos - 2 ..][0..2], .big));
                },
                29 => blk: {
                    if (rest < 4) return error.InvalidFont;
                    d.pos += 4;
                    break :blk @floatFromInt(std.mem.readInt(i32, d.data[d.pos - 4 ..][0..4], .big));
                },
                30 => try d.real(),
                32...246 => @floatFromInt(@as(i32, b0) - 139),
                247...254 => blk: {
                    if (rest < 1) return error.InvalidFont;
                    const w: i32 = d.data[d.pos];
                    d.pos += 1;
                    break :blk @floatFromInt(if (b0 <= 250) (@as(i32, b0) - 247) * 256 + w + 108 else -(@as(i32, b0) - 251) * 256 - w - 108);
                },
                else => return error.InvalidFont,
            };
            if (d.n >= d.stack.len) return error.InvalidFont;
            d.stack[d.n] = v;
            d.n += 1;
        }
        return null;
    }

    /// Real number: nibbles 0-9, a '.', b 'E', c 'E-', e '-', f end.
    fn real(d: *Dict) Error!f64 {
        var buf: [64]u8 = undefined;
        var len: usize = 0;
        while (true) {
            if (d.pos >= d.data.len) return error.InvalidFont;
            const byte = d.data[d.pos];
            d.pos += 1;
            for ([2]u8{ byte >> 4, byte & 15 }) |nib| {
                const s: []const u8 = switch (nib) {
                    0...9 => "0123456789"[nib..][0..1],
                    0xA => ".",
                    0xB => "E",
                    0xC => "E-",
                    0xD => "",
                    0xE => "-",
                    else => {
                        // Tolerate a dangling exponent ("1.5E").
                        var s = buf[0..len];
                        while (s.len > 0 and (s[s.len - 1] == 'E' or s[s.len - 1] == '-')) s.len -= 1;
                        const v = std.fmt.parseFloat(f64, s) catch return 0;
                        return if (std.math.isFinite(v)) v else 0;
                    },
                };
                if (len + s.len <= buf.len) {
                    @memcpy(buf[len..][0..s.len], s);
                    len += s.len;
                }
            }
        }
    }
};

/// A non-negative integer operand usable as an offset or size.
fn offsetArg(args: []const f64) ?u32 {
    if (args.len == 0) return null;
    const v = args[args.len - 1];
    if (!(v >= 0 and v < 2147483648.0)) return null;
    return @intFromFloat(v);
}

fn matrixArg(args: []const f64) ?geom.Matrix {
    if (args.len < 6) return null;
    const m = geom.Matrix.fromArray(args[args.len - 6 ..][0..6].*);
    if (!m.isFinite() or m.det() == 0) return null;
    return m;
}

const TopDict = struct {
    charset: u32 = 0,
    encoding: u32 = 0,
    char_strings: ?u32 = null,
    private_size: u32 = 0,
    private_off: ?u32 = null,
    font_matrix: ?geom.Matrix = null,
    cid: bool = false,
    fd_array: ?u32 = null,
    fd_select: ?u32 = null,
    charstring_type: f64 = 2,

    /// Top DICT or Font DICT (FDArray entry: Private and FontMatrix).
    fn parse(bytes: []const u8) Error!TopDict {
        var t: TopDict = .{};
        var d: Dict = .{ .data = bytes };
        while (try d.next()) |e| {
            switch (e.op) {
                15 => t.charset = offsetArg(e.args) orelse t.charset,
                16 => t.encoding = offsetArg(e.args) orelse t.encoding,
                17 => t.char_strings = offsetArg(e.args),
                18 => if (e.args.len >= 2) {
                    t.private_size = offsetArg(e.args[0 .. e.args.len - 1]) orelse 0;
                    t.private_off = offsetArg(e.args);
                },
                0x0C06 => if (e.args.len > 0) {
                    t.charstring_type = e.args[0];
                },
                0x0C07 => t.font_matrix = matrixArg(e.args),
                0x0C1E => t.cid = true, // ROS
                0x0C24 => t.fd_array = offsetArg(e.args),
                0x0C25 => t.fd_select = offsetArg(e.args),
                else => {},
            }
        }
        return t;
    }
};

/// Per-Font-DICT data: subroutines, widths and the effective matrix.
const Fd = struct {
    subrs: Index,
    default_width: f64 = 0,
    nominal_width: f64 = 0,
    matrix: geom.Matrix,

    /// Private DICT at `off` (lenient: a broken one gives defaults).
    fn load(data: []const u8, size: u32, off: ?u32, matrix: geom.Matrix) Fd {
        var fd: Fd = .{ .subrs = .empty(data), .matrix = matrix };
        const start = off orelse return fd;
        if (start > data.len or size > data.len - start) return fd;
        var d: Dict = .{ .data = data[start..][0..size] };
        var subrs: ?u32 = null;
        while (d.next() catch null) |e| {
            switch (e.op) {
                19 => subrs = offsetArg(e.args),
                20 => if (e.args.len > 0) {
                    fd.default_width = e.args[0];
                },
                21 => if (e.args.len > 0) {
                    fd.nominal_width = e.args[0];
                },
                else => {},
            }
        }
        if (subrs) |rel| fd.subrs = Index.parse(data, @as(usize, start) + rel) catch .empty(data);
        return fd;
    }
};

/// Rough units per em of a matrix that scales down (1 otherwise).
fn unitsPerEm(m: geom.Matrix) f64 {
    const s = @max(@max(@abs(m.a), @abs(m.b)), @max(@abs(m.c), @abs(m.d)));
    if (!(s > 0 and s < 1)) return 1;
    return @round(1 / s);
}

/// The matrix of a CID-keyed glyph: its Font DICT matrix followed by the
/// top one, either defaulting to [0.001 0 0 0.001 0 0]. When both scale
/// to units per em (typically both 0.001) the product would scale twice,
/// so it is rescaled by the smaller units per em, as FreeType does.
fn combineMatrix(top: ?geom.Matrix, fd: ?geom.Matrix) geom.Matrix {
    const t = top orelse default_matrix;
    const s = fd orelse default_matrix;
    var m = geom.Matrix.mul(s, t);
    const ut = unitsPerEm(t);
    const us = unitsPerEm(s);
    if (ut > 1 and us > 1) {
        const k = @min(ut, us);
        m = .{ .a = m.a * k, .b = m.b * k, .c = m.c * k, .d = m.d * k, .e = m.e * k, .f = m.f * k };
    }
    if (!m.isFinite() or m.det() == 0) return default_matrix;
    return m;
}

/// The CFF table of an OpenType font, if `data` is one.
fn sfntCff(data: []const u8) ?[]const u8 {
    if (data.len < 12 or !std.mem.eql(u8, data[0..4], "OTTO")) return null;
    const n = readU16(data, 4);
    for (0..n) |k| {
        const rec = 12 + k * 16;
        if (rec + 16 > data.len) return null;
        if (std.mem.eql(u8, data[rec..][0..4], "CFF ")) {
            const off = readU32(data, rec + 8);
            const len = readU32(data, rec + 12);
            if (off > data.len or len > data.len - off) return null;
            return data[off..][0..len];
        }
    }
    return null;
}

/// The first font of a CFF FontSet, name-keyed or CID-keyed.
pub const Font = struct {
    gpa: Allocator,
    is_cid: bool,
    num_glyphs: u32,
    /// Top-level FontMatrix (default 0.001 scale).
    font_matrix: geom.Matrix,
    /// Name-keyed fonts: built-in encoding, code -> glyph id (null = not encoded).
    encoding: [256]?u16,
    charstring_type: u8,
    char_strings: Index,
    global_subrs: Index,
    strings: Index,
    /// Glyph id -> SID (name-keyed) or CID (CID-keyed).
    charset: []u16,
    /// Font DICTs; name-keyed fonts have one, from the top-level Private DICT.
    fds: []Fd,
    /// Glyph id -> index into `fds` (CID-keyed fonts; empty otherwise).
    fd_select: []u8,
    /// Glyph name -> glyph id (name-keyed fonts).
    names: std.StringHashMapUnmanaged(u16),
    /// CID -> glyph id, `no_glyph` if absent (CID-keyed fonts).
    cid_map: []u16,

    /// Parse the first font of a bare CFF FontSet (or of the CFF table of an
    /// OpenType font). Slices may point into `data`, which must outlive the Font.
    pub fn parse(gpa: Allocator, input: []const u8) Error!Font {
        const data = sfntCff(input) orelse input;
        if (data.len < 4) return error.InvalidFont;
        if (data[0] != 1) return if (data[0] == 2) error.UnsupportedFont else error.InvalidFont;
        const hdr_size = data[2];
        if (hdr_size < 4) return error.InvalidFont;
        const names = try Index.parse(data, hdr_size);
        const tops = try Index.parse(data, names.end);
        const strings = try Index.parse(data, tops.end);
        const gsubrs = try Index.parse(data, strings.end);
        const top = try TopDict.parse(tops.get(0) orelse return error.InvalidFont);
        const char_strings = try Index.parse(data, top.char_strings orelse return error.InvalidFont);
        if (char_strings.count == 0) return error.InvalidFont;
        const ctype: u8 = if (top.charstring_type == 2) 2 else if (top.charstring_type == 1) 1 else return error.UnsupportedFont;

        var f: Font = .{
            .gpa = gpa,
            .is_cid = top.cid,
            .num_glyphs = char_strings.count,
            .font_matrix = top.font_matrix orelse default_matrix,
            .encoding = @splat(null),
            .charstring_type = ctype,
            .char_strings = char_strings,
            .global_subrs = gsubrs,
            .strings = strings,
            .charset = &.{},
            .fds = &.{},
            .fd_select = &.{},
            .names = .empty,
            .cid_map = &.{},
        };
        errdefer f.deinit();
        f.charset = try parseCharset(gpa, data, top.charset, f.num_glyphs, top.cid);

        if (top.cid) {
            const fda = try Index.parse(data, top.fd_array orelse return error.InvalidFont);
            const n_fds = @min(fda.count, max_fds);
            if (n_fds == 0) return error.InvalidFont;
            f.fds = try gpa.alloc(Fd, n_fds);
            for (f.fds, 0..) |*fd, i| {
                const fdict = TopDict.parse(fda.get(i) orelse "") catch TopDict{};
                fd.* = .load(data, fdict.private_size, fdict.private_off, combineMatrix(top.font_matrix, fdict.font_matrix));
            }
            f.fd_select = try parseFdSelect(gpa, data, top.fd_select, f.num_glyphs, n_fds);
            var max_cid: usize = 0;
            for (f.charset) |c| max_cid = @max(max_cid, c);
            f.cid_map = try gpa.alloc(u16, max_cid + 1);
            @memset(f.cid_map, no_glyph);
            for (f.charset, 0..) |cid, gid| {
                if (f.cid_map[cid] == no_glyph) f.cid_map[cid] = @intCast(gid);
            }
        } else {
            f.fds = try gpa.alloc(Fd, 1);
            f.fds[0] = .load(data, top.private_size, top.private_off, f.font_matrix);
            try f.names.ensureTotalCapacity(gpa, f.num_glyphs);
            for (f.charset, 0..) |sid, gid| {
                const name = f.sidName(sid) orelse continue;
                const gop = f.names.getOrPutAssumeCapacity(name);
                if (!gop.found_existing) gop.value_ptr.* = @intCast(gid);
            }
            f.parseEncoding(data, top.encoding);
        }
        return f;
    }

    /// Free everything `parse` allocated.
    pub fn deinit(f: *Font) void {
        const gpa = f.gpa;
        gpa.free(f.charset);
        gpa.free(f.fds);
        gpa.free(f.fd_select);
        f.names.deinit(gpa);
        gpa.free(f.cid_map);
        f.* = undefined;
    }

    /// Append the outline of glyph `gid` in em units. On error the path is
    /// left as it was.
    pub fn glyphPath(f: *const Font, gid: u32, path: *geom.Path) Error!void {
        if (gid >= f.num_glyphs) return error.GlyphNotFound;
        const cs = f.char_strings.get(gid) orelse return error.BadCharstring;
        const fd = f.fdFor(gid);
        const mark: type1.PathMark = .of(path);
        errdefer mark.restore(path);
        var out: type1.Outline = .{ .path = path, .m = fd.matrix };
        _ = try f.run(cs, fd, &out);
    }

    /// Advance width in em units, from the charstring width or
    /// defaultWidthX; null if the glyph does not exist or is broken.
    pub fn advanceWidth(f: *const Font, gid: u32) ?f64 {
        const cs = f.char_strings.get(gid) orelse return null;
        const fd = f.fdFor(gid);
        var out: type1.Outline = .{ .path = null, .m = fd.matrix };
        const w = f.run(cs, fd, &out) catch return null;
        return fd.matrix.applyVec(w, 0).x;
    }

    /// Glyph id of a glyph name (name-keyed fonts).
    pub fn gidForName(f: *const Font, name: []const u8) ?u16 {
        return f.names.get(name);
    }

    /// Glyph id of a CID: through the charset in CID-keyed fonts, the
    /// identity (within range) in name-keyed ones.
    pub fn gidForCid(f: *const Font, cid: u32) ?u16 {
        if (!f.is_cid) return if (cid < f.num_glyphs) @intCast(cid) else null;
        if (cid >= f.cid_map.len) return null;
        const g = f.cid_map[cid];
        return if (g == no_glyph) null else g;
    }

    /// Glyph name of a glyph id (name-keyed fonts).
    pub fn glyphName(f: *const Font, gid: u32) ?[]const u8 {
        if (f.is_cid or gid >= f.charset.len) return null;
        return f.sidName(f.charset[gid]);
    }

    fn sidName(f: *const Font, sid: u16) ?[]const u8 {
        if (sid < standard_strings.len) return standard_strings[sid];
        return f.strings.get(sid - standard_strings.len);
    }

    fn fdFor(f: *const Font, gid: u32) *const Fd {
        const i: usize = if (gid < f.fd_select.len) f.fd_select[gid] else 0;
        return &f.fds[i];
    }

    /// Charstring of the glyph that StandardEncoding maps `code` to (seac).
    fn stdGlyph(f: *const Font, code: u8) ?[]const u8 {
        const gid = f.gidForName(encnames.standard[code] orelse return null) orelse return null;
        return f.char_strings.get(gid);
    }

    /// Run a charstring into `out`; returns the advance width in charstring units.
    fn run(f: *const Font, cs: []const u8, fd: *const Fd, out: *type1.Outline) Error!f64 {
        if (f.charstring_type == 1) {
            const src: type1.Source = .{ .ctx = f, .subr = t1Subr, .std_glyph = t1StdGlyph };
            const met = try type1.runCharstring(src, cs, out);
            return met.width_x;
        }
        var ops: u32 = 0;
        var m: Machine = .{ .font = f, .fd = fd, .out = out, .ops = &ops, .allow_seac = !f.is_cid, .width = fd.default_width };
        _ = try m.exec(cs, 0);
        try out.closePath();
        return m.width;
    }

    fn t1Subr(ctx: *const anyopaque, i: usize) ?[]const u8 {
        const f: *const Font = @ptrCast(@alignCast(ctx));
        return f.fds[0].subrs.get(i);
    }

    fn t1StdGlyph(ctx: *const anyopaque, code: u8) ?[]const u8 {
        const f: *const Font = @ptrCast(@alignCast(ctx));
        return f.stdGlyph(code);
    }

    fn gidForSid(f: *const Font, sid: u16) ?u16 {
        for (f.charset, 0..) |s, gid| {
            if (s == sid) return @intCast(gid);
        }
        return null;
    }

    fn parseEncoding(f: *Font, data: []const u8, off: u32) void {
        switch (off) {
            0 => for (&f.encoding, encnames.standard) |*e, name| {
                e.* = f.gidForName(name orelse continue);
            },
            1 => for (&f.encoding, expert_encoding) |*e, sid| {
                if (sid != 0) e.* = f.gidForName(standard_strings[sid]);
            },
            else => f.parseCustomEncoding(data, off),
        }
    }

    fn parseCustomEncoding(f: *Font, data: []const u8, off: u32) void {
        if (data.len - @min(off, data.len) < 2) return;
        const format = data[off];
        var pos: usize = off + 1;
        var gid: u32 = 1;
        switch (format & 0x7F) {
            0 => {
                const n = data[pos];
                pos += 1;
                for (0..n) |_| {
                    if (pos >= data.len) return;
                    if (gid < f.num_glyphs) f.encoding[data[pos]] = @intCast(gid);
                    pos += 1;
                    gid += 1;
                }
            },
            1 => {
                const n = data[pos];
                pos += 1;
                for (0..n) |_| {
                    if (data.len - pos < 2) return;
                    const first: u32 = data[pos];
                    const left: u32 = data[pos + 1];
                    pos += 2;
                    for (first..first + left + 1) |code| {
                        if (code > 255) break;
                        if (gid < f.num_glyphs) f.encoding[code] = @intCast(gid);
                        gid += 1;
                    }
                }
            },
            else => return,
        }
        if (format & 0x80 == 0 or pos >= data.len) return;
        const n_sups = data[pos];
        pos += 1;
        for (0..n_sups) |_| {
            if (data.len - pos < 3) return;
            const code = data[pos];
            if (f.gidForSid(readU16(data, pos + 1))) |g| f.encoding[code] = g;
            pos += 3;
        }
    }
};

/// Glyph id -> SID (name-keyed) or CID. CID-keyed fonts with a predefined
/// charset (which makes no sense for them) get the identity.
fn parseCharset(gpa: Allocator, data: []const u8, off: u32, n: u32, cid: bool) Error![]u16 {
    const cs = try gpa.alloc(u16, n);
    errdefer gpa.free(cs);
    @memset(cs, 0);
    if (off <= 2) {
        for (cs, 0..) |*c, gid| c.* = if (cid) @intCast(gid) else switch (off) {
            0 => if (gid < 229) @intCast(gid) else 0,
            1 => if (gid < expert_charset.len) expert_charset[gid] else 0,
            else => if (gid < expert_subset_charset.len) expert_subset_charset[gid] else 0,
        };
        return cs;
    }
    if (off >= data.len) return error.InvalidFont;
    const format = data[off];
    var pos: usize = off + 1;
    var gid: usize = 1;
    switch (format) {
        0 => while (gid < n and data.len - pos >= 2) : (gid += 1) {
            cs[gid] = readU16(data, pos);
            pos += 2;
        },
        1, 2 => while (gid < n) {
            const size: usize = if (format == 1) 3 else 4;
            if (data.len - pos < size) break;
            const first: u32 = readU16(data, pos);
            const left: u32 = if (format == 1) data[pos + 2] else readU16(data, pos + 2);
            pos += size;
            var k: u32 = 0;
            while (k <= left and gid < n) : (k += 1) {
                cs[gid] = @truncate(first + k);
                gid += 1;
            }
        },
        else => return error.InvalidFont,
    }
    return cs;
}

/// Glyph id -> Font DICT index (formats 0 and 3); missing or broken data
/// selects Font DICT 0.
fn parseFdSelect(gpa: Allocator, data: []const u8, off: ?u32, n: u32, n_fds: usize) Error![]u8 {
    const sel = try gpa.alloc(u8, n);
    @memset(sel, 0);
    const start = off orelse return sel;
    if (start >= data.len) return sel;
    switch (data[start]) {
        0 => for (sel, 0..) |*s, gid| {
            const p = start + 1 + gid;
            if (p >= data.len) break;
            s.* = data[p];
        },
        3 => if (data.len - start >= 3) {
            const n_ranges = readU16(data, start + 1);
            var pos: usize = start + 3;
            for (0..n_ranges) |_| {
                if (data.len - pos < 5) break;
                const first = readU16(data, pos);
                const fd = data[pos + 2];
                const next = readU16(data, pos + 3);
                pos += 3;
                if (first < next) @memset(sel[@min(first, n)..@min(next, n)], fd);
            }
        },
        else => {},
    }
    for (sel) |*s| {
        if (s.* >= n_fds) s.* = 0;
    }
    return sel;
}

// ---------------------------------------------------------------------------
// Type 2 charstring interpreter

const Flow = enum { ret, end };

fn subrBias(count: u32) i32 {
    return if (count < 1240) 107 else if (count < 33900) 1131 else 32768;
}

const Machine = struct {
    font: *const Font,
    fd: *const Fd,
    out: *type1.Outline,
    ops: *u32,
    allow_seac: bool,
    /// Advance width in charstring units (defaultWidthX until a width operand).
    width: f64,
    width_done: bool = false,
    stack: [max_stack]f64 = undefined,
    sp: usize = 0,
    transient: [transient_size]f64 = @splat(0),
    stems: usize = 0,
    seed: u32 = 0x2545F491,

    fn push(m: *Machine, v: f64) Error!void {
        if (m.sp >= max_stack) return error.BadCharstring;
        m.stack[m.sp] = v;
        m.sp += 1;
    }

    fn pop(m: *Machine) Error!f64 {
        if (m.sp == 0) return error.BadCharstring;
        m.sp -= 1;
        return m.stack[m.sp];
    }

    /// At the first stack-clearing operator an extra leading operand is the
    /// advance width. Returns true when only the width was wanted.
    fn widthCheck(m: *Machine, extra: bool) bool {
        if (m.width_done) return false;
        m.width_done = true;
        if (extra and m.sp > 0) {
            m.width = m.fd.nominal_width + m.stack[0];
            std.mem.copyForwards(f64, m.stack[0 .. m.sp - 1], m.stack[1..m.sp]);
            m.sp -= 1;
        }
        return m.out.path == null;
    }

    fn need(m: *Machine, n: usize) Error![]const f64 {
        if (m.sp < n) return error.BadCharstring;
        return m.stack[0..m.sp];
    }

    fn rline(m: *Machine, dx: f64, dy: f64) Error!void {
        try m.out.lineTo(m.out.x + dx, m.out.y + dy);
    }

    fn rcurve(m: *Machine, dx1: f64, dy1: f64, dx2: f64, dy2: f64, dx3: f64, dy3: f64) Error!void {
        const x1 = m.out.x + dx1;
        const y1 = m.out.y + dy1;
        const x2 = x1 + dx2;
        const y2 = y1 + dy2;
        try m.out.curveTo(x1, y1, x2, y2, x2 + dx3, y2 + dy3);
    }

    fn exec(m: *Machine, cs: []const u8, depth: u32) Error!Flow {
        var i: usize = 0;
        while (i < cs.len) {
            m.ops.* += 1;
            if (m.ops.* > type1.max_glyph_ops) return error.BadCharstring;
            const v = cs[i];
            i += 1;
            switch (v) {
                32...246 => try m.push(@floatFromInt(@as(i32, v) - 139)),
                247...254 => {
                    if (i >= cs.len) return error.BadCharstring;
                    const w: i32 = cs[i];
                    i += 1;
                    try m.push(@floatFromInt(if (v <= 250) (@as(i32, v) - 247) * 256 + w + 108 else -(@as(i32, v) - 251) * 256 - w - 108));
                },
                28 => {
                    if (cs.len - i < 2) return error.BadCharstring;
                    try m.push(@floatFromInt(std.mem.readInt(i16, cs[i..][0..2], .big)));
                    i += 2;
                },
                255 => {
                    if (cs.len - i < 4) return error.BadCharstring;
                    const fixed = std.mem.readInt(i32, cs[i..][0..4], .big);
                    try m.push(@as(f64, @floatFromInt(fixed)) / 65536.0);
                    i += 4;
                },
                1, 3, 18, 23 => { // hstem, vstem, hstemhm, vstemhm
                    if (m.widthCheck(m.sp % 2 == 1)) return .end;
                    m.stems += m.sp / 2;
                    m.sp = 0;
                },
                19, 20 => { // hintmask, cntrmask (operands are implicit vstems)
                    if (m.widthCheck(m.sp % 2 == 1)) return .end;
                    m.stems += m.sp / 2;
                    m.sp = 0;
                    const bytes = (m.stems + 7) / 8;
                    if (cs.len - i < bytes) return error.BadCharstring;
                    i += bytes;
                },
                21 => { // rmoveto
                    if (m.widthCheck(m.sp > 2)) return .end;
                    const a = try m.need(2);
                    try m.out.moveTo(m.out.x + a[0], m.out.y + a[1]);
                    m.sp = 0;
                },
                22, 4 => { // hmoveto, vmoveto
                    if (m.widthCheck(m.sp > 1)) return .end;
                    const a = try m.need(1);
                    if (v == 22) try m.out.moveTo(m.out.x + a[0], m.out.y) else try m.out.moveTo(m.out.x, m.out.y + a[0]);
                    m.sp = 0;
                },
                5 => { // rlineto
                    const a = try m.need(2);
                    var k: usize = 0;
                    while (k + 2 <= a.len) : (k += 2) try m.rline(a[k], a[k + 1]);
                    m.sp = 0;
                },
                6, 7 => { // hlineto, vlineto: alternating
                    const a = try m.need(1);
                    var horizontal = v == 6;
                    for (a) |d| {
                        if (horizontal) try m.rline(d, 0) else try m.rline(0, d);
                        horizontal = !horizontal;
                    }
                    m.sp = 0;
                },
                8 => { // rrcurveto
                    const a = try m.need(6);
                    var k: usize = 0;
                    while (k + 6 <= a.len) : (k += 6) try m.rcurve(a[k], a[k + 1], a[k + 2], a[k + 3], a[k + 4], a[k + 5]);
                    m.sp = 0;
                },
                24 => { // rcurveline
                    const a = try m.need(8);
                    var k: usize = 0;
                    while (k + 6 <= a.len - 2) : (k += 6) try m.rcurve(a[k], a[k + 1], a[k + 2], a[k + 3], a[k + 4], a[k + 5]);
                    try m.rline(a[k], a[k + 1]);
                    m.sp = 0;
                },
                25 => { // rlinecurve
                    const a = try m.need(8);
                    var k: usize = 0;
                    while (k + 2 <= a.len - 6) : (k += 2) try m.rline(a[k], a[k + 1]);
                    try m.rcurve(a[k], a[k + 1], a[k + 2], a[k + 3], a[k + 4], a[k + 5]);
                    m.sp = 0;
                },
                26 => { // vvcurveto: dx1? {dya dxb dyb dyc}+
                    const a = try m.need(4);
                    var k: usize = a.len % 4;
                    var dx1: f64 = if (k > 0) a[0] else 0;
                    k = @min(k, 1);
                    while (k + 4 <= a.len) : (k += 4) {
                        try m.rcurve(dx1, a[k], a[k + 1], a[k + 2], 0, a[k + 3]);
                        dx1 = 0;
                    }
                    m.sp = 0;
                },
                27 => { // hhcurveto: dy1? {dxa dxb dyb dxc}+
                    const a = try m.need(4);
                    var k: usize = a.len % 4;
                    var dy1: f64 = if (k > 0) a[0] else 0;
                    k = @min(k, 1);
                    while (k + 4 <= a.len) : (k += 4) {
                        try m.rcurve(a[k], dy1, a[k + 1], a[k + 2], a[k + 3], 0);
                        dy1 = 0;
                    }
                    m.sp = 0;
                },
                30, 31 => { // vhcurveto, hvcurveto: alternating, optional final df
                    const a = try m.need(4);
                    var horizontal = v == 31;
                    var k: usize = 0;
                    while (k + 4 <= a.len) : (k += 4) {
                        const last: f64 = if (a.len - k == 5) a[k + 4] else 0;
                        if (horizontal) {
                            try m.rcurve(a[k], 0, a[k + 1], a[k + 2], last, a[k + 3]);
                        } else {
                            try m.rcurve(0, a[k], a[k + 1], a[k + 2], a[k + 3], last);
                        }
                        horizontal = !horizontal;
                    }
                    m.sp = 0;
                },
                10, 29 => { // callsubr, callgsubr
                    const subrs = if (v == 10) &m.fd.subrs else &m.font.global_subrs;
                    const n = type1.toInt(try m.pop()) orelse return error.BadCharstring;
                    const idx = @as(i64, n) + subrBias(subrs.count);
                    if (idx < 0 or depth >= type1.max_subr_depth) return error.BadCharstring;
                    const sub = subrs.get(@intCast(idx)) orelse return error.BadCharstring;
                    if (try m.exec(sub, depth + 1) == .end) return .end;
                },
                11 => return .ret,
                14 => { // endchar, optionally seac: adx ady bchar achar
                    if (m.widthCheck(m.sp == 1 or m.sp == 5)) return .end;
                    if (m.sp >= 4) {
                        const a = m.stack[0..4].*;
                        m.sp = 0;
                        return m.seac(a[0], a[1], a[2], a[3]);
                    }
                    m.sp = 0;
                    try m.out.closePath();
                    return .end;
                },
                12 => {
                    if (i >= cs.len) return error.BadCharstring;
                    const e = cs[i];
                    i += 1;
                    try m.escape(e);
                },
                else => return error.BadCharstring,
            }
        }
        return .ret;
    }

    fn escape(m: *Machine, e: u8) Error!void {
        switch (e) {
            0 => m.sp = 0, // dotsection (deprecated)
            3, 4 => { // and, or
                const b = try m.pop();
                const a = try m.pop();
                const r = if (e == 3) a != 0 and b != 0 else a != 0 or b != 0;
                try m.push(if (r) 1 else 0);
            },
            5 => try m.push(if (try m.pop() == 0) 1 else 0), // not
            9 => try m.push(@abs(try m.pop())),
            10, 11, 12, 24 => { // add, sub, div, mul
                const b = try m.pop();
                const a = try m.pop();
                try m.push(switch (e) {
                    10 => a + b,
                    11 => a - b,
                    12 => if (b == 0) 0 else a / b,
                    else => a * b,
                });
            },
            14 => try m.push(-(try m.pop())), // neg
            15 => { // eq
                const b = try m.pop();
                const a = try m.pop();
                try m.push(if (a == b) 1 else 0);
            },
            18 => _ = try m.pop(), // drop
            20 => { // put
                const idx = type1.toInt(try m.pop()) orelse return error.BadCharstring;
                const val = try m.pop();
                if (idx < 0 or idx >= transient_size) return error.BadCharstring;
                m.transient[@intCast(idx)] = val;
            },
            21 => { // get
                const idx = type1.toInt(try m.pop()) orelse return error.BadCharstring;
                if (idx < 0 or idx >= transient_size) return error.BadCharstring;
                try m.push(m.transient[@intCast(idx)]);
            },
            22 => { // ifelse: s1 s2 v1 v2 -> v1 <= v2 ? s1 : s2
                const v2 = try m.pop();
                const v1 = try m.pop();
                const s2 = try m.pop();
                const s1 = try m.pop();
                try m.push(if (v1 <= v2) s1 else s2);
            },
            23 => { // random, in (0, 1]; deterministic
                m.seed ^= m.seed << 13;
                m.seed ^= m.seed >> 17;
                m.seed ^= m.seed << 5;
                try m.push((@as(f64, @floatFromInt(m.seed >> 8)) + 1) / 16777216.0);
            },
            26 => try m.push(@sqrt(@abs(try m.pop()))),
            27 => { // dup
                const a = try m.pop();
                try m.push(a);
                try m.push(a);
            },
            28 => { // exch
                const b = try m.pop();
                const a = try m.pop();
                try m.push(b);
                try m.push(a);
            },
            29 => { // index
                const n = type1.toInt(try m.pop()) orelse return error.BadCharstring;
                if (m.sp == 0) return error.BadCharstring;
                const k: usize = if (n < 0) 0 else @intCast(n);
                if (k >= m.sp) return error.BadCharstring;
                try m.push(m.stack[m.sp - 1 - k]);
            },
            30 => { // roll: N J roll
                const j = type1.toInt(try m.pop()) orelse return error.BadCharstring;
                const n = type1.toInt(try m.pop()) orelse return error.BadCharstring;
                if (n < 0 or n > m.sp) return error.BadCharstring;
                if (n > 0) {
                    const nu: usize = @intCast(n);
                    const shift: usize = @intCast(@mod(j, n));
                    std.mem.rotate(f64, m.stack[m.sp - nu .. m.sp], nu - shift);
                }
            },
            34 => { // hflex: dx1 dx2 dy2 dx3 dx4 dx5 dx6
                const a = try m.need(7);
                const y0 = m.out.y;
                try m.rcurve(a[0], 0, a[1], a[2], a[3], 0);
                try m.rcurve(a[4], 0, a[5], y0 - m.out.y, a[6], 0);
                m.sp = 0;
            },
            35 => { // flex: 6 point pairs and fd
                const a = try m.need(13);
                try m.rcurve(a[0], a[1], a[2], a[3], a[4], a[5]);
                try m.rcurve(a[6], a[7], a[8], a[9], a[10], a[11]);
                m.sp = 0;
            },
            36 => { // hflex1: dx1 dy1 dx2 dy2 dx3 dx4 dx5 dy5 dx6
                const a = try m.need(9);
                const y0 = m.out.y;
                try m.rcurve(a[0], a[1], a[2], a[3], a[4], 0);
                const dy6 = y0 - (m.out.y + a[7]);
                try m.rcurve(a[5], 0, a[6], a[7], a[8], dy6);
                m.sp = 0;
            },
            37 => { // flex1: dx1 dy1 ... dx5 dy5 d6
                const a = try m.need(11);
                const x0 = m.out.x;
                const y0 = m.out.y;
                var dx: f64 = 0;
                var dy: f64 = 0;
                for (0..5) |k| {
                    dx += a[2 * k];
                    dy += a[2 * k + 1];
                }
                try m.rcurve(a[0], a[1], a[2], a[3], a[4], a[5]);
                const x5 = m.out.x + a[6] + a[8];
                const y5 = m.out.y + a[7] + a[9];
                if (@abs(dx) > @abs(dy)) {
                    try m.rcurve(a[6], a[7], a[8], a[9], a[10], y0 - y5);
                } else {
                    try m.rcurve(a[6], a[7], a[8], a[9], x0 - x5, a[10]);
                }
                m.sp = 0;
            },
            else => return error.BadCharstring,
        }
    }

    /// The deprecated endchar form of seac: base glyph at the origin, accent
    /// at (adx, ady), both StandardEncoding codes.
    fn seac(m: *Machine, adx: f64, ady: f64, bchar: f64, achar: f64) Error!Flow {
        if (!m.allow_seac) return error.BadCharstring;
        const b = type1.toInt(bchar) orelse return error.BadCharstring;
        const a = type1.toInt(achar) orelse return error.BadCharstring;
        if (b < 0 or b > 255 or a < 0 or a > 255) return error.BadCharstring;
        const base = m.font.stdGlyph(@intCast(b)) orelse return error.BadCharstring;
        const accent = m.font.stdGlyph(@intCast(a));
        const out = m.out;
        const dx0 = out.dx;
        const dy0 = out.dy;
        defer {
            out.dx = dx0;
            out.dy = dy0;
        }
        try out.closePath();
        try m.component(base, dx0, dy0);
        if (accent) |acs| try m.component(acs, dx0 + adx, dy0 + ady);
        return .end;
    }

    fn component(m: *Machine, cs: []const u8, dx: f64, dy: f64) Error!void {
        m.out.dx = dx;
        m.out.dy = dy;
        m.out.x = 0;
        m.out.y = 0;
        var sub: Machine = .{ .font = m.font, .fd = m.fd, .out = m.out, .ops = m.ops, .allow_seac = false, .width = 0 };
        _ = try sub.exec(cs, 0);
        try m.out.closePath();
    }
};

// ---------------------------------------------------------------------------
// Predefined data (CFF specification appendices A-C)

/// Standard strings: SIDs 0-390.
const standard_strings = [391][]const u8{
    ".notdef",         "space",            "exclam",              "quotedbl",          "numbersign",         "dollar",            "percent",            "ampersand",
    "quoteright",      "parenleft",        "parenright",          "asterisk",          "plus",               "comma",             "hyphen",             "period",
    "slash",           "zero",             "one",                 "two",               "three",              "four",              "five",               "six",
    "seven",           "eight",            "nine",                "colon",             "semicolon",          "less",              "equal",              "greater",
    "question",        "at",               "A",                   "B",                 "C",                  "D",                 "E",                  "F",
    "G",               "H",                "I",                   "J",                 "K",                  "L",                 "M",                  "N",
    "O",               "P",                "Q",                   "R",                 "S",                  "T",                 "U",                  "V",
    "W",               "X",                "Y",                   "Z",                 "bracketleft",        "backslash",         "bracketright",       "asciicircum",
    "underscore",      "quoteleft",        "a",                   "b",                 "c",                  "d",                 "e",                  "f",
    "g",               "h",                "i",                   "j",                 "k",                  "l",                 "m",                  "n",
    "o",               "p",                "q",                   "r",                 "s",                  "t",                 "u",                  "v",
    "w",               "x",                "y",                   "z",                 "braceleft",          "bar",               "braceright",         "asciitilde",
    "exclamdown",      "cent",             "sterling",            "fraction",          "yen",                "florin",            "section",            "currency",
    "quotesingle",     "quotedblleft",     "guillemotleft",       "guilsinglleft",     "guilsinglright",     "fi",                "fl",                 "endash",
    "dagger",          "daggerdbl",        "periodcentered",      "paragraph",         "bullet",             "quotesinglbase",    "quotedblbase",       "quotedblright",
    "guillemotright",  "ellipsis",         "perthousand",         "questiondown",      "grave",              "acute",             "circumflex",         "tilde",
    "macron",          "breve",            "dotaccent",           "dieresis",          "ring",               "cedilla",           "hungarumlaut",       "ogonek",
    "caron",           "emdash",           "AE",                  "ordfeminine",       "Lslash",             "Oslash",            "OE",                 "ordmasculine",
    "ae",              "dotlessi",         "lslash",              "oslash",            "oe",                 "germandbls",        "onesuperior",        "logicalnot",
    "mu",              "trademark",        "Eth",                 "onehalf",           "plusminus",          "Thorn",             "onequarter",         "divide",
    "brokenbar",       "degree",           "thorn",               "threequarters",     "twosuperior",        "registered",        "minus",              "eth",
    "multiply",        "threesuperior",    "copyright",           "Aacute",            "Acircumflex",        "Adieresis",         "Agrave",             "Aring",
    "Atilde",          "Ccedilla",         "Eacute",              "Ecircumflex",       "Edieresis",          "Egrave",            "Iacute",             "Icircumflex",
    "Idieresis",       "Igrave",           "Ntilde",              "Oacute",            "Ocircumflex",        "Odieresis",         "Ograve",             "Otilde",
    "Scaron",          "Uacute",           "Ucircumflex",         "Udieresis",         "Ugrave",             "Yacute",            "Ydieresis",          "Zcaron",
    "aacute",          "acircumflex",      "adieresis",           "agrave",            "aring",              "atilde",            "ccedilla",           "eacute",
    "ecircumflex",     "edieresis",        "egrave",              "iacute",            "icircumflex",        "idieresis",         "igrave",             "ntilde",
    "oacute",          "ocircumflex",      "odieresis",           "ograve",            "otilde",             "scaron",            "uacute",             "ucircumflex",
    "udieresis",       "ugrave",           "yacute",              "ydieresis",         "zcaron",             "exclamsmall",       "Hungarumlautsmall",  "dollaroldstyle",
    "dollarsuperior",  "ampersandsmall",   "Acutesmall",          "parenleftsuperior", "parenrightsuperior", "twodotenleader",    "onedotenleader",     "zerooldstyle",
    "oneoldstyle",     "twooldstyle",      "threeoldstyle",       "fouroldstyle",      "fiveoldstyle",       "sixoldstyle",       "sevenoldstyle",      "eightoldstyle",
    "nineoldstyle",    "commasuperior",    "threequartersemdash", "periodsuperior",    "questionsmall",      "asuperior",         "bsuperior",          "centsuperior",
    "dsuperior",       "esuperior",        "isuperior",           "lsuperior",         "msuperior",          "nsuperior",         "osuperior",          "rsuperior",
    "ssuperior",       "tsuperior",        "ff",                  "ffi",               "ffl",                "parenleftinferior", "parenrightinferior", "Circumflexsmall",
    "hyphensuperior",  "Gravesmall",       "Asmall",              "Bsmall",            "Csmall",             "Dsmall",            "Esmall",             "Fsmall",
    "Gsmall",          "Hsmall",           "Ismall",              "Jsmall",            "Ksmall",             "Lsmall",            "Msmall",             "Nsmall",
    "Osmall",          "Psmall",           "Qsmall",              "Rsmall",            "Ssmall",             "Tsmall",            "Usmall",             "Vsmall",
    "Wsmall",          "Xsmall",           "Ysmall",              "Zsmall",            "colonmonetary",      "onefitted",         "rupiah",             "Tildesmall",
    "exclamdownsmall", "centoldstyle",     "Lslashsmall",         "Scaronsmall",       "Zcaronsmall",        "Dieresissmall",     "Brevesmall",         "Caronsmall",
    "Dotaccentsmall",  "Macronsmall",      "figuredash",          "hypheninferior",    "Ogoneksmall",        "Ringsmall",         "Cedillasmall",       "questiondownsmall",
    "oneeighth",       "threeeighths",     "fiveeighths",         "seveneighths",      "onethird",           "twothirds",         "zerosuperior",       "foursuperior",
    "fivesuperior",    "sixsuperior",      "sevensuperior",       "eightsuperior",     "ninesuperior",       "zeroinferior",      "oneinferior",        "twoinferior",
    "threeinferior",   "fourinferior",     "fiveinferior",        "sixinferior",       "seveninferior",      "eightinferior",     "nineinferior",       "centinferior",
    "dollarinferior",  "periodinferior",   "commainferior",       "Agravesmall",       "Aacutesmall",        "Acircumflexsmall",  "Atildesmall",        "Adieresissmall",
    "Aringsmall",      "AEsmall",          "Ccedillasmall",       "Egravesmall",       "Eacutesmall",        "Ecircumflexsmall",  "Edieresissmall",     "Igravesmall",
    "Iacutesmall",     "Icircumflexsmall", "Idieresissmall",      "Ethsmall",          "Ntildesmall",        "Ogravesmall",       "Oacutesmall",        "Ocircumflexsmall",
    "Otildesmall",     "Odieresissmall",   "OEsmall",             "Oslashsmall",       "Ugravesmall",        "Uacutesmall",       "Ucircumflexsmall",   "Udieresissmall",
    "Yacutesmall",     "Thornsmall",       "Ydieresissmall",      "001.000",           "001.001",            "001.002",           "001.003",            "Black",
    "Bold",            "Book",             "Light",               "Medium",            "Regular",            "Roman",             "Semibold",
};

/// Expert charset: glyph id -> SID.
const expert_charset = [166]u16{
    0,   1,   229, 230, 231, 232, 233, 234, 235, 236, 237, 238, 13,  14,  15,  99,
    239, 240, 241, 242, 243, 244, 245, 246, 247, 248, 27,  28,  249, 250, 251, 252,
    253, 254, 255, 256, 257, 258, 259, 260, 261, 262, 263, 264, 265, 266, 109, 110,
    267, 268, 269, 270, 271, 272, 273, 274, 275, 276, 277, 278, 279, 280, 281, 282,
    283, 284, 285, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298,
    299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309, 310, 311, 312, 313, 314,
    315, 316, 317, 318, 158, 155, 163, 319, 320, 321, 322, 323, 324, 325, 326, 150,
    164, 169, 327, 328, 329, 330, 331, 332, 333, 334, 335, 336, 337, 338, 339, 340,
    341, 342, 343, 344, 345, 346, 347, 348, 349, 350, 351, 352, 353, 354, 355, 356,
    357, 358, 359, 360, 361, 362, 363, 364, 365, 366, 367, 368, 369, 370, 371, 372,
    373, 374, 375, 376, 377, 378,
};

/// ExpertSubset charset: glyph id -> SID.
const expert_subset_charset = [87]u16{
    0,   1,   231, 232, 235, 236, 237, 238, 13,  14,  15,  99,  239, 240, 241, 242,
    243, 244, 245, 246, 247, 248, 27,  28,  249, 250, 251, 253, 254, 255, 256, 257,
    258, 259, 260, 261, 262, 263, 264, 265, 266, 109, 110, 267, 268, 269, 270, 272,
    300, 301, 302, 305, 314, 315, 158, 155, 163, 320, 321, 322, 323, 324, 325, 326,
    150, 164, 169, 327, 328, 329, 330, 331, 332, 333, 334, 335, 336, 337, 338, 339,
    340, 341, 342, 343, 344, 345, 346,
};

/// Expert encoding: code -> SID (0 = not encoded).
const expert_encoding = [256]u16{
    0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
    0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
    1,   229, 230, 0,   231, 232, 233, 234, 235, 236, 237, 238, 13,  14,  15,  99,
    239, 240, 241, 242, 243, 244, 245, 246, 247, 248, 27,  28,  249, 250, 251, 252,
    0,   253, 254, 255, 256, 257, 0,   0,   0,   258, 0,   0,   259, 260, 261, 262,
    0,   0,   263, 264, 265, 0,   266, 109, 110, 267, 268, 269, 0,   270, 271, 272,
    273, 274, 275, 276, 277, 278, 279, 280, 281, 282, 283, 284, 285, 286, 287, 288,
    289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 0,
    0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
    0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
    0,   304, 305, 306, 0,   0,   307, 308, 309, 310, 311, 0,   312, 0,   0,   313,
    0,   0,   314, 315, 0,   0,   316, 317, 318, 0,   0,   0,   158, 155, 163, 319,
    320, 321, 322, 323, 324, 325, 0,   0,   326, 150, 164, 169, 327, 328, 329, 330,
    331, 332, 333, 334, 335, 336, 337, 338, 339, 340, 341, 342, 343, 344, 345, 346,
    347, 348, 349, 350, 351, 352, 353, 354, 355, 356, 357, 358, 359, 360, 361, 362,
    363, 364, 365, 366, 367, 368, 369, 370, 371, 372, 373, 374, 375, 376, 377, 378,
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// Test charstring assembler: integers, fractions (16.16 fixed), operator
/// names and raw bytes written as 0xNN.
fn assemble(gpa: Allocator, src: []const u8) ![]u8 {
    const ops = [_]struct { []const u8, u16 }{
        .{ "hstem", 1 },      .{ "vstem", 3 },      .{ "vmoveto", 4 },    .{ "rlineto", 5 },     .{ "hlineto", 6 },
        .{ "vlineto", 7 },    .{ "rrcurveto", 8 },  .{ "closepath", 9 },  .{ "callsubr", 10 },   .{ "return", 11 },
        .{ "hsbw", 13 },      .{ "endchar", 14 },   .{ "hstemhm", 18 },   .{ "hintmask", 19 },   .{ "cntrmask", 20 },
        .{ "rmoveto", 21 },   .{ "hmoveto", 22 },   .{ "vstemhm", 23 },   .{ "rcurveline", 24 }, .{ "rlinecurve", 25 },
        .{ "vvcurveto", 26 }, .{ "hhcurveto", 27 }, .{ "callgsubr", 29 }, .{ "vhcurveto", 30 },  .{ "hvcurveto", 31 },
        .{ "and", 0xC03 },    .{ "or", 0xC04 },     .{ "not", 0xC05 },    .{ "seac", 0xC06 },    .{ "abs", 0xC09 },
        .{ "add", 0xC0A },    .{ "sub", 0xC0B },    .{ "div", 0xC0C },    .{ "neg", 0xC0E },     .{ "eq", 0xC0F },
        .{ "drop", 0xC12 },   .{ "put", 0xC14 },    .{ "get", 0xC15 },    .{ "ifelse", 0xC16 },  .{ "random", 0xC17 },
        .{ "mul", 0xC18 },    .{ "sqrt", 0xC1A },   .{ "dup", 0xC1B },    .{ "exch", 0xC1C },    .{ "index", 0xC1D },
        .{ "roll", 0xC1E },   .{ "hflex", 0xC22 },  .{ "flex", 0xC23 },   .{ "hflex1", 0xC24 },  .{ "flex1", 0xC25 },
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.tokenizeAny(u8, src, " \n");
    next: while (it.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "0x")) {
            try out.append(gpa, try std.fmt.parseInt(u8, tok[2..], 16));
        } else if (std.fmt.parseInt(i32, tok, 10)) |v| {
            if (v >= -107 and v <= 107) {
                try out.append(gpa, @intCast(v + 139));
            } else if (v >= 108 and v <= 1131) {
                const w = v - 108;
                try out.appendSlice(gpa, &.{ @intCast(@divTrunc(w, 256) + 247), @intCast(@mod(w, 256)) });
            } else if (v >= -1131 and v <= -108) {
                const w = -v - 108;
                try out.appendSlice(gpa, &.{ @intCast(@divTrunc(w, 256) + 251), @intCast(@mod(w, 256)) });
            } else {
                var b: [3]u8 = .{ 28, 0, 0 };
                std.mem.writeInt(i16, b[1..3], @intCast(v), .big);
                try out.appendSlice(gpa, &b);
            }
        } else |_| if (std.fmt.parseFloat(f64, tok)) |v| {
            var b: [5]u8 = .{ 255, 0, 0, 0, 0 };
            std.mem.writeInt(i32, b[1..5], @intFromFloat(@round(v * 65536)), .big);
            try out.appendSlice(gpa, &b);
        } else |_| {
            for (ops) |op| {
                if (std.mem.eql(u8, tok, op[0])) {
                    if (op[1] >= 0xC00) {
                        try out.appendSlice(gpa, &.{ 12, @intCast(op[1] & 0xFF) });
                    } else {
                        try out.append(gpa, @intCast(op[1]));
                    }
                    continue :next;
                }
            }
            std.debug.panic("unknown charstring operator {s}", .{tok});
        }
    }
    return out.toOwnedSlice(gpa);
}

fn appendU16(gpa: Allocator, out: *std.ArrayList(u8), v: usize) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, @intCast(v), .big);
    try out.appendSlice(gpa, &b);
}

fn appendIndex(gpa: Allocator, out: *std.ArrayList(u8), items: []const []const u8) !void {
    try appendU16(gpa, out, items.len);
    if (items.len == 0) return;
    var total: usize = 1;
    for (items) |it| total += it.len;
    const off_size: u8 = if (total <= 0xFF) 1 else if (total <= 0xFFFF) 2 else if (total <= 0xFFFFFF) 3 else 4;
    try out.append(gpa, off_size);
    var off: usize = 1;
    for (0..items.len + 1) |i| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, @intCast(off), .big);
        try out.appendSlice(gpa, b[4 - off_size ..]);
        if (i < items.len) off += items[i].len;
    }
    for (items) |it| try out.appendSlice(gpa, it);
}

const DictBuf = struct {
    gpa: Allocator,
    list: std.ArrayList(u8) = .empty,

    /// Always the 5-byte form, so sizes do not depend on values.
    fn int(d: *DictBuf, v: usize) !void {
        var b: [5]u8 = .{ 29, 0, 0, 0, 0 };
        std.mem.writeInt(i32, b[1..5], @intCast(v), .big);
        try d.list.appendSlice(d.gpa, &b);
    }

    fn reals(d: *DictBuf, s: []const u8) !void {
        var it = std.mem.tokenizeScalar(u8, s, ' ');
        while (it.next()) |num| {
            var nibs: std.ArrayList(u8) = .empty;
            defer nibs.deinit(d.gpa);
            for (num) |c| try nibs.append(d.gpa, switch (c) {
                '0'...'9' => c - '0',
                '.' => 0xA,
                'E' => 0xB,
                '-' => 0xE,
                else => unreachable,
            });
            try nibs.append(d.gpa, 0xF);
            if (nibs.items.len % 2 == 1) try nibs.append(d.gpa, 0xF);
            try d.list.append(d.gpa, 30);
            var i: usize = 0;
            while (i < nibs.items.len) : (i += 2) try d.list.append(d.gpa, nibs.items[i] << 4 | nibs.items[i + 1]);
        }
    }

    fn op(d: *DictBuf, o: u16) !void {
        if (o >= 0xC00) {
            try d.list.appendSlice(d.gpa, &.{ 12, @intCast(o & 0xFF) });
        } else {
            try d.list.append(d.gpa, @intCast(o));
        }
    }
};

const TestFd = struct {
    font_matrix: ?[]const u8 = null,
    default_width: ?usize = null,
    nominal_width: ?usize = null,
    subrs: []const []const u8 = &.{},
};

const TestCff = struct {
    charstrings: []const []const u8,
    gsubrs: []const []const u8 = &.{},
    /// Glyph names after .notdef: a format 0 charset (and custom strings).
    names: []const []const u8 = &.{},
    /// Raw custom charset, or a predefined one (0-2) when both are empty.
    charset: []const u8 = &.{},
    charset_id: usize = 0,
    encoding: []const u8 = &.{},
    encoding_id: usize = 0,
    font_matrix: ?[]const u8 = null,
    charstring_type: ?usize = null,
    private: TestFd = .{},
    /// CID-keyed when non-empty.
    fds: []const TestFd = &.{},
    fd_select: []const u8 = &.{},
};

/// Private DICT followed by its Subrs INDEX; returns the DICT size too.
fn appendPrivate(gpa: Allocator, out: *std.ArrayList(u8), fd: TestFd) !usize {
    var d: DictBuf = .{ .gpa = gpa };
    defer d.list.deinit(gpa);
    if (fd.default_width) |w| {
        try d.int(w);
        try d.op(20);
    }
    if (fd.nominal_width) |w| {
        try d.int(w);
        try d.op(21);
    }
    if (fd.subrs.len > 0) {
        try d.int(d.list.items.len + 6);
        try d.op(19);
    }
    try out.appendSlice(gpa, d.list.items);
    try appendIndex(gpa, out, fd.subrs);
    return d.list.items.len;
}

/// Build a one-font CFF: header, Name, Top DICT, String and GSubr INDEXes,
/// then charset, encoding, CharStrings, Private DICTs, FDArray, FDSelect.
fn buildCff(gpa: Allocator, t: TestCff) ![]u8 {
    var strings: std.ArrayList([]const u8) = .empty;
    defer strings.deinit(gpa);
    var charset: std.ArrayList(u8) = .empty;
    defer charset.deinit(gpa);
    if (t.names.len > 0) {
        try charset.append(gpa, 0);
        for (t.names) |n| {
            const sid = for (standard_strings, 0..) |s, i| {
                if (std.mem.eql(u8, s, n)) break i;
            } else blk: {
                try strings.append(gpa, n);
                break :blk standard_strings.len + strings.items.len - 1;
            };
            try appendU16(gpa, &charset, sid);
        }
    } else try charset.appendSlice(gpa, t.charset);

    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(gpa);
    try head.appendSlice(gpa, &.{ 1, 0, 4, 4 });
    try appendIndex(gpa, &head, &.{"Test"});

    var base: usize = 0;
    for (0..2) |pass| {
        var top: DictBuf = .{ .gpa = gpa };
        defer top.list.deinit(gpa);
        var tail: std.ArrayList(u8) = .empty;
        defer tail.deinit(gpa);
        try appendIndex(gpa, &tail, strings.items);
        try appendIndex(gpa, &tail, t.gsubrs);
        if (t.fds.len > 0) {
            try top.int(0);
            try top.int(0);
            try top.int(0);
            try top.op(0xC1E);
        }
        if (t.font_matrix) |m| {
            try top.reals(m);
            try top.op(0xC07);
        }
        if (t.charstring_type) |ct| {
            try top.int(ct);
            try top.op(0xC06);
        }
        try top.int(if (charset.items.len > 0) base + tail.items.len else t.charset_id);
        try top.op(15);
        try tail.appendSlice(gpa, charset.items);
        try top.int(if (t.encoding.len > 0) base + tail.items.len else t.encoding_id);
        try top.op(16);
        try tail.appendSlice(gpa, t.encoding);
        try top.int(base + tail.items.len);
        try top.op(17);
        try appendIndex(gpa, &tail, t.charstrings);
        if (t.fds.len == 0) {
            const off = base + tail.items.len;
            const size = try appendPrivate(gpa, &tail, t.private);
            try top.int(size);
            try top.int(off);
            try top.op(18);
        } else {
            var dicts: std.ArrayList([]u8) = .empty;
            defer {
                for (dicts.items) |d| gpa.free(d);
                dicts.deinit(gpa);
            }
            for (t.fds) |fd| {
                const off = base + tail.items.len;
                const size = try appendPrivate(gpa, &tail, fd);
                var d: DictBuf = .{ .gpa = gpa };
                errdefer d.list.deinit(gpa);
                if (fd.font_matrix) |m| {
                    try d.reals(m);
                    try d.op(0xC07);
                }
                try d.int(size);
                try d.int(off);
                try d.op(18);
                try dicts.append(gpa, try d.list.toOwnedSlice(gpa));
            }
            try top.int(base + tail.items.len);
            try top.op(0xC24);
            const views = try gpa.alloc([]const u8, dicts.items.len);
            defer gpa.free(views);
            for (views, dicts.items) |*v, d| v.* = d;
            try appendIndex(gpa, &tail, views);
            try top.int(base + tail.items.len);
            try top.op(0xC25);
            try tail.appendSlice(gpa, t.fd_select);
        }
        var top_index: std.ArrayList(u8) = .empty;
        defer top_index.deinit(gpa);
        try appendIndex(gpa, &top_index, &.{top.list.items});
        if (pass == 0) {
            base = head.items.len + top_index.items.len;
            continue;
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, head.items);
        try out.appendSlice(gpa, top_index.items);
        try out.appendSlice(gpa, tail.items);
        return out.toOwnedSlice(gpa);
    }
    unreachable;
}

/// Assemble every charstring of a list.
fn assembleAll(gpa: Allocator, srcs: []const []const u8) ![][]const u8 {
    const out = try gpa.alloc([]const u8, srcs.len);
    for (out, srcs) |*o, s| o.* = try assemble(gpa, s);
    return out;
}

fn freeAll(gpa: Allocator, list: [][]const u8) void {
    for (list) |s| gpa.free(s);
    gpa.free(list);
}

fn expectPoints(p: *const geom.Path, scale: f64, want: []const [2]f64) !void {
    try testing.expectEqual(want.len, p.points.items.len);
    for (want, p.points.items) |w, got| {
        try testing.expectApproxEqAbs(w[0] * scale, got.x, 1e-9);
        try testing.expectApproxEqAbs(w[1] * scale, got.y, 1e-9);
    }
}

fn countMoves(p: *const geom.Path) usize {
    var n: usize = 0;
    for (p.verbs.items) |v| n += @intFromBool(v == .move);
    return n;
}

test "Type 2 path, hint, subroutine and arithmetic operators" {
    const gpa = testing.allocator;
    const cs = try assembleAll(gpa, &.{
        "endchar",
        "100 0 0 rmoveto 500 hlineto 700 vlineto -500 hlineto endchar",
        "50 50 rmoveto 100 0 rlineto 0 100 rlineto endchar",
        // Every curve operator, each starting where the previous ended.
        "10 20 rmoveto 1 2 3 4 5 6 rrcurveto 7 8 9 10 hhcurveto 1 7 8 9 10 hhcurveto 7 8 9 10 vvcurveto " ++
            "2 7 8 9 10 vvcurveto 1 2 3 4 hvcurveto 1 2 3 4 5 hvcurveto 1 2 3 4 1 2 3 4 vhcurveto " ++
            "10 0 0 10 rlineto 5 6 7 hlineto 5 6 vlineto 1 1 2 2 3 3 4 4 rcurveline 1 1 2 2 3 3 4 4 rlinecurve endchar",
        "0 0 rmoveto 10 20 5 30 40 50 60 hflex 1 2 3 4 5 6 7 8 9 10 11 12 50 flex 1 2 3 4 5 6 7 8 9 hflex1 " ++
            "1 2 3 4 5 6 7 8 9 10 11 flex1 10 1 10 1 10 1 10 1 10 1 5 flex1 endchar",
        "333 10 20 30 40 hstemhm 50 60 hintmask 0xC0 70 80 vstem 5 5 cntrmask 0xF0 0 0 rmoveto -107 callsubr " ++
            "hintmask 0x80 -106 callgsubr endchar",
        "0 0 rmoveto 3 4 add 0 rlineto 10 2 div 2 3 mul rlineto -9 abs 5 neg rlineto 16 sqrt 0 rlineto " ++
            "7 0 put 0 get 0 get add 0 rlineto 1 2 3 4 ifelse 0 rlineto 1 2 4 3 ifelse 0 rlineto 5 dup rlineto " ++
            "1 2 exch rlineto 1 2 3 1 index rlineto 1 2 3 4 4 1 roll rlineto 1 2 3 4 4 -1 roll rlineto " ++
            "2 2 eq 0 rlineto 1 0 and 1 1 and rlineto 1 0 or 0 not rlineto 0.5 0.25 rlineto 2000 -3000 rlineto " ++
            "random drop 10 11 10 sub 3 sub 9 drop rlineto endchar",
        "700 200 300 65 194 endchar",
    });
    defer freeAll(gpa, cs);
    const subrs = try assembleAll(gpa, &.{"100 0 rlineto return"});
    defer freeAll(gpa, subrs);
    const gsubrs = try assembleAll(gpa, &.{ "return", "0 100 rlineto return" });
    defer freeAll(gpa, gsubrs);
    const data = try buildCff(gpa, .{
        .charstrings = cs,
        .gsubrs = gsubrs,
        .names = &.{ "A", "acute", "curves", "flexes", "hints", "math", "Aacute" },
        // Format 0 with a supplement: codes for gids 1-2, then 'a' -> SID
        // 394, the fourth custom string ("math").
        .encoding = &.{ 0x80, 2, 65, 194, 1, 97, 0x01, 0x8A },
        .private = .{ .default_width = 333, .nominal_width = 500, .subrs = subrs },
    });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    try testing.expect(!f.is_cid);
    try testing.expectEqual(@as(u32, 8), f.num_glyphs);
    try testing.expectEqual(@as(?u16, 1), f.encoding['A']);
    try testing.expectEqual(@as(?u16, 2), f.encoding[194]);
    try testing.expectEqual(@as(?u16, null), f.encoding['B']);
    try testing.expectEqualStrings("curves", f.glyphName(3).?);
    try testing.expectEqual(@as(?u16, 4), f.gidForName("flexes"));
    try testing.expectEqual(@as(?u16, 0), f.gidForName(".notdef"));
    try testing.expectEqual(@as(?u16, 6), f.encoding['a']);

    var p: geom.Path = .init(gpa);
    defer p.deinit();
    try f.glyphPath(1, &p);
    try expectPoints(&p, 0.001, &.{ .{ 0, 0 }, .{ 500, 0 }, .{ 500, 700 }, .{ 0, 700 } });
    try testing.expectApproxEqAbs(@as(f64, 0.6), f.advanceWidth(1).?, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.333), f.advanceWidth(2).?, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.333), f.advanceWidth(0).?, 1e-12);

    p.clear();
    try f.glyphPath(3, &p);
    try expectPoints(&p, 0.001, &.{
        .{ 10, 20 }, .{ 11, 22 }, .{ 14, 26 }, .{ 19, 32 }, // rrcurveto
        .{ 26, 32 }, .{ 34, 41 }, .{ 44, 41 }, .{ 51, 42 }, .{ 59, 51 }, .{ 69, 51 }, // hhcurveto x2
        .{ 69, 58 }, .{ 77, 67 }, .{ 77, 77 }, .{ 79, 84 }, .{ 87, 93 }, .{ 87, 103 }, // vvcurveto x2
        .{ 88, 103 }, .{ 90, 106 }, .{ 90, 110 }, .{ 91, 110 }, .{ 93, 113 }, .{ 98, 117 }, // hvcurveto x2
        .{ 98, 118 }, .{ 100, 121 }, .{ 104, 121 }, .{ 105, 121 }, .{ 107, 124 }, .{ 107, 128 }, // vhcurveto
        .{ 117, 128 }, .{ 117, 138 }, .{ 122, 138 }, .{ 122, 144 }, .{ 129, 144 }, // rlineto, hlineto
        .{ 129, 149 }, .{ 135, 149 }, // vlineto
        .{ 136, 150 }, .{ 138, 152 }, .{ 141, 155 }, .{ 145, 159 }, // rcurveline
        .{ 146, 160 }, .{ 148, 162 }, .{ 151, 165 }, .{ 155, 169 }, // rlinecurve
    });

    p.clear();
    try f.glyphPath(4, &p);
    try expectPoints(&p, 0.001, &.{
        .{ 0, 0 },
        .{ 10, 0 }, .{ 30, 5 }, .{ 60, 5 }, .{ 100, 5 }, .{ 150, 0 }, .{ 210, 0 }, // hflex
        .{ 211, 2 }, .{ 214, 6 }, .{ 219, 12 }, .{ 226, 20 }, .{ 235, 30 }, .{ 246, 42 }, // flex
        .{ 247, 44 }, .{ 250, 48 }, .{ 255, 48 }, .{ 261, 48 }, .{ 268, 56 }, .{ 277, 42 }, // hflex1
        .{ 278, 44 }, .{ 281, 48 }, .{ 286, 54 }, .{ 293, 62 }, .{ 302, 72 }, .{ 277, 83 }, // flex1, vertical
        .{ 287, 84 }, .{ 297, 85 }, .{ 307, 86 }, .{ 317, 87 }, .{ 327, 88 }, .{ 332, 83 }, // flex1, horizontal
    });

    p.clear();
    try f.glyphPath(5, &p);
    try expectPoints(&p, 0.001, &.{ .{ 0, 0 }, .{ 100, 0 }, .{ 100, 100 } });
    try testing.expectApproxEqAbs(@as(f64, 0.833), f.advanceWidth(5).?, 1e-12);

    p.clear();
    try f.glyphPath(6, &p);
    try expectPoints(&p, 0.001, &.{
        .{ 0, 0 },             .{ 7, 0 },   .{ 12, 6 },  .{ 21, 1 },  .{ 25, 1 },  .{ 39, 1 },       .{ 40, 1 },
        .{ 42, 1 },            .{ 47, 6 },  .{ 49, 7 },  .{ 50, 9 },  .{ 53, 11 }, .{ 57, 12 },      .{ 59, 15 },
        .{ 61, 18 },           .{ 65, 19 }, .{ 66, 19 }, .{ 66, 20 }, .{ 67, 21 }, .{ 67.5, 21.25 }, .{ 2067.5, -2978.75 },
        .{ 2077.5, -2980.75 },
    });

    // seac: A at the origin, acute moved by (200, 300).
    p.clear();
    try f.glyphPath(7, &p);
    try testing.expectEqual(@as(usize, 2), countMoves(&p));
    try expectPoints(&p, 0.001, &.{
        .{ 0, 0 },     .{ 500, 0 },   .{ 500, 700 }, .{ 0, 700 },
        .{ 250, 350 }, .{ 350, 350 }, .{ 350, 450 },
    });
    try testing.expectApproxEqAbs(@as(f64, 1.2), f.advanceWidth(7).?, 1e-12);
}

test "predefined and range charsets and encodings" {
    const gpa = testing.allocator;
    const cs = try assembleAll(gpa, &.{ "endchar", "endchar", "endchar", "endchar" });
    defer freeAll(gpa, cs);
    // Format 1 (A..C) and format 2 (X..Z, then a) charsets, format 1 encoding.
    for ([_][]const u8{ &.{ 1, 0, 34, 2 }, &.{ 2, 0, 57, 0, 1, 0, 66, 0, 0 } }, 0..) |charset, k| {
        const data = try buildCff(gpa, .{ .charstrings = cs, .charset = charset, .encoding = &.{ 1, 2, 97, 1, 65, 0 } });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        const names: [3][]const u8 = if (k == 0) .{ "A", "B", "C" } else .{ "X", "Y", "a" };
        for (names, 1..) |n, gid| {
            try testing.expectEqualStrings(n, f.glyphName(@intCast(gid)).?);
            try testing.expectEqual(@as(?u16, @intCast(gid)), f.gidForName(n));
        }
        try testing.expectEqual(@as(?u16, 1), f.encoding['a']);
        try testing.expectEqual(@as(?u16, 2), f.encoding['b']);
        try testing.expectEqual(@as(?u16, 3), f.encoding['A']);
        try testing.expectEqual(@as(?u16, null), f.encoding['B']);
    }
    // Expert charset and encoding.
    const data = try buildCff(gpa, .{ .charstrings = cs, .charset_id = 1, .encoding_id = 1 });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    try testing.expectEqualStrings("exclamsmall", f.glyphName(2).?);
    try testing.expectEqual(@as(?u16, 2), f.encoding[0x21]);
    try testing.expectEqual(@as(?u16, 1), f.encoding[0x20]);
    try testing.expectEqual(@as(?u16, null), f.encoding[0x41]);
    // ISOAdobe charset and Standard encoding.
    const data2 = try buildCff(gpa, .{ .charstrings = cs });
    defer gpa.free(data2);
    var f2 = try Font.parse(gpa, data2);
    defer f2.deinit();
    try testing.expectEqualStrings("exclam", f2.glyphName(2).?);
    try testing.expectEqual(@as(?u16, 3), f2.encoding['"']);
    try testing.expectEqual(@as(?u16, null), f2.encoding['A']);
}

test "CID-keyed font: FDArray, FDSelect, per-FD matrix and subrs" {
    const gpa = testing.allocator;
    const cs = try assembleAll(gpa, &.{
        "endchar",
        "0 0 rmoveto -107 callsubr endchar",
        "0 0 rmoveto -107 callsubr endchar",
        "50 0 0 rmoveto 10 10 rlineto endchar",
    });
    defer freeAll(gpa, cs);
    const subrs0 = try assembleAll(gpa, &.{"100 0 rlineto return"});
    defer freeAll(gpa, subrs0);
    const subrs1 = try assembleAll(gpa, &.{"0 100 rlineto return"});
    defer freeAll(gpa, subrs1);
    // gids 1-2 -> CIDs 100-101 (format 2), gid 3 -> CID 5000.
    const charset = [_]u8{ 2, 0, 100, 0, 1, 0x13, 0x88, 0, 0 };
    const fds = [_]TestFd{
        .{ .default_width = 1000, .subrs = subrs0 },
        .{ .font_matrix = "0.0005 0 0 0.0005 0 0", .default_width = 2000, .nominal_width = 0, .subrs = subrs1 },
    };
    // FDSelect format 3: gids 0-1 -> FD 0, gids 2-3 -> FD 1; and format 0.
    for ([_][]const u8{ &.{ 3, 0, 2, 0, 0, 0, 0, 2, 1, 0, 4 }, &.{ 0, 0, 0, 1, 1 } }) |sel| {
        for ([_]?[]const u8{ null, "1 0 0 1 0 0", "0.001 0 0 0.001 0 0" }) |top_matrix| {
            const data = try buildCff(gpa, .{ .charstrings = cs, .charset = &charset, .fds = &fds, .fd_select = sel, .font_matrix = top_matrix });
            defer gpa.free(data);
            var f = try Font.parse(gpa, data);
            defer f.deinit();
            try testing.expect(f.is_cid);
            try testing.expectEqual(@as(?u16, 0), f.gidForCid(0));
            try testing.expectEqual(@as(?u16, 1), f.gidForCid(100));
            try testing.expectEqual(@as(?u16, 2), f.gidForCid(101));
            try testing.expectEqual(@as(?u16, 3), f.gidForCid(5000));
            try testing.expectEqual(@as(?u16, null), f.gidForCid(7));
            try testing.expectEqual(@as(?u16, null), f.gidForCid(70000));
            try testing.expect(f.gidForName("A") == null);
            try testing.expect(f.glyphName(1) == null);
            var p: geom.Path = .init(gpa);
            defer p.deinit();
            try f.glyphPath(1, &p);
            try expectPoints(&p, 0.001, &.{ .{ 0, 0 }, .{ 100, 0 } });
            p.clear();
            try f.glyphPath(2, &p);
            try expectPoints(&p, 0.0005, &.{ .{ 0, 0 }, .{ 0, 100 } });
            try testing.expectApproxEqAbs(@as(f64, 1), f.advanceWidth(1).?, 1e-12);
            try testing.expectApproxEqAbs(@as(f64, 1), f.advanceWidth(2).?, 1e-12);
            try testing.expectApproxEqAbs(@as(f64, 0.025), f.advanceWidth(3).?, 1e-12);
        }
    }
}

test "DICT operands" {
    const bytes = [_]u8{
        139, 28, 0x01, 0x00, 29, 0x00, 0x01, 0x00, 0x00, 247, 0, 251, 0, 254, 255, // 0 256 65536 108 -108 -1131
        30, 0xa0, 0x01, 0xff, 30, 0x1c, 0x3f, 30, 0xe2, 0xa2, 0x5f, 30, 0x1a, 0x5b, 0xff, // .001 1E-3 -2.25 1.5E
        12, 7, 22, // FontMatrix, then a reserved byte
    };
    var d: Dict = .{ .data = &bytes };
    const e = (try d.next()).?;
    try testing.expectEqual(@as(u16, 0x0C07), e.op);
    try testing.expectEqualSlices(f64, &.{ 0, 256, 65536, 108, -108, -1131, 0.001, 0.001, -2.25, 1.5 }, e.args);
    try testing.expectError(error.InvalidFont, d.next());
}

test "font matrix combination" {
    const id: geom.Matrix = .{};
    const k: geom.Matrix = .{ .a = 0.001, .d = 0.001 };
    const half: geom.Matrix = .{ .a = 0.0005, .d = 0.0005 };
    try testing.expectEqual(k, combineMatrix(null, null));
    try testing.expectEqual(half, combineMatrix(null, half));
    try testing.expectEqual(half, combineMatrix(half, null));
    try testing.expectApproxEqAbs(@as(f64, 0.001), combineMatrix(id, k).a, 1e-15);
    try testing.expectApproxEqAbs(@as(f64, 0.001), combineMatrix(k, k).d, 1e-15);
    const oblique = combineMatrix(.{ .a = 1, .c = 0.2, .d = 1 }, k);
    try testing.expectApproxEqAbs(@as(f64, 0.0002), oblique.c, 1e-15);
}

test "Type 1 charstrings in CFF" {
    const gpa = testing.allocator;
    const cs = try assembleAll(gpa, &.{
        "0 250 hsbw endchar",
        "10 600 hsbw 0 0 rmoveto 0 callsubr closepath endchar",
        "40 300 hsbw 0 0 rmoveto 100 0 rlineto 0 100 rlineto closepath endchar",
        "10 600 hsbw 40 200 700 65 194 seac",
    });
    defer freeAll(gpa, cs);
    const subrs = try assembleAll(gpa, &.{"500 0 rlineto 0 600 rlineto return"});
    defer freeAll(gpa, subrs);
    const data = try buildCff(gpa, .{ .charstrings = cs, .names = &.{ "A", "acute", "Aacute" }, .charstring_type = 1, .private = .{ .subrs = subrs } });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    var p: geom.Path = .init(gpa);
    defer p.deinit();
    try f.glyphPath(3, &p);
    // Accent at adx - asb + sb = 200 - 40 + 10 = 170, plus its own sb 40.
    try expectPoints(&p, 0.001, &.{ .{ 10, 0 }, .{ 510, 0 }, .{ 510, 600 }, .{ 210, 700 }, .{ 310, 700 }, .{ 310, 800 } });
    try testing.expectApproxEqAbs(@as(f64, 0.6), f.advanceWidth(3).?, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.25), f.advanceWidth(0).?, 1e-12);
}

test "subroutine bias for large subroutine counts, OpenType wrapper" {
    const gpa = testing.allocator;
    for ([_]usize{ 1240, 33900 }) |n| {
        const gsubrs = try gpa.alloc([]const u8, n);
        defer gpa.free(gsubrs);
        const ret = try assemble(gpa, "return");
        defer gpa.free(ret);
        const special = try assemble(gpa, "0 7 rlineto return");
        defer gpa.free(special);
        for (gsubrs) |*s| s.* = ret;
        gsubrs[n - 1] = special;
        const bias: i32 = if (n < 33900) 1131 else 32768;
        const src = try std.fmt.allocPrint(gpa, "0 0 rmoveto {d} callgsubr endchar", .{@as(i32, @intCast(n - 1)) - bias});
        defer gpa.free(src);
        const cs = try assembleAll(gpa, &.{ "endchar", src });
        defer freeAll(gpa, cs);
        const data = try buildCff(gpa, .{ .charstrings = cs, .gsubrs = gsubrs });
        defer gpa.free(data);

        // Wrapped in a minimal OpenType file.
        var otf: std.ArrayList(u8) = .empty;
        defer otf.deinit(gpa);
        try otf.appendSlice(gpa, "OTTO\x00\x01\x00\x10\x00\x00\x00\x00CFF \x00\x00\x00\x00\x00\x00\x00\x1c");
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(data.len), .big);
        try otf.appendSlice(gpa, &len);
        try otf.appendSlice(gpa, data);

        for ([_][]const u8{ data, otf.items }) |bytes| {
            var f = try Font.parse(gpa, bytes);
            defer f.deinit();
            var p: geom.Path = .init(gpa);
            defer p.deinit();
            try f.glyphPath(1, &p);
            try expectPoints(&p, 0.001, &.{ .{ 0, 0 }, .{ 0, 7 } });
        }
    }
}

test "errors: bad fonts and broken glyphs" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidFont, Font.parse(gpa, ""));
    try testing.expectError(error.InvalidFont, Font.parse(gpa, "\x01\x00\x04\x04"));
    try testing.expectError(error.UnsupportedFont, Font.parse(gpa, "\x02\x00\x05\x00\x00"));
    try testing.expectError(error.InvalidFont, Font.parse(gpa, "%!PS-AdobeFont-1.0"));

    const cs = try assembleAll(gpa, &.{
        "endchar",
        "0 0 rmoveto 10 0 rlineto 5 callsubr endchar", // missing subroutine
        "0 0 rmoveto 10 0 rlineto -107 callsubr endchar", // recursion
        "0 0 rmoveto 10 0 rlineto rlineto endchar", // stack underflow
        "0 0 rmoveto 10 0 rlineto 0x0D endchar", // reserved operator
        "0 0 rmoveto 1 2 3 4 5 6 7 8 9 10 1 2 3 4 5 6 7 8 9 10 1 2 3 4 5 6 7 8 9 10 1 2 3 4 5 6 7 8 9 10 1 2 3 4 5 6 7 8 9 rlineto",
        "0 0 rmoveto 10 0 rlineto", // no endchar: kept
    });
    defer freeAll(gpa, cs);
    const subrs = try assembleAll(gpa, &.{"-107 callsubr return"});
    defer freeAll(gpa, subrs);
    const data = try buildCff(gpa, .{ .charstrings = cs, .private = .{ .subrs = subrs } });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    var p: geom.Path = .init(gpa);
    defer p.deinit();
    // A trailing moveto, which a glyph's first moveto would replace.
    try p.moveTo(5, 5);
    for (1..6) |gid| {
        try testing.expectError(error.BadCharstring, f.glyphPath(@intCast(gid), &p));
        try testing.expectEqual(@as(usize, 1), p.points.items.len);
        try testing.expectEqual(@as(f64, 5), p.points.items[0].x);
    }
    try testing.expectError(error.GlyphNotFound, f.glyphPath(99, &p));
    try f.glyphPath(6, &p);
    try expectPoints(&p, 0.001, &.{ .{ 0, 0 }, .{ 10, 0 } });
    try testing.expect(f.advanceWidth(99) == null);
}

fn readStandardFont(name: []const u8) ![]u8 {
    var dir = std.Io.Dir.cwd().openDir(testing.io, "src/server/assets/pdfjs/standard_fonts", .{}) catch return error.SkipZigTest;
    defer dir.close(testing.io);
    return dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited) catch error.SkipZigTest;
}

const foxit_fonts = [_][]const u8{
    "FoxitDingbats.pfb",    "FoxitFixed.pfb",  "FoxitFixedBold.pfb", "FoxitFixedBoldItalic.pfb",
    "FoxitFixedItalic.pfb", "FoxitSerif.pfb",  "FoxitSerifBold.pfb", "FoxitSerifBoldItalic.pfb",
    "FoxitSerifItalic.pfb", "FoxitSymbol.pfb",
};

test "Foxit fonts: every glyph, names, encodings and widths" {
    const gpa = testing.allocator;
    var p: geom.Path = .init(gpa);
    defer p.deinit();
    for (foxit_fonts) |name| {
        const data = try readStandardFont(name);
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expect(!f.is_cid);
        try testing.expect(f.num_glyphs > 150);
        for (0..f.num_glyphs) |gid| {
            p.clear();
            try f.glyphPath(@intCast(gid), &p);
            const w = f.advanceWidth(@intCast(gid)).?;
            try testing.expect(w >= 0 and w < 1.5);
            const gname = f.glyphName(@intCast(gid)).?;
            try testing.expectEqual(@as(?u16, @intCast(gid)), f.gidForName(gname));
            if (!p.isEmpty()) {
                const b = p.bounds();
                try testing.expect(b.x0 > -0.5 and b.x1 < 1.5 and b.y0 > -0.5 and b.y1 < 1.2);
            }
            if (std.mem.startsWith(u8, name, "FoxitFixed")) try testing.expectApproxEqAbs(@as(f64, 0.6), w, 1e-9);
        }
        const builtin: ?*const encnames.Table = if (std.mem.eql(u8, name, "FoxitSymbol.pfb"))
            &encnames.symbol
        else if (std.mem.eql(u8, name, "FoxitDingbats.pfb"))
            &encnames.zapf_dingbats
        else
            null;
        if (builtin) |table| {
            // The PDF built-in encodings name glyphs that the font has.
            var missing: usize = 0;
            for (table) |n| {
                if (n) |gn| missing += @intFromBool(f.gidForName(gn) == null);
            }
            try testing.expect(missing <= 1);
        } else {
            try testing.expectEqual(f.gidForName("A"), f.encoding['A']);
            try testing.expectEqual(f.gidForName("quoteright"), f.encoding['\'']);
            try testing.expect(f.encoding['A'] != null);
        }
    }
}

test "Foxit fonts: outlines of A, O, g and Aacute" {
    const gpa = testing.allocator;
    const data = try readStandardFont("FoxitSerif.pfb");
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    var p: geom.Path = .init(gpa);
    defer p.deinit();
    const Case = struct { name: []const u8, x0: f64, y0: f64, x1: f64, y1: f64, contours: usize, width: f64 };
    for ([_]Case{
        .{ .name = "A", .x0 = 0.015, .y0 = 0, .x1 = 0.706, .y1 = 0.674, .contours = 2, .width = 0.722 },
        .{ .name = "O", .x0 = 0.034, .y0 = -0.014, .x1 = 0.688, .y1 = 0.676, .contours = 2, .width = 0.722 },
        .{ .name = "g", .x0 = 0.028, .y0 = -0.218, .x1 = 0.470, .y1 = 0.460, .contours = 3, .width = 0.5 },
        .{ .name = "Aacute", .x0 = 0.015, .y0 = 0, .x1 = 0.706, .y1 = 0.890, .contours = 3, .width = 0.722 },
    }) |c| {
        p.clear();
        const gid = f.gidForName(c.name).?;
        try f.glyphPath(gid, &p);
        const b = p.bounds();
        // Control points may stick out of the curve slightly.
        try testing.expectApproxEqAbs(c.x0, b.x0, 0.01);
        try testing.expectApproxEqAbs(c.y0, b.y0, 0.01);
        try testing.expectApproxEqAbs(c.x1, b.x1, 0.01);
        try testing.expectApproxEqAbs(c.y1, b.y1, 0.01);
        try testing.expectEqual(c.contours, countMoves(&p));
        try testing.expectEqual(geom.Verb.close, p.verbs.items[p.verbs.items.len - 1]);
        try testing.expectApproxEqAbs(c.width, f.advanceWidth(gid).?, 1e-9);
    }
    try testing.expectEqual(f.gidForName("space"), f.encoding[' ']);
    try testing.expectEqual(@as(?u16, null), f.encoding[0x7F]);
}

test "fuzz: truncated and corrupted Foxit fonts" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0xCFF);
    const rnd = prng.random();
    var p: geom.Path = .init(gpa);
    defer p.deinit();
    for (foxit_fonts, 0..) |name, k| {
        const data = try readStandardFont(name);
        defer gpa.free(data);
        var cut: usize = 0;
        while (cut < data.len) : (cut += 61 + k) {
            var f = Font.parse(gpa, data[0..cut]) catch continue;
            defer f.deinit();
            for (0..f.num_glyphs) |gid| {
                f.glyphPath(@intCast(gid), &p) catch {};
                _ = f.advanceWidth(@intCast(gid));
            }
            p.clear();
        }
        const copy = try gpa.dupe(u8, data);
        defer gpa.free(copy);
        for (0..60) |_| {
            @memcpy(copy, data);
            for (0..rnd.intRangeAtMost(usize, 1, 20)) |_| copy[rnd.uintLessThan(usize, copy.len)] = rnd.int(u8);
            var f = Font.parse(gpa, copy) catch continue;
            defer f.deinit();
            for (0..f.num_glyphs) |gid| {
                f.glyphPath(@intCast(gid), &p) catch {};
                _ = f.advanceWidth(@intCast(gid));
                _ = f.glyphName(@intCast(gid));
            }
            for (0..256) |c| _ = f.gidForCid(@intCast(c));
            p.clear();
        }
    }
}

test "fuzz: random charstrings and subroutines" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x7202);
    const rnd = prng.random();
    var bufs: [8][48]u8 = undefined;
    var p: geom.Path = .init(gpa);
    defer p.deinit();
    for (0..400) |round| {
        for (&bufs) |*b| {
            for (b) |*x| {
                x.* = switch (rnd.uintLessThan(u8, 4)) {
                    0 => rnd.uintLessThan(u8, 32),
                    1, 2 => 32 + rnd.uintLessThan(u8, 215),
                    else => rnd.int(u8),
                };
            }
        }
        const glyphs = [_][]const u8{ &bufs[0], &bufs[1], &bufs[2], &bufs[3] };
        const subrs = [_][]const u8{ &bufs[4], &bufs[5] };
        const gsubrs = [_][]const u8{ &bufs[6], &bufs[7] };
        const data = try buildCff(gpa, .{
            .charstrings = &glyphs,
            .gsubrs = &gsubrs,
            .charstring_type = if (round % 4 == 0) 1 else null,
            .private = .{ .subrs = &subrs, .default_width = 500 },
        });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        // Subroutine numbers are biased by 107: let many random operands hit.
        for (0..4) |gid| {
            for (0..40) |shift| {
                const cs = @constCast(f.char_strings.get(gid).?);
                if (shift > 0) cs[rnd.uintLessThan(usize, cs.len)] = rnd.int(u8);
                f.glyphPath(@intCast(gid), &p) catch {};
                _ = f.advanceWidth(@intCast(gid));
                for (p.points.items) |pt| try testing.expect(std.math.isFinite(pt.x) and std.math.isFinite(pt.y));
                p.clear();
            }
        }
    }
}
