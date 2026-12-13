//! PDF fonts for rendering: decoding character codes, glyph selection,
//! widths, and outlines.
//!
//! Embedded programs: Type 1 (/FontFile), CFF (/FontFile3 /Type1C and
//! /CIDFontType0C), TrueType (/FontFile2) and OpenType (/FontFile3
//! /OpenType). Glyph selection for simple TrueType fonts follows ISO
//! 32000-1 §9.6.6.4 (the (3,1)/(1,0)/(3,0) cmap rules), with fallbacks for
//! the many broken subsets in the wild. Fonts that are not embedded are
//! substituted by the fonts bundled for PDF.js (Foxit CFF fonts and
//! Liberation Sans), with glyphs stretched horizontally to the PDF's
//! /Widths so line layout matches. Type 3 fonts are handled by the
//! interpreter (their glyphs are content streams).
//!
//! Glyph outlines are in em units (1.0 = font size) and cached per code.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("../document.zig");
const Document = document.Document;
const object = @import("../object.zig");
const Object = object.Object;
const Dict = object.Dict;
const encodings = @import("../encodings.zig");
const std14 = @import("../std14.zig");
const geom = @import("geom.zig");
const encnames = @import("encnames.zig");
const type1 = @import("type1.zig");
const cff = @import("cff.zig");
const truetype = @import("truetype.zig");
const cmap_mod = @import("cmap.zig");
const rangemap = @import("../rangemap.zig");
pub const CMap = cmap_mod.CMap;
pub const Code = cmap_mod.Code;

/// Font programs bundled with the binary (the PDF.js standard fonts):
/// Foxit fonts are bare CFF, Liberation Sans is TrueType. Indexes are
/// regular, bold, italic, bold italic.
pub const StdFonts = struct {
    serif: [4][]const u8 = .{ "", "", "", "" },
    fixed: [4][]const u8 = .{ "", "", "", "" },
    sans: [4][]const u8 = .{ "", "", "", "" },
    symbol: []const u8 = "",
    dingbats: []const u8 = "",
};

pub const Kind = enum { simple, type0, type3 };

pub const Program = union(enum) {
    none,
    type1: type1.Font,
    cff: cff.Font,
    truetype: truetype.Font,
    /// sfnt with a CFF table: cmaps from the sfnt, outlines from CFF.
    opentype: struct { sfnt: truetype.Font, cff: cff.Font },
};

pub const Glyph = struct {
    path: ?*const geom.Path = null,
    /// Horizontal stretch applied to substituted glyphs to match /Widths.
    hscale: f32 = 1,
};

pub const Font = struct {
    kind: Kind,
    name: []const u8 = "",
    prog: *const Program,
    substituted: bool = false,
    /// TrueType symbolic font (flag 4), or Symbol/ZapfDingbats.
    symbolic: bool = false,
    /// Simple fonts: glyph name per code from /Encoding (+ /Differences),
    /// null where the font's built-in encoding applies.
    names: [256]?[]const u8 = @splat(null),
    /// The /Encoding entry was present (TrueType rules differ).
    has_encoding: bool = false,
    widths: [256]f32 = @splat(0),
    has_width: [256]bool = @splat(false),
    missing_width: f32 = 0,
    std_metrics: ?*const std14.Metrics = null,
    // Type0
    cmap: CMap = .{},
    /// Raw /CIDToGIDMap stream (2 bytes per CID), null for Identity.
    cid_to_gid: ?[]const u8 = null,
    cid_widths: std.AutoHashMapUnmanaged(u32, f32) = .empty,
    cid_ranges: []const WRange = &.{},
    /// `cid_ranges` resolved for lookups (the first range of a CID wins).
    cid_segs: []const rangemap.Seg = &.{},
    dw: f32 = 1,
    vertical: bool = false,
    /// Vertical metrics: default [vy w1y] (DW2) in em units.
    dw2: [2]f32 = .{ 0.88, -1 },
    /// /W2 entries, single CIDs and ranges in file order; the last one
    /// that covers a CID applies (through `w2_segs`).
    w2: []const W2 = &.{},
    w2_segs: []const rangemap.Seg = &.{},
    // Type3
    char_procs: ?*Dict = null,
    font_matrix: geom.Matrix = .{ .a = 0.001, .d = 0.001 },
    resources: ?*Dict = null,

    cache: std.AutoHashMapUnmanaged(u32, Glyph) = .empty,
    /// Simple and Type 3 fonts: advances by code, once computed (finding
    /// a program's glyph may search a long cmap).
    advances: [256]?f32 = @splat(null),
    arena: Allocator,

    pub const WRange = struct { lo: u32, hi: u32, w: f32 };
    pub const W2 = struct { lo: u32, hi: u32, m: [3]f32 };

    /// The next character code in a string.
    pub fn nextCode(f: *const Font, bytes: []const u8, pos: *usize) ?Code {
        if (pos.* >= bytes.len) return null;
        if (f.kind != .type0) {
            const c = bytes[pos.*];
            pos.* += 1;
            return .{ .code = c, .len = 1 };
        }
        return f.cmap.next(bytes, pos);
    }

    pub fn cidOf(f: *const Font, c: Code) u32 {
        return f.cmap.cid(c);
    }

    /// Horizontal advance in em units (text space units per unit font size).
    pub fn advance(f: *Font, c: Code) f32 {
        switch (f.kind) {
            .simple, .type3 => {
                const code: u8 = @truncate(c.code);
                if (f.advances[code]) |w| return w;
                const w = f.simpleAdvance(c);
                f.advances[code] = w;
                return w;
            },
            .type0 => {
                const cid = f.cidOf(c);
                if (f.cid_widths.get(cid)) |w| return w;
                if (rangemap.find(f.cid_segs, cid)) |i| return f.cid_ranges[i].w;
                return f.dw;
            },
        }
    }

    fn simpleAdvance(f: *Font, c: Code) f32 {
        switch (f.kind) {
            .type0 => unreachable,
            .simple, .type3 => {
                const code: u8 = @truncate(c.code);
                if (f.has_width[code]) return f.widths[code];
                if (f.std_metrics) |m| {
                    if (m.isSymbolic()) return @as(f32, @floatFromInt(m.widths[code])) / 1000;
                    if (f.names[code]) |n| {
                        if (encodings.glyphToUnicode(n)) |cp| if (encodings.winAnsiCode(cp)) |wc| {
                            return @as(f32, @floatFromInt(m.widths[wc])) / 1000;
                        };
                    } else {
                        return @as(f32, @floatFromInt(m.widths[code])) / 1000;
                    }
                }
                if (f.missing_width > 0) return f.missing_width;
                if (f.kind == .simple) {
                    if (f.programAdvance(c)) |w| return w;
                }
                return 0.5;
            },
        }
    }

    /// Vertical writing: [w1y, vx, vy] in em units for a code.
    pub fn verticalMetrics(f: *Font, c: Code) [3]f32 {
        const cid = f.cidOf(c);
        if (rangemap.find(f.w2_segs, cid)) |i| return f.w2[i].m;
        return .{ f.dw2[1], f.advance(c) / 2, f.dw2[0] };
    }

    /// True for codes that receive word spacing (single-byte code 32).
    pub fn isWordSpace(_: *const Font, c: Code) bool {
        return c.len == 1 and c.code == 32;
    }

    /// Whether the font program has a glyph (other than .notdef) for a
    /// code. Fonts drawn by a substitute, and Type 3 fonts, have one for
    /// every code that is named or has a procedure.
    pub fn hasGlyph(f: *const Font, c: Code) bool {
        if (f.kind == .type3) {
            const procs = f.char_procs orelse return false;
            const name = f.names[@as(u8, @truncate(c.code))] orelse return false;
            return procs.contains(name);
        }
        if (f.prog.* == .none) return false;
        const id = f.glyphId(c) orelse return false;
        if (id.name) |n| return !std.mem.eql(u8, n, ".notdef");
        if (id.gid == 0) return false;
        return switch (f.prog.*) {
            .truetype => |*t| t.num_glyphs == 0 or id.gid < t.num_glyphs,
            .cff => |*cf| id.gid < cf.num_glyphs,
            .opentype => |*o| id.gid < o.cff.num_glyphs,
            else => true,
        };
    }

    /// The glyph id the program draws a code with; null when there is
    /// none, or the program is name-keyed (Type 1).
    pub fn glyphIndex(f: *const Font, c: Code) ?u32 {
        const id = f.glyphId(c) orelse return null;
        if (id.name != null) return null;
        return id.gid;
    }

    fn programAdvance(f: *Font, c: Code) ?f32 {
        const gid = f.glyphId(c) orelse return null;
        const w: ?f64 = switch (f.prog.*) {
            .truetype => |*t| t.advanceWidth(gid.gid),
            .opentype => |*o| o.sfnt.advanceWidth(gid.gid),
            .cff => |*cf| cf.advanceWidth(gid.gid),
            .type1 => null,
            .none => null,
        };
        return if (w) |v| @floatCast(v) else null;
    }

    const GlyphId = struct {
        gid: u32 = 0,
        /// Type 1 programs are name-keyed.
        name: ?[]const u8 = null,
    };

    /// Choose the glyph for a code in the font program.
    fn glyphId(f: *const Font, c: Code) ?GlyphId {
        switch (f.kind) {
            .type3 => return null,
            .type0 => {
                const cid = f.cidOf(c);
                switch (f.prog.*) {
                    .truetype => |*t| return .{ .gid = f.cidToGid(cid, t, c) },
                    .opentype => |*o| {
                        if (o.cff.is_cid) return .{ .gid = o.cff.gidForCid(cid) orelse return null };
                        return .{ .gid = f.cidToGid(cid, &o.sfnt, c) };
                    },
                    .cff => |*cf| {
                        if (cf.is_cid) return .{ .gid = cf.gidForCid(cid) orelse return null };
                        return .{ .gid = cid };
                    },
                    .type1 => |*t1| {
                        // Rare: a Type 1 program in a CIDFontType0 font.
                        const n = encnames.standard[@as(u8, @truncate(cid))] orelse return null;
                        if (!t1.hasGlyph(n)) return null;
                        return .{ .name = n };
                    },
                    .none => return null,
                }
            },
            .simple => {
                const code: u8 = @truncate(c.code);
                const name = f.names[code];
                switch (f.prog.*) {
                    .type1 => |*t1| {
                        if (name) |n| if (t1.hasGlyph(n)) return .{ .name = n };
                        if (t1.encoding[code]) |n| if (t1.hasGlyph(n)) return .{ .name = n };
                        return null;
                    },
                    .cff => |*cf| return cffSimple(cf, name, code),
                    .opentype => |*o| {
                        if (name) |n| if (o.cff.gidForName(n)) |g| return .{ .gid = g };
                        if (trueTypeSimple(f, &o.sfnt, name, code)) |g| return .{ .gid = g };
                        return cffSimple(&o.cff, name, code);
                    },
                    .truetype => |*t| return .{ .gid = trueTypeSimple(f, t, name, code) orelse return null },
                    .none => return null,
                }
            },
        }
    }

    fn cidToGid(f: *const Font, cid: u32, t: *const truetype.Font, c: Code) u32 {
        if (f.cmap.unicode) {
            // Codes are Unicode: use the font's own cmap.
            if (t.cmapLookup(3, 1, c.code)) |g| return g;
            if (t.cmapLookup(3, 10, c.code)) |g| return g;
        }
        if (f.cid_to_gid) |m| {
            const off = @as(usize, cid) * 2;
            if (off + 1 < m.len) return (@as(u32, m[off]) << 8) | m[off + 1];
            return 0;
        }
        return cid;
    }

    /// Outline for a code, cached. Type 3 glyphs are not handled here.
    pub fn glyph(f: *Font, c: Code) Allocator.Error!Glyph {
        const key = if (f.kind == .type0) f.cidOf(c) else c.code;
        if (f.cache.get(key)) |g| return g;
        var g: Glyph = .{};
        if (f.glyphId(c)) |id| {
            const p = try f.arena.create(geom.Path);
            p.* = .init(f.arena);
            var adv: ?f64 = null;
            const ok = switch (f.prog.*) {
                .type1 => |*t1| blk: {
                    const n = id.name orelse break :blk false;
                    adv = t1.glyphPath(n, p) catch break :blk false;
                    break :blk true;
                },
                .cff => |*cf| blk: {
                    cf.glyphPath(id.gid, p) catch break :blk false;
                    adv = cf.advanceWidth(id.gid);
                    break :blk true;
                },
                .truetype => |*t| blk: {
                    t.glyphPath(id.gid, p) catch break :blk false;
                    adv = t.advanceWidth(id.gid);
                    break :blk true;
                },
                .opentype => |*o| blk: {
                    o.cff.glyphPath(id.gid, p) catch break :blk false;
                    adv = o.sfnt.advanceWidth(id.gid) orelse o.cff.advanceWidth(id.gid);
                    break :blk true;
                },
                .none => false,
            };
            if (ok and !p.isEmpty()) g.path = p;
            if (f.substituted and f.kind == .simple) {
                const code: u8 = @truncate(c.code);
                if (adv) |aw| if (aw > 0.01) {
                    const want: f64 = if (f.has_width[code]) f.widths[code] else 0;
                    if (want > 0) g.hscale = @floatCast(std.math.clamp(want / aw, 0.25, 4));
                };
            }
        }
        try f.cache.put(f.arena, key, g);
        return g;
    }
};

fn cffSimple(cf: *const cff.Font, name: ?[]const u8, code: u8) ?Font.GlyphId {
    if (name) |n| if (cf.gidForName(n)) |g| return .{ .gid = g };
    if (cf.encoding[code]) |g| if (g != 0) return .{ .gid = g };
    if (name) |n| {
        // Common renamings: uniXXXX <-> standard names.
        if (encodings.glyphToUnicode(n)) |cp| {
            var buf: [16]u8 = undefined;
            const alt = std.fmt.bufPrint(&buf, "uni{X:0>4}", .{cp}) catch return null;
            if (cf.gidForName(alt)) |g| return .{ .gid = g };
        }
    }
    return null;
}

/// Simple TrueType glyph selection (ISO 32000-1 §9.6.6.4 plus fallbacks).
fn trueTypeSimple(f: *const Font, t: *const truetype.Font, name: ?[]const u8, code: u8) ?u32 {
    const c: u32 = code;
    const has31 = t.hasCmap(3, 1);
    const has30 = t.hasCmap(3, 0);
    const has10 = t.hasCmap(1, 0);
    const use_names = !f.symbolic or f.has_encoding;
    if (use_names) {
        if (name) |n| {
            if (has31) {
                if (encodings.glyphToUnicode(n)) |cp| if (t.cmapLookup(3, 1, cp)) |g| return g;
            }
            if (has10) {
                if (encnames.codeOf(&encnames.mac_roman, n)) |mc| if (t.cmapLookup(1, 0, mc)) |g| return g;
            }
            if (t.glyphForName(n)) |g| return g;
        }
    }
    if (has30) {
        for ([_]u32{ c, 0xF000 + c, 0xF100 + c, 0xF200 + c }) |cc| if (t.cmapLookup(3, 0, cc)) |g| return g;
    }
    if (has10) if (t.cmapLookup(1, 0, c)) |g| return g;
    if (has31) {
        // Symbolic fonts that use a Unicode cmap with raw codes, or the
        // standard encoding's Unicode values.
        if (t.cmapLookup(3, 1, c)) |g| return g;
        if (t.cmapLookup(3, 1, 0xF000 + c)) |g| return g;
        if (name == null) {
            if (encodings.win_ansi[code] != 0) if (t.cmapLookup(3, 1, encodings.win_ansi[code])) |g| return g;
        }
    }
    if (!has30 and !has31 and !has10) {
        if (name) |n| if (t.glyphForName(n)) |g| return g;
        if (c < t.num_glyphs) return c;
    }
    return null;
}

// Loading

pub const Warn = struct {
    ctx: *anyopaque,
    warnFn: *const fn (ctx: *anyopaque, msg: []const u8) void,

    pub fn warn(w: Warn, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch fmt;
        w.warnFn(w.ctx, msg);
    }
};

pub const Loader = struct {
    doc: *Document,
    /// Renderer-lifetime arena: fonts and parsed programs live here.
    arena: Allocator,
    std_fonts: ?*const StdFonts,
    warn: Warn,
    substitutes: [14]?*const Program = @splat(null),
    none_program: Program = .none,
    /// Embedded programs by font file stream (and key, see `embedded`),
    /// null when unusable: font dictionaries that share a font file parse
    /// it once. Twenty dictionaries naming one font with a huge table
    /// directory took 16 seconds.
    programs: std.AutoHashMapUnmanaged(usize, ?*const Program) = .empty,

    pub const Error = document.Error;

    /// Load the font dictionary `d`.
    pub fn load(l: *Loader, d: *Dict) Error!*Font {
        const doc = l.doc;
        const subtype = (try doc.getName(d, "Subtype")) orelse "Type1";
        const f = try l.arena.create(Font);
        f.* = .{ .kind = .simple, .prog = &l.none_program, .arena = l.arena };
        f.name = (try doc.getName(d, "BaseFont")) orelse "";
        if (std.mem.eql(u8, subtype, "Type0")) {
            try l.loadType0(f, d);
        } else if (std.mem.eql(u8, subtype, "Type3")) {
            try l.loadType3(f, d);
        } else {
            try l.loadSimple(f, d, subtype);
        }
        return f;
    }

    fn descriptorFlags(l: *Loader, fd: ?*Dict) Error!i64 {
        const d = fd orelse return 0;
        return (try l.doc.getInt(d, "Flags")) orelse 0;
    }

    fn loadSimple(l: *Loader, f: *Font, d: *Dict, subtype: []const u8) Error!void {
        const doc = l.doc;
        const fd = try doc.getDict(d, "FontDescriptor");
        const flags = try l.descriptorFlags(fd);
        const base = std14.stripSubset(f.name);
        f.std_metrics = std14.lookup(base);
        const is_tt = std.mem.eql(u8, subtype, "TrueType");
        f.symbolic = (flags & 4) != 0;

        // Widths.
        if (try doc.getArray(d, "Widths")) |warr| {
            const first = (try doc.getInt(d, "FirstChar")) orelse 0;
            for (warr.items, 0..) |it, i| {
                const code = first +| @as(i64, @intCast(i));
                if (code < 0 or code > 255) continue;
                const w = (try doc.resolve(it)).asNumber() orelse continue;
                f.widths[@intCast(code)] = @floatCast(w / 1000);
                f.has_width[@intCast(code)] = true;
            }
            if (warr.items.len > 0) f.std_metrics = null;
        }
        if (fd) |fdd| {
            if (try doc.getNumber(fdd, "MissingWidth")) |mw| f.missing_width = @floatCast(mw / 1000);
        }

        // Program.
        var prog: ?*const Program = null;
        if (fd) |fdd| prog = l.embedded(fdd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (prog == null) {
            prog = l.substitute(base, flags, fd);
            f.substituted = prog != null;
            if (prog == null) l.warn.warn("font '{s}' is not embedded and has no substitute; its text is not drawn", .{f.name});
        }
        if (prog) |p| f.prog = p;
        const sym_std = if (f.std_metrics) |m| m.isSymbolic() else false;
        if (f.substituted and (sym_std or isSymbolName(base))) f.symbolic = true;

        // Encoding: glyph names per code.
        var base_table: ?*const encnames.Table = null;
        const enc_obj = try doc.getObj(d, "Encoding");
        if (enc_obj) |eo| {
            f.has_encoding = true;
            switch (eo) {
                .name => |n| base_table = encnames.fromName(n),
                .dict => |ed| {
                    if (try doc.getName(ed, "BaseEncoding")) |bn| base_table = encnames.fromName(bn);
                },
                else => {},
            }
        }
        const builtin_only = f.prog.* == .type1 or f.prog.* == .cff or f.prog.* == .opentype;
        if (base_table == null) {
            // No base encoding: embedded Type 1/CFF programs use their
            // built-in encoding (names stay null); symbolic substitutes
            // too. Others default to StandardEncoding (TrueType: WinAnsi is
            // what producers mean in practice for non-symbolic fonts).
            if (f.substituted) {
                // The bundled Symbol and Dingbats programs are looked up by
                // glyph name through the fonts' standard encodings.
                const is_dingbats = std.ascii.findIgnoreCase(base, "dingbat") != null or std.ascii.findIgnoreCase(base, "zapf") != null;
                if (is_dingbats) {
                    base_table = &encnames.zapf_dingbats;
                } else if (isSymbolName(base) or (if (f.std_metrics) |m| m == &std14.symbol else false)) {
                    base_table = &encnames.symbol;
                } else if (!f.symbolic) base_table = &encnames.standard;
            } else if (!builtin_only and !f.symbolic) {
                base_table = if (is_tt) &encnames.win_ansi else &encnames.standard;
            }
        }
        if (base_table) |t| f.names = t.*;
        if (enc_obj) |eo| if (eo == .dict) {
            if (try doc.getArray(eo.dict, "Differences")) |diffs| {
                var code: i64 = 0;
                for (diffs.items) |it| {
                    const v = try doc.resolve(it);
                    switch (v) {
                        .integer => |n| code = n,
                        .real => |r| code = if (std.math.isNan(r)) -1 else @intFromFloat(std.math.clamp(r, -1, 256)),
                        .name => |n| {
                            if (code >= 0 and code <= 255) f.names[@intCast(code)] = n;
                            code +|= 1;
                        },
                        else => {},
                    }
                }
            }
        };
    }

    fn loadType3(l: *Loader, f: *Font, d: *Dict) Error!void {
        const doc = l.doc;
        f.kind = .type3;
        if (try doc.getArray(d, "FontMatrix")) |m| {
            if (m.items.len >= 6) {
                var v: [6]f64 = undefined;
                for (0..6) |i| v[i] = (try doc.resolve(m.items[i])).asNumber() orelse 0;
                f.font_matrix = geom.Matrix.fromArray(v);
            }
        }
        f.char_procs = try doc.getDict(d, "CharProcs");
        f.resources = try doc.getDict(d, "Resources");
        if (try doc.getArray(d, "Widths")) |warr| {
            const first = (try doc.getInt(d, "FirstChar")) orelse 0;
            for (warr.items, 0..) |it, i| {
                const code = first +| @as(i64, @intCast(i));
                if (code < 0 or code > 255) continue;
                const w = (try doc.resolve(it)).asNumber() orelse continue;
                // Glyph space -> text space through the font matrix.
                f.widths[@intCast(code)] = @floatCast(w * f.font_matrix.a);
                f.has_width[@intCast(code)] = true;
            }
        }
        if (try doc.getDict(d, "Encoding")) |ed| {
            if (try doc.getArray(ed, "Differences")) |diffs| {
                var code: i64 = 0;
                for (diffs.items) |it| {
                    const v = try doc.resolve(it);
                    switch (v) {
                        .integer => |n| code = n,
                        .name => |n| {
                            if (code >= 0 and code <= 255) f.names[@intCast(code)] = n;
                            code +|= 1;
                        },
                        else => {},
                    }
                }
            }
        }
    }

    fn loadType0(l: *Loader, f: *Font, d: *Dict) Error!void {
        const doc = l.doc;
        f.kind = .type0;
        // Encoding CMap.
        f.cmap = CMap.identity_h;
        if (try doc.getObj(d, "Encoding")) |eo| switch (eo) {
            .name => |n| {
                f.cmap = cmap_mod.predefined(n);
                if (f.cmap.unknown) l.warn.warn("CMap '{s}' is not built in; codes are used as CIDs", .{n});
            },
            .stream => |s| {
                var used: ?CMap = null;
                if (try doc.getObj(s.dict, "UseCMap")) |u| {
                    if (u.asName()) |n| used = cmap_mod.predefined(n);
                }
                const data = doc.decodeStream(s) catch "";
                f.cmap = try cmap_mod.parse(l.arena, data, if (used) |*u| u else null);
            },
            else => {},
        };
        f.vertical = f.cmap.vertical;
        const desc_arr = (try doc.getArray(d, "DescendantFonts")) orelse return;
        if (desc_arr.items.len == 0) return;
        const cid_font = (try doc.resolve(desc_arr.items[0])).asDict() orelse return;
        if (try doc.getNumber(cid_font, "DW")) |dw| f.dw = @floatCast(dw / 1000);
        if (try doc.getArray(cid_font, "W")) |w| try l.loadCidWidths(f, w);
        if (try doc.getArray(cid_font, "DW2")) |a| {
            if (a.items.len >= 2) {
                f.dw2 = .{ @floatCast(((try doc.resolve(a.items[0])).asNumber() orelse 880) / 1000), @floatCast(((try doc.resolve(a.items[1])).asNumber() orelse -1000) / 1000) };
            }
        }
        if (try doc.getArray(cid_font, "W2")) |w2| try l.loadCidW2(f, w2);
        if (try doc.getObj(cid_font, "CIDToGIDMap")) |m| {
            if (m.asStream()) |s| f.cid_to_gid = doc.decodeStream(s) catch null;
        }
        const fd = try doc.getDict(cid_font, "FontDescriptor");
        var prog: ?*const Program = null;
        if (fd) |fdd| prog = l.embedded(fdd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (prog) |p| {
            f.prog = p;
        } else {
            l.warn.warn("CID font '{s}' is not embedded; its text is not drawn", .{f.name});
        }
    }

    fn loadCidWidths(l: *Loader, f: *Font, w: *object.Array) Error!void {
        const doc = l.doc;
        var ranges: std.ArrayList(Font.WRange) = .empty;
        var i: usize = 0;
        const items = w.items;
        var count: usize = 0;
        while (i < items.len) {
            const first = (try doc.resolve(items[i])).asInt() orelse break;
            if (i + 1 >= items.len) break;
            const second = try doc.resolve(items[i + 1]);
            if (second.asArray()) |list| {
                for (list.items, 0..) |it, k| {
                    const wv = (try doc.resolve(it)).asNumber() orelse continue;
                    const cid = first +| @as(i64, @intCast(k));
                    if (cid < 0 or cid > std.math.maxInt(u32)) continue;
                    try f.cid_widths.put(l.arena, @intCast(cid), @floatCast(wv / 1000));
                    count += 1;
                    if (count > 1 << 20) break;
                }
                i += 2;
            } else {
                if (i + 2 >= items.len) break;
                const last = second.asInt() orelse break;
                const wv = (try doc.resolve(items[i + 2])).asNumber() orelse 0;
                if (first >= 0 and last >= first and last <= std.math.maxInt(u32)) {
                    try ranges.append(l.arena, .{ .lo = @intCast(first), .hi = @intCast(last), .w = @floatCast(wv / 1000) });
                }
                i += 3;
            }
        }
        f.cid_ranges = ranges.items;
        f.cid_segs = try rangemap.build(l.arena, ranges.items.len, ranges.items, struct {
            fn get(rs: []const Font.WRange, k: usize) [2]u64 {
                return .{ rs[k].lo, rs[k].hi };
            }
        }.get, .first);
    }

    /// /W2 entries are kept as ranges (one per CID of the list form), not
    /// expanded per CID: thousands of 65536-CID ranges took most of a
    /// minute to load.
    fn loadCidW2(l: *Loader, f: *Font, w: *object.Array) Error!void {
        const doc = l.doc;
        var entries: std.ArrayList(Font.W2) = .empty;
        var i: usize = 0;
        const items = w.items;
        while (i < items.len) {
            const first = (try doc.resolve(items[i])).asInt() orelse break;
            if (i + 1 >= items.len) break;
            const second = try doc.resolve(items[i + 1]);
            if (second.asArray()) |list| {
                var k: usize = 0;
                while (k + 2 < list.items.len) : (k += 3) {
                    const cid = std.math.cast(u32, first +| @as(i64, @intCast(k / 3))) orelse break;
                    const a = (try doc.resolve(list.items[k])).asNumber() orelse 0;
                    const b = (try doc.resolve(list.items[k + 1])).asNumber() orelse 0;
                    const c = (try doc.resolve(list.items[k + 2])).asNumber() orelse 0;
                    try entries.append(l.arena, .{ .lo = cid, .hi = cid, .m = .{ @floatCast(a / 1000), @floatCast(b / 1000), @floatCast(c / 1000) } });
                }
                i += 2;
            } else {
                if (i + 4 >= items.len) break;
                const last = second.asInt() orelse break;
                const a = (try doc.resolve(items[i + 2])).asNumber() orelse 0;
                const b = (try doc.resolve(items[i + 3])).asNumber() orelse 0;
                const c = (try doc.resolve(items[i + 4])).asNumber() orelse 0;
                if (first >= 0 and last >= first and last - first < 1 << 16 and last <= std.math.maxInt(u32)) {
                    try entries.append(l.arena, .{ .lo = @intCast(first), .hi = @intCast(last), .m = .{ @floatCast(a / 1000), @floatCast(b / 1000), @floatCast(c / 1000) } });
                }
                i += 5;
            }
        }
        f.w2 = entries.items;
        f.w2_segs = try rangemap.build(l.arena, entries.items.len, entries.items, struct {
            fn get(es: []const Font.W2, k: usize) [2]u64 {
                return .{ es[k].lo, es[k].hi };
            }
        }.get, .last);
    }

    /// The embedded font program of a font descriptor, parsed once per
    /// font file stream; null when there is none or it is unusable.
    fn embedded(l: *Loader, fd: *Dict) !?*const Program {
        const doc = l.doc;
        inline for (.{ "FontFile", "FontFile2", "FontFile3" }, 0..) |key, kind| {
            if (try doc.getStream(fd, key)) |s| {
                // Streams are bigger than 3 bytes: one key per stream and kind.
                const id = @intFromPtr(s) + kind;
                if (l.programs.get(id)) |p| return p;
                const p: ?*const Program = l.parseProgram(s, kind) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                try l.programs.put(l.arena, id, p);
                return p;
            }
        }
        return null;
    }

    /// Parse the program of a /FontFile (kind 0), /FontFile2 (1) or
    /// /FontFile3 (2) stream.
    fn parseProgram(l: *Loader, s: *const object.Stream, kind: usize) !*const Program {
        const data = try l.doc.decodeStream(s);
        const p = try l.arena.create(Program);
        switch (kind) {
            // Some producers put CFF or TrueType data under /FontFile.
            0 => if (looksLikeCff(data)) {
                p.* = .{ .cff = try cff.Font.parse(l.arena, data) };
            } else if (looksLikeSfnt(data)) {
                p.* = try sfntProgram(l.arena, data);
            } else {
                p.* = .{ .type1 = try type1.Font.parse(l.arena, data) };
            },
            1 => if (looksLikeCff(data)) {
                p.* = .{ .cff = try cff.Font.parse(l.arena, data) };
            } else {
                p.* = try sfntProgram(l.arena, data);
            },
            else => if (looksLikeSfnt(data)) {
                p.* = try sfntProgram(l.arena, data);
            } else if (looksLikeCff(data)) {
                p.* = .{ .cff = try cff.Font.parse(l.arena, data) };
            } else {
                p.* = .{ .type1 = try type1.Font.parse(l.arena, data) };
            },
        }
        return p;
    }

    /// Choose and parse a bundled substitute for a non-embedded font.
    fn substitute(l: *Loader, base: []const u8, flags: i64, fd: ?*Dict) ?*const Program {
        const sf = l.std_fonts orelse return null;
        const lower_buf = std.ascii.allocLowerString(l.arena, base) catch return null;
        const has = struct {
            fn f(s: []const u8, n: []const u8) bool {
                return std.mem.indexOf(u8, s, n) != null;
            }
        }.f;
        var weight: f64 = 400;
        if (fd) |d| weight = (l.doc.getNumber(d, "FontWeight") catch null) orelse 400;
        const bold = has(lower_buf, "bold") or has(lower_buf, "black") or has(lower_buf, "heavy") or has(lower_buf, "semibold") or has(lower_buf, "demi") or (flags & (1 << 18)) != 0 or weight >= 600;
        const italic = has(lower_buf, "italic") or has(lower_buf, "oblique") or has(lower_buf, "inclined") or (flags & (1 << 6)) != 0;
        const style: usize = @as(usize, if (bold) 1 else 0) + @as(usize, if (italic) 2 else 0);
        var slot: usize = undefined;
        var bytes: []const u8 = undefined;
        if (has(lower_buf, "dingbat") or has(lower_buf, "zapf")) {
            slot = 12;
            bytes = sf.dingbats;
        } else if (std.mem.eql(u8, lower_buf, "symbol") or std.mem.startsWith(u8, lower_buf, "symbol,") or std.mem.startsWith(u8, lower_buf, "symbolmt")) {
            slot = 13;
            bytes = sf.symbol;
        } else if (has(lower_buf, "courier") or has(lower_buf, "mono") or has(lower_buf, "consol") or has(lower_buf, "fixed") or (flags & 1) != 0) {
            slot = 4 + style;
            bytes = sf.fixed[style];
        } else if (isSerif(lower_buf, flags)) {
            slot = style;
            bytes = sf.serif[style];
        } else {
            slot = 8 + style;
            bytes = sf.sans[style];
        }
        if (bytes.len == 0) return null;
        if (l.substitutes[slot]) |p| return p;
        const p = l.arena.create(Program) catch return null;
        if (looksLikeSfnt(bytes)) {
            p.* = sfntProgram(l.arena, bytes) catch return null;
        } else {
            p.* = .{ .cff = cff.Font.parse(l.arena, bytes) catch return null };
        }
        l.substitutes[slot] = p;
        return p;
    }
};

/// Whether a font (lower-case base name, descriptor flags) is a serif
/// design, as used to pick a substitute.
pub fn isSerif(lower: []const u8, flags: i64) bool {
    const sans_names = [_][]const u8{ "helvetica", "arial", "verdana", "tahoma", "calibri", "segoe", "trebuchet", "futura", "gill", "frutiger", "univers", "sans", "myriad", "lucida", "dejavu", "liberation", "open", "roboto", "franklin", "century gothic", "avenir" };
    for (sans_names) |n| if (std.mem.indexOf(u8, lower, n) != null) {
        // "liberation serif", "dejavu serif"...
        return std.mem.indexOf(u8, lower, "serif") != null and std.mem.indexOf(u8, lower, "sans") == null;
    };
    const serif_names = [_][]const u8{ "times", "roman", "serif", "georgia", "garamond", "cambria", "palatino", "book", "minion", "baskerville", "bodoni", "caslon", "century", "cmr", "nimbusrom", "tex" };
    for (serif_names) |n| if (std.mem.indexOf(u8, lower, n) != null) return true;
    return (flags & 2) != 0;
}

fn isSymbolName(base: []const u8) bool {
    return std.mem.eql(u8, base, "Symbol") or std.mem.eql(u8, base, "ZapfDingbats") or std.mem.startsWith(u8, base, "Symbol,");
}

fn looksLikeCff(data: []const u8) bool {
    return data.len >= 4 and data[0] == 1 and data[1] == 0 and data[2] >= 4 and data[3] >= 1 and data[3] <= 4;
}

fn looksLikeSfnt(data: []const u8) bool {
    if (data.len < 12) return false;
    const tag = data[0..4];
    return std.mem.eql(u8, tag, "\x00\x01\x00\x00") or std.mem.eql(u8, tag, "true") or std.mem.eql(u8, tag, "OTTO") or std.mem.eql(u8, tag, "ttcf");
}

fn sfntProgram(arena: Allocator, data: []const u8) !Program {
    const t = try truetype.Font.parse(arena, data);
    if (!t.hasGlyf()) {
        if (t.table("CFF ")) |c| {
            return .{ .opentype = .{ .sfnt = t, .cff = try cff.Font.parse(arena, c) } };
        }
    }
    return .{ .truetype = t };
}

const testing = std.testing;

fn testIgnoreWarning(_: *anyopaque, _: []const u8) void {}

/// A document whose objects 5, 6, ... are `objs` ("/Length L" in a stream
/// dictionary stands for the length of its data); it has no xref and is
/// repaired on opening.
fn testDoc(gpa: Allocator, objs: []const []const u8) !*Document {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "%PDF-1.7\n1 0 obj\n<</Type/Catalog/Pages 2 0 R>>\nendobj\n2 0 obj\n<</Type/Pages/Kids[]/Count 0>>\nendobj\n");
    for (objs, 5..) |o, n| {
        if (std.mem.indexOf(u8, o, "/Length L>>\nstream\n")) |at| {
            const data_start = at + "/Length L>>\nstream\n".len;
            const data_end = std.mem.lastIndexOf(u8, o, "\nendstream").?;
            try buf.print(gpa, "{d} 0 obj\n{s}/Length {d}{s}\nendobj\n", .{ n, o[0..at], data_end - data_start, o[at + "/Length L".len ..] });
        } else try buf.print(gpa, "{d} 0 obj\n{s}\nendobj\n", .{ n, o });
    }
    try buf.appendSlice(gpa, "trailer\n<</Root 1 0 R>>\n%%EOF\n");
    return Document.open(gpa, buf.items, .{});
}

fn testLoad(l: *Loader, num: u32) !*Font {
    const d = (try l.doc.get(.{ .num = num })).asDict().?;
    return l.load(d);
}

test "font dictionaries with numbers at the integer limits" {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, &.{
        "<</Type/Font/Subtype/Type1/BaseFont/Helvetica/FirstChar 9223372036854775807/Widths[500 600]>>",
        "<</Type/Font/Subtype/Type1/BaseFont/Helvetica/FirstChar -9223372036854775808/Widths[500 600]/Encoding<</Differences[9223372036854775807/a/b 255/c/d]>>>>",
        "<</Type/Font/Subtype/Type3/FontMatrix[0.001 0 0 0.001 0 0]/CharProcs<<>>/FirstChar 9223372036854775807/Widths[1 2]/Encoding<</Differences[9223372036854775807/a/b]>>>>",
        "<</Type/Font/Subtype/Type0/BaseFont/X/Encoding 9 0 R/DescendantFonts[10 0 R]>>",
        "<</Length L>>\nstream\n1 begincodespacerange <00> <FF> endcodespacerange\n1 begincidrange <00> <FF> 4294967295 endcidrange\nendstream",
        "<</Type/Font/Subtype/CIDFontType2/BaseFont/X/W[9223372036854775807[1 2] 4294967295[3 4] 4294967290 9223372036854775807 5]" ++
            "/W2[4294967296 4294967296 1 2 3 9223372036854775807[1 2 3 4 5 6] 4294967295[7 8 9 10 11 12]]>>",
    });
    defer doc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var l: Loader = .{ .doc = doc, .arena = arena.allocator(), .std_fonts = null, .warn = .{ .ctx = doc, .warnFn = testIgnoreWarning } };
    const f1 = try testLoad(&l, 5);
    try testing.expect(!f1.has_width['A']);
    const f2 = try testLoad(&l, 6);
    try testing.expectEqualStrings("c", f2.names[255].?);
    const f3 = try testLoad(&l, 7);
    try testing.expectEqual(@as(?[]const u8, null), f3.names['a']);
    const f4 = try testLoad(&l, 8);
    // CID 4294967295 + 1 is past the CIDs: CID 0.
    try testing.expectEqual(@as(u32, 4294967295), f4.cidOf(.{ .code = 0, .len = 1 }));
    try testing.expectEqual(@as(u32, 0), f4.cidOf(.{ .code = 1, .len = 1 }));
    try testing.expectEqual(@as(f32, 0.003), f4.advance(.{ .code = 0, .len = 1 }));
    try testing.expectEqual(@as(f32, 1), f4.advance(.{ .code = 1, .len = 1 }));
    // The W2 range past 32-bit CIDs is dropped; so are list entries past them.
    try testing.expectEqual([3]f32{ 0.007, 0.008, 0.009 }, f4.verticalMetrics(.{ .code = 0, .len = 1 }));
    try testing.expectEqual(@as(usize, 1), f4.w2.len);
}

test "W and W2: lists and ranges, which definition applies" {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, &.{
        "<</Type/Font/Subtype/Type0/BaseFont/X/Encoding/Identity-V/DescendantFonts[6 0 R]>>",
        "<</Type/Font/Subtype/CIDFontType2/BaseFont/X/DW 900/W[10 20 500 15 25 600 12[700] 40 30 1]/W2[10 20 1 2 3 15[4 5 6] 18 30 7 8 9]>>",
    });
    defer doc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var l: Loader = .{ .doc = doc, .arena = arena.allocator(), .std_fonts = null, .warn = .{ .ctx = doc, .warnFn = testIgnoreWarning } };
    const f = try testLoad(&l, 5);
    const adv = struct {
        fn of(font: *Font, cid: u32) f32 {
            return font.advance(.{ .code = cid, .len = 2 });
        }
    }.of;
    // /W: single CIDs first, then the first range that covers the CID.
    try testing.expectEqual(@as(f32, 0.7), adv(f, 12));
    try testing.expectEqual(@as(f32, 0.5), adv(f, 16));
    try testing.expectEqual(@as(f32, 0.6), adv(f, 22));
    try testing.expectEqual(@as(f32, 0.9), adv(f, 26));
    try testing.expectEqual(@as(f32, 0.9), adv(f, 35)); // 40 30: empty
    // /W2: the last entry that covers the CID.
    const vm = struct {
        fn of(font: *Font, cid: u32) [3]f32 {
            return font.verticalMetrics(.{ .code = cid, .len = 2 });
        }
    }.of;
    try testing.expectEqual([3]f32{ 0.001, 0.002, 0.003 }, vm(f, 12));
    try testing.expectEqual([3]f32{ 0.004, 0.005, 0.006 }, vm(f, 15));
    try testing.expectEqual([3]f32{ 0.007, 0.008, 0.009 }, vm(f, 19));
    try testing.expectEqual([3]f32{ 0.007, 0.008, 0.009 }, vm(f, 30));
    try testing.expectEqual([3]f32{ -1, 0.45, 0.88 }, vm(f, 31));
}

test "thousands of W and W2 ranges load and look up quickly" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // 5000 W2 ranges of 65536 CIDs each were expanded into a table of
    // every CID (most of a minute); 50000 W ranges were scanned per glyph.
    var cid_font: std.ArrayList(u8) = .empty;
    try cid_font.appendSlice(a, "<</Type/Font/Subtype/CIDFontType2/BaseFont/X/W2[");
    for (0..5000) |i| try cid_font.print(a, "{d} {d} -1000 500 880 ", .{ i * 10, i * 10 + 65535 });
    try cid_font.appendSlice(a, "]/W[");
    for (0..50_000) |i| try cid_font.print(a, "{d} {d} {d} ", .{ 2 * i, 2 * i + 1, i % 1000 });
    try cid_font.appendSlice(a, "]>>");
    const doc = try testDoc(gpa, &.{ "<</Type/Font/Subtype/Type0/BaseFont/X/Encoding/Identity-V/DescendantFonts[6 0 R]>>", cid_font.items });
    defer doc.deinit();
    var l: Loader = .{ .doc = doc, .arena = a, .std_fonts = null, .warn = .{ .ctx = doc, .warnFn = testIgnoreWarning } };
    const f = try testLoad(&l, 5);
    var sum: f64 = 0;
    for (0..200_000) |i| {
        const c: Code = .{ .code = @intCast(i % 100_000), .len = 2 };
        sum += f.advance(c) + f.verticalMetrics(c)[1];
    }
    try testing.expect(sum > 0);
    try testing.expectEqual(@as(f32, 0.345), f.advance(.{ .code = 2 * 12345, .len = 2 }));
}

test "font dictionaries that share a font file parse it once" {
    const gpa = testing.allocator;
    // An sfnt with an empty cmap table, as hex.
    const sfnt = "\x00\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00cmap\x00\x00\x00\x00\x00\x00\x00\x1c\x00\x00\x00\x00";
    const hex = comptime blk: {
        var h: [2 * sfnt.len]u8 = undefined;
        for (sfnt, 0..) |b, i| {
            h[2 * i] = "0123456789ABCDEF"[b >> 4];
            h[2 * i + 1] = "0123456789ABCDEF"[b & 15];
        }
        break :blk h;
    };
    const font_file = "<</Filter/ASCIIHexDecode/Length L>>\nstream\n" ++ hex ++ ">\nendstream";
    const doc = try testDoc(gpa, &.{
        "<</Type/Font/Subtype/TrueType/BaseFont/A/FontDescriptor 9 0 R>>",
        "<</Type/Font/Subtype/TrueType/BaseFont/B/FontDescriptor 10 0 R>>",
        "<</Type/Font/Subtype/TrueType/BaseFont/C/FontDescriptor 12 0 R>>",
        "<</Type/Font/Subtype/TrueType/BaseFont/D/FontDescriptor 13 0 R>>",
        "<</Type/FontDescriptor/FontName/A/Flags 32/FontFile2 11 0 R>>",
        "<</Type/FontDescriptor/FontName/B/Flags 32/FontFile2 11 0 R>>",
        font_file,
        "<</Type/FontDescriptor/FontName/C/Flags 32/FontFile2 14 0 R>>",
        "<</Type/FontDescriptor/FontName/D/Flags 32/FontFile2 14 0 R>>",
        "<</Length L>>\nstream\nnot a font\nendstream",
    });
    defer doc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var l: Loader = .{ .doc = doc, .arena = arena.allocator(), .std_fonts = null, .warn = .{ .ctx = doc, .warnFn = testIgnoreWarning } };
    const fa = try testLoad(&l, 5);
    const fb = try testLoad(&l, 6);
    try testing.expect(fa.prog.* == .truetype);
    try testing.expectEqual(fa.prog, fb.prog);
    const fc = try testLoad(&l, 7);
    const fd = try testLoad(&l, 8);
    try testing.expect(fc.prog.* == .none and fd.prog.* == .none);
    try testing.expectEqual(@as(u32, 2), l.programs.count());
}
