//! Fonts for XFA forms. A `<font>` names a typeface, a weight and a
//! posture; `Book.face` finds them among the fonts the PDF embeds (the
//! AcroForm's /DR and the resources of its pages, where XFA forms carry
//! their fonts), matching names the way XFA viewers do, and otherwise
//! takes the bundled substitute: Liberation Sans for sans-serif
//! typefaces, the Foxit serif and fixed-pitch fonts, Symbol and Dingbats.
//!
//! A face draws each character with the first font that has a glyph for
//! it: its own, its substitute, the other bundled fonts, the other fonts
//! of the PDF, then the fonts installed on the system (sysfonts.zig, when
//! Book.useSystemFonts was given its cache). Only a character no font
//! has is drawn as the face's missing-glyph box. Metrics come from the font programs (advance widths,
//! ascent, descent, line gap, pair kerning from TrueType 'kern' tables), in
//! em units (1 = the font size). fontembed.zig turns the glyphs drawn into
//! PDF fonts.
//!
//! Without font programs (no bundled fonts and none in the PDF) a face
//! falls back to the Standard 14 metrics and WinAnsi.
//!
//! The PDF's fonts are untrusted: their number, their programs and the
//! work spent on them are bounded; a font that cannot be read is skipped.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const object = @import("object.zig");
const Dict = object.Dict;
const Object = object.Object;
const std14 = @import("std14.zig");
const encodings = @import("encodings.zig");
const text = @import("text.zig");
const rfont = @import("render/font.zig");
const geom = @import("render/geom.zig");
const encnames = @import("render/encnames.zig");
const truetype = @import("render/truetype.zig");
const cff = @import("render/cff.zig");
const type1 = @import("render/type1.zig");
const sysfonts = @import("sysfonts.zig");

pub const StdFonts = rfont.StdFonts;
pub const Program = rfont.Program;
pub const Error = Allocator.Error;

/// Fonts of the PDF looked at, at most.
const max_pdf_fonts = 64;
/// Glyph names read from one name-keyed program, at most.
const max_names = 1 << 16;
/// Characters a face remembers the glyph of, at most. Past them it still
/// remembers which characters no font has (a bit each), the costly ones
/// to look up again.
const max_cached = 1 << 16;
/// Characters (Unicode scalar values and surrogates) a bit set covers.
const code_points = 0x110000;

pub const Class = enum { sans, serif, fixed, symbol, dingbats };

fn lowerContains(hay: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(hay, needle) != null;
}

/// The kind of design a typeface name suggests: monospaced (Courier,
/// Consolas, OCR...), serif (Times, Georgia, Garamond...), the symbol
/// fonts, or sans-serif (the rest).
pub fn classify(typeface: []const u8) Class {
    const f = typeface[0..@min(typeface.len, 128)];
    if (std.ascii.eqlIgnoreCase(f, "Symbol") or std.ascii.startsWithIgnoreCase(f, "Symbol,") or std.ascii.eqlIgnoreCase(f, "SymbolMT")) return .symbol;
    if (lowerContains(f, "zapf") or lowerContains(f, "dingbat")) return .dingbats;
    const mono = lowerContains(f, "courier") or lowerContains(f, "mono") or lowerContains(f, "consol") or lowerContains(f, "lucida console") or lowerContains(f, "ocr") or lowerContains(f, "fixed");
    if (mono) return .fixed;
    const serif = !lowerContains(f, "sans") and (lowerContains(f, "times") or lowerContains(f, "serif") or lowerContains(f, "georgia") or
        lowerContains(f, "garamond") or lowerContains(f, "minion") or lowerContains(f, "palatino") or lowerContains(f, "cambria") or
        lowerContains(f, "book") or lowerContains(f, "century") or lowerContains(f, "baskerville") or lowerContains(f, "caslon") or
        lowerContains(f, "bodoni") or lowerContains(f, "roman"));
    return if (serif) .serif else .sans;
}

/// The Standard 14 font of a class and style.
pub fn std14For(class: Class, bold: bool, italic: bool) *const std14.Metrics {
    return switch (class) {
        .symbol => &std14.symbol,
        .dingbats => &std14.zapfdingbats,
        .fixed => if (bold and italic) &std14.courier_boldoblique else if (bold) &std14.courier_bold else if (italic) &std14.courier_oblique else &std14.courier,
        .serif => if (bold and italic) &std14.times_bolditalic else if (bold) &std14.times_bold else if (italic) &std14.times_italic else &std14.times_roman,
        .sans => if (bold and italic) &std14.helvetica_boldoblique else if (bold) &std14.helvetica_bold else if (italic) &std14.helvetica_oblique else &std14.helvetica,
    };
}

/// How a source's font file can go into the drawn pages as it is.
pub const Reuse = enum {
    /// Its outlines are copied into a new font (bundled fonts, Type 1
    /// and name-keyed CFF programs).
    none,
    /// A TrueType program: drawn by glyph id (CIDFontType2).
    truetype,
    /// A CID-keyed CFF program: drawn by CID (CIDFontType0).
    cid_cff,
};

/// A font program a face draws glyphs with. Glyphs are named by a key:
/// the glyph id (TrueType, CFF) or the index of the glyph name (Type 1).
pub const Source = struct {
    a: Allocator,
    bundled: bool,
    /// PostScript name, without a subset tag.
    name: []const u8,
    bold: bool = false,
    italic: bool = false,
    class: Class = .sans,
    prog: *const Program,
    /// Type 1: glyph names by key.
    names: []const []const u8 = &.{},
    /// Characters looked up through glyph names or the PDF's codes.
    map: std.AutoHashMapUnmanaged(u21, u32) = .empty,
    /// Characters below 256 drawn by their code in the program's own
    /// encoding first (symbol fonts: "a" is alpha in Symbol).
    by_code: bool = false,
    widths: std.AutoHashMapUnmanaged(u32, f32) = .empty,
    /// The PDF font (dictionary and descriptor) it comes from.
    dict: ?*Dict = null,
    descriptor: ?*Dict = null,
    reuse: Reuse = .none,
    /// The Standard 14 font a bundled font stands for.
    std: ?*const std14.Metrics = null,
    // Metrics, em units; descent positive (below the baseline).
    ascent: f64 = 0.8,
    descent: f64 = 0.2,
    cap_height: f64 = 0.7,
    /// As XFA viewers measure lines: the first line is
    /// max(1, line_height - line_gap) high, the next ones
    /// max(1.2, line_height).
    line_height: f64 = 1.2,
    line_gap: f64 = 0.2,
    underline_pos: f64 = -0.1,
    underline_thickness: f64 = 0.05,
    strike_pos: f64 = 0.26,
    strike_thickness: f64 = 0.05,
    italic_angle: f64 = 0,
    bbox: [4]f64 = .{ 0, -0.2, 1, 0.9 },
    kern: ?Kern = null,

    /// The glyph key for a character; null when the program has none.
    pub fn lookup(s: *const Source, cp: u21) ?u32 {
        if (s.by_code and cp < 256) if (s.codeGlyph(@intCast(cp))) |k| return k;
        switch (s.prog.*) {
            .truetype => |*t| if (ttLookup(t, cp)) |g| return g,
            .opentype => |*o| if (ttLookup(&o.sfnt, cp)) |g| if (g < o.cff.num_glyphs) return g,
            else => {},
        }
        if (s.map.get(cp)) |k| return k;
        return null;
    }

    /// The glyph of a code in the program's built-in encoding.
    fn codeGlyph(s: *const Source, code: u8) ?u32 {
        // The bundled Symbol and Dingbats programs: their standard encodings.
        if (s.bundled and (s.class == .symbol or s.class == .dingbats)) {
            const table = if (s.class == .symbol) &encnames.symbol else &encnames.zapf_dingbats;
            const n = table[code] orelse return null;
            return switch (s.prog.*) {
                .cff => |*c| if (c.gidForName(n)) |g| g else null,
                else => null,
            };
        }
        switch (s.prog.*) {
            .cff => |*c| if (c.encoding[code]) |g| if (g != 0) return g,
            .type1 => |*t| if (t.encoding[code]) |n| return s.nameKey(n),
            .truetype => |*t| {
                if (t.cmapLookup(3, 0, 0xF000 + @as(u32, code))) |g| return g;
                if (t.cmapLookup(3, 0, code)) |g| return g;
                if (t.cmapLookup(1, 0, code)) |g| return g;
            },
            else => {},
        }
        return null;
    }

    /// The character a glyph drawn for `cp` shows: a symbol font drawing
    /// by code ("a" as alpha in Symbol) shows its glyph's character, which
    /// the ToUnicode map then gives, as pdftotext reads Symbol and
    /// ZapfDingbats text; otherwise `cp`.
    pub fn shownChar(s: *const Source, key: u32, cp: u21) u21 {
        if (!s.by_code or cp >= 256) return cp;
        const code: u8 = @intCast(cp);
        if (s.codeGlyph(code) != key) return cp;
        if (s.class == .dingbats) return dingbatsUnicode(code) orelse cp;
        const name: ?[]const u8 = if (s.bundled and s.class == .symbol) encnames.symbol[code] else switch (s.prog.*) {
            .cff => |*c| c.glyphName(key),
            .type1 => if (key < s.names.len) s.names[key] else null,
            else => null,
        };
        return encodings.glyphToUnicode(name orelse return cp) orelse cp;
    }

    fn nameKey(s: *const Source, name: []const u8) ?u32 {
        for (s.names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
        return null;
    }

    /// The key of the missing-glyph (.notdef) glyph.
    pub fn notdef(s: *const Source) u32 {
        if (s.prog.* == .type1) return s.nameKey(".notdef") orelse 0;
        return 0;
    }

    /// Advance width of a glyph, em.
    pub fn advance(s: *Source, key: u32) f64 {
        if (s.widths.get(key)) |w| return w;
        const w: f64 = switch (s.prog.*) {
            .truetype => |*t| t.advanceWidth(key),
            .opentype => |*o| o.sfnt.advanceWidth(key) orelse o.cff.advanceWidth(key),
            .cff => |*c| c.advanceWidth(key),
            .type1 => |*t| if (key < s.names.len) t.advanceWidth(s.names[key]) else null,
            .none => null,
        } orelse 0;
        const clamped: f64 = if (std.math.isFinite(w)) std.math.clamp(w, -4, 4) else 0;
        s.widths.put(s.a, key, @floatCast(clamped)) catch {};
        return clamped;
    }

    /// Append the outline of a glyph (em units, y up) to `path`; false
    /// when it cannot be read.
    pub fn outline(s: *const Source, key: u32, path: *geom.Path) Error!bool {
        switch (s.prog.*) {
            .truetype => |*t| t.glyphPath(key, path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false,
            .opentype => |*o| o.cff.glyphPath(key, path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false,
            .cff => |*c| c.glyphPath(key, path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false,
            .type1 => |*t| {
                if (key >= s.names.len) return false;
                _ = t.glyphPath(s.names[key], path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
            },
            .none => return false,
        }
        return true;
    }

    /// The CID a reused CID-keyed CFF program draws a glyph by.
    pub fn cid(s: *const Source, key: u32) u32 {
        return switch (s.prog.*) {
            .cff => |*c| if (c.is_cid and key < c.charset.len) c.charset[key] else key,
            else => key,
        };
    }

    /// Pair kerning between two glyphs, em (negative: closer).
    pub fn kerning(s: *const Source, left: u32, right: u32) f64 {
        const k = s.kern orelse return 0;
        return k.get(left, right);
    }
};

fn ttLookup(t: *const truetype.Font, cp: u21) ?u32 {
    if (t.cmapLookup(3, 10, cp)) |g| return g;
    if (cp <= 0xFFFF) {
        if (t.cmapLookup(3, 1, cp)) |g| return g;
    }
    for (t.cmaps()) |id| if (id.platform == 0) {
        if (t.cmapLookup(0, id.encoding, cp)) |g| return g;
    };
    return null;
}

/// A TrueType 'kern' table (format 0 subtables, horizontal kerning).
pub const Kern = struct {
    /// Sorted (left << 16 | right, value) pairs, in font units.
    pairs: []const u8,
    count: usize,
    scale: f64,

    fn parse(t: *const truetype.Font) ?Kern {
        const k = t.table("kern") orelse return null;
        if (k.len < 4) return null;
        const scale = 1.0 / @as(f64, @floatFromInt(t.units_per_em));
        const version = be16(k, 0);
        var off: usize = 0;
        var n: usize = 0;
        var apple = false;
        if (version == 0) {
            n = be16(k, 2);
            off = 4;
        } else if (version == 1 and be16(k, 2) == 0 and k.len >= 8) {
            apple = true;
            n = be32(k, 4);
            off = 8;
        } else return null;
        var i: usize = 0;
        while (i < @min(n, 16)) : (i += 1) {
            if (off + 6 > k.len) return null;
            var len: usize = undefined;
            var format: u16 = undefined;
            var horizontal = true;
            var hdr: usize = undefined;
            if (apple) {
                if (off + 8 > k.len) return null;
                len = be32(k, off);
                const cov = be16(k, off + 4);
                format = cov & 0xFF;
                horizontal = (cov & 0x8000) == 0 and (cov & 0x4000) == 0;
                hdr = 8;
            } else {
                len = be16(k, off + 2);
                const cov = be16(k, off + 4);
                format = cov >> 8;
                horizontal = (cov & 1) != 0 and (cov & 2) == 0 and (cov & 4) == 0;
                hdr = 6;
            }
            if (format == 0 and horizontal and off + hdr + 8 <= k.len) {
                const np: usize = be16(k, off + hdr);
                const start = off + hdr + 8;
                const avail = (k.len - start) / 6;
                return .{ .pairs = k[start..], .count = @min(np, avail), .scale = scale };
            }
            if (len < hdr) return null;
            off += len;
        }
        return null;
    }

    fn get(k: Kern, left: u32, right: u32) f64 {
        if (left > 0xFFFF or right > 0xFFFF) return 0;
        const want = (left << 16) | right;
        var lo: usize = 0;
        var hi: usize = k.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const key = be32(k.pairs, mid * 6);
            if (key == want) {
                const v: i16 = @bitCast(be16(k.pairs, mid * 6 + 4));
                return @as(f64, @floatFromInt(v)) * k.scale;
            }
            if (key < want) lo = mid + 1 else hi = mid;
        }
        return 0;
    }
};

fn be16(d: []const u8, off: usize) u16 {
    if (off + 2 > d.len) return 0;
    return std.mem.readInt(u16, d[off..][0..2], .big);
}

fn be32(d: []const u8, off: usize) u32 {
    if (off + 4 > d.len) return 0;
    return std.mem.readInt(u32, d[off..][0..4], .big);
}

fn bei16(d: []const u8, off: usize) i16 {
    return @bitCast(be16(d, off));
}

/// The glyph a face draws a character with.
pub const Glyph = struct {
    /// null: no font program (Standard 14 metrics only); `key` is then
    /// the WinAnsi (or symbol font) code.
    src: ?*Source = null,
    key: u32 = 0,
    /// Advance width, em.
    adv: f64 = 0,
    /// No font has the character: the missing-glyph box is drawn.
    missing: bool = false,
};

pub const Face = struct {
    book: *Book,
    typeface: []const u8,
    bold: bool,
    italic: bool,
    class: Class,
    /// Its Standard 14 equivalent.
    std: *const std14.Metrics,
    /// The fonts tried for a character, in order; empty without fonts.
    chain: []const *Source,
    cache: std.AutoHashMapUnmanaged(u21, Glyph) = .empty,
    /// Once the cache is full: the characters no font has, by a bit each.
    missing: ?std.DynamicBitSetUnmanaged = null,

    /// The font the face's metrics come from.
    pub fn primary(f: *const Face) ?*Source {
        return if (f.chain.len > 0) f.chain[0] else null;
    }

    pub fn ascent(f: *const Face) f64 {
        if (f.primary()) |p| return p.ascent;
        return @as(f64, @floatFromInt(f.std.ascent)) / 1000;
    }

    pub fn descent(f: *const Face) f64 {
        if (f.primary()) |p| return p.descent;
        return @as(f64, @floatFromInt(@abs(f.std.descent))) / 1000;
    }

    /// Line height and line gap factors (see Source.line_height).
    pub fn lineFactors(f: *const Face) [2]f64 {
        if (f.primary()) |p| return .{ p.line_height, p.line_gap };
        return .{ 1.2, 0.2 };
    }

    /// The glyph for a character.
    pub fn glyph(f: *Face, cp: u21) Glyph {
        if (f.cache.get(cp)) |g| return g;
        if (f.missing) |m| if (cp < code_points and m.isSet(cp)) return f.missingGlyph();
        const g = f.find(cp);
        if (f.cache.count() < max_cached) {
            f.cache.put(f.book.a, cp, g) catch {};
        } else if (g.missing and cp < code_points and f.chain.len > 0) {
            if (f.missing == null) f.missing = std.DynamicBitSetUnmanaged.initEmpty(f.book.a, code_points) catch null;
            if (f.missing) |*m| m.set(cp);
        }
        return g;
    }

    fn find(f: *Face, cp: u21) Glyph {
        if (f.chain.len == 0) return f.std14Glyph(cp);
        for (f.chain) |s| if (s.lookup(cp)) |k| return .{ .src = s, .key = k, .adv = s.advance(k) };
        // No-break space and the like: a plain space.
        if (cp == 0xA0 or cp == 0x2007 or cp == 0x202F) {
            for (f.chain) |s| if (s.lookup(' ')) |k| return .{ .src = s, .key = k, .adv = s.advance(k) };
        }
        if (f.book.otherPdfFont(f.chain, cp)) |g| return g;
        if (f.book.systemGlyph(cp)) |g| return g;
        return f.missingGlyph();
    }

    /// The missing-glyph box of the first font whose outlines can be
    /// copied.
    fn missingGlyph(f: *const Face) Glyph {
        for (f.chain) |s| if (s.reuse == .none) {
            const k = s.notdef();
            var adv = s.advance(k);
            if (adv <= 0) adv = 0.5;
            return .{ .src = s, .key = k, .adv = adv, .missing = true };
        };
        const s = f.chain[0];
        return .{ .src = s, .key = s.notdef(), .adv = 0.5, .missing = true };
    }

    fn std14Glyph(f: *const Face, cp: u21) Glyph {
        const m = f.std;
        const code: u8 = if (m.isSymbolic())
            (if (cp < 0x80) @intCast(cp) else '?')
        else
            std14.unicodeToWinAnsi(cp) orelse std14.fallbackChar(cp) orelse '?';
        return .{ .key = code, .adv = @as(f64, @floatFromInt(m.widths[code])) / 1000 };
    }

    /// Kerning between two glyphs drawn one after the other, em.
    pub fn kerning(_: *const Face, a: Glyph, b: Glyph) f64 {
        const s = a.src orelse return 0;
        if (b.src != s or a.missing or b.missing) return 0;
        return s.kerning(a.key, b.key);
    }
};

/// A font of the PDF, before its program is read.
const Candidate = struct {
    dict: *Dict,
    name: []const u8,
    /// Family name without style words, lower case, for matching.
    family: []const u8,
    bold: bool,
    italic: bool,
    class: Class,
    src: ?*Source = null,
    tried: bool = false,
};

/// The fonts a form's text can use.
pub const Book = struct {
    a: Allocator,
    doc: ?*Document,
    std_fonts: ?*const StdFonts,
    candidates: std.ArrayList(Candidate) = .empty,
    bundled: [14]?*Source = @splat(null),
    bundled_tried: [14]bool = @splat(false),
    faces: std.StringHashMapUnmanaged(*Face) = .empty,
    loader: ?rfont.Loader = null,
    tfonts: ?text.Fonts = null,
    /// Every candidate was read (for the fallback over the PDF's fonts).
    all_loaded: bool = false,
    /// Fonts installed on the system, for characters no other font has
    /// (null: none are looked at).
    system: ?*sysfonts.Cache = null,
    /// System fonts read, by their path (null: unusable).
    system_loaded: std.StringHashMapUnmanaged(?*Source) = .empty,
    /// The font files they are read from, held until deinit.
    system_held: std.ArrayList(*sysfonts.Font) = .empty,
    /// The characters looked up in the system's fonts: the glyphs found,
    /// those none has (a bit each), and how many were looked up
    /// (max_system_lookups).
    system_found: std.AutoHashMapUnmanaged(u21, Glyph) = .empty,
    system_lacks: ?std.DynamicBitSetUnmanaged = null,
    system_asked: usize = 0,

    /// A book of the fonts `doc` embeds (in its AcroForm's /DR and its
    /// pages' resources) and the bundled `std_fonts`. Memory belongs to
    /// `a`, an arena.
    pub fn init(a: Allocator, doc: ?*Document, std_fonts: ?*const StdFonts) Error!*Book {
        const b = try a.create(Book);
        b.* = .{ .a = a, .doc = doc, .std_fonts = std_fonts };
        if (doc) |d| b.collect(d) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
        return b;
    }

    fn collect(b: *Book, doc: *Document) !void {
        var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
        const cat = try doc.catalog();
        if (try doc.getDict(cat, "AcroForm")) |af| if (try doc.getDict(af, "DR")) |dr| if (try doc.getDict(dr, "Font")) |fonts| {
            try b.addFonts(doc, fonts, &seen);
        };
        const pages = doc.pages() catch return;
        for (pages[0..@min(pages.len, 64)]) |ref| {
            const page = (try doc.get(ref)).asDict() orelse continue;
            const res_obj = (try doc.pageAttr(page, "Resources")) orelse continue;
            const res = (try doc.resolveDict(res_obj)) orelse continue;
            if (try doc.getDict(res, "Font")) |fonts| try b.addFonts(doc, fonts, &seen);
        }
    }

    fn addFonts(b: *Book, doc: *Document, fonts: *Dict, seen: *std.AutoHashMapUnmanaged(usize, void)) !void {
        for (fonts.entries.items) |e| {
            if (b.candidates.items.len >= max_pdf_fonts) return;
            const d = (doc.resolveDict(e.value) catch continue) orelse continue;
            const gop = try seen.getOrPut(b.a, @intFromPtr(d));
            if (gop.found_existing) continue;
            if (try candidate(b.a, doc, d)) |c| try b.candidates.append(b.a, c);
        }
    }

    /// The face for a typeface, weight and posture.
    pub fn face(b: *Book, typeface0: []const u8, bold: bool, italic: bool) Error!*Face {
        const typeface = std.mem.trim(u8, stripQuotes(typeface0[0..@min(typeface0.len, 256)]), " \t\r\n");
        const key = try std.fmt.allocPrint(b.a, "{s}|{d}{d}", .{ typeface, @intFromBool(bold), @intFromBool(italic) });
        for (key) |*c| c.* = std.ascii.toLower(c.*);
        if (b.faces.get(key)) |f| return f;
        var chain: std.ArrayList(*Source) = .empty;
        var class = classify(typeface);
        if (b.findPdf(typeface, bold, italic)) |src| {
            try chain.append(b.a, src);
            if (class != .symbol and class != .dingbats) class = src.class;
        }
        const tries = [_]struct { Class, bool, bool }{
            .{ class, bold, italic },
            .{ .sans, bold, italic },
            .{ .serif, bold, italic },
            .{ .sans, false, false },
            .{ .serif, false, false },
            .{ .fixed, false, false },
            .{ .symbol, false, false },
            .{ .dingbats, false, false },
        };
        for (tries) |t| if (b.bundledFor(t[0], t[1], t[2])) |s| {
            if (std.mem.indexOfScalar(*Source, chain.items, s) == null) try chain.append(b.a, s);
        };
        const f = try b.a.create(Face);
        f.* = .{
            .book = b,
            .typeface = try b.a.dupe(u8, typeface),
            .bold = bold,
            .italic = italic,
            .class = class,
            .std = std14For(class, bold, italic),
            .chain = chain.items,
        };
        try b.faces.put(b.a, key, f);
        return f;
    }

    /// A font of the PDF with the typeface's family and style.
    fn findPdf(b: *Book, typeface: []const u8, bold: bool, italic: bool) ?*Source {
        if (b.candidates.items.len == 0) return null;
        var buf: [256]u8 = undefined;
        const want = familyKey(&buf, typeface);
        if (want.len == 0) return null;
        // Exact family names first, then families that start with the
        // name, then the same without "MT"/"PSMT" (ArialMT).
        var buf2: [256]u8 = undefined;
        const want_mt = stripMt(&buf2, want);
        for ([_]u8{ 0, 1, 2 }) |pass| {
            var best: ?*Candidate = null;
            for (b.candidates.items) |*c| {
                const ok = switch (pass) {
                    0 => std.mem.eql(u8, c.family, want),
                    1 => std.mem.startsWith(u8, c.family, want),
                    else => want_mt.len > 0 and (std.mem.eql(u8, c.family, want_mt) or std.mem.startsWith(u8, c.family, want_mt)),
                };
                if (!ok or c.bold != bold or c.italic != italic) continue;
                best = c;
                break;
            }
            if (best) |c| if (b.load(c)) |s| return s;
        }
        return null;
    }

    fn load(b: *Book, c: *Candidate) ?*Source {
        if (c.tried) return c.src;
        c.tried = true;
        c.src = b.loadPdf(c) catch null;
        return c.src;
    }

    /// Look in the system's fonts (sysfonts.zig) for characters no font
    /// of the PDF and no bundled font has; call deinit when the text is
    /// drawn and its fonts embedded.
    pub fn useSystemFonts(b: *Book, cache: ?*sysfonts.Cache) void {
        b.system = cache;
    }

    /// Give back the system fonts read (the memory is the arena's).
    pub fn deinit(b: *Book) void {
        if (b.system) |c| for (b.system_held.items) |f| c.release(f);
        b.system_held.clearRetainingCapacity();
    }

    /// System font files read to draw with, at most.
    const max_system_fonts = 8;
    /// Characters looked up in the system's fonts, at most, for one
    /// drawing: each lookup may read the cmap of every font installed
    /// (thousands), so a form with tens of thousands of characters no
    /// other font has would take minutes. The rest are drawn as the
    /// missing-glyph box. A text in a script no PDF font covers uses a
    /// few thousand.
    pub const max_system_lookups = 8192;

    /// A character from the first system font (in path order) that has
    /// it; each character looked up once.
    fn systemGlyph(b: *Book, cp: u21) ?Glyph {
        const cache = b.system orelse return null;
        if (cp < 0x20 or (cp >= 0x7F and cp < 0xA0) or cp >= code_points) return null;
        if (b.system_found.get(cp)) |g| return g;
        if (b.system_lacks == null) b.system_lacks = std.DynamicBitSetUnmanaged.initEmpty(b.a, code_points) catch return null;
        const lacks = &b.system_lacks.?;
        if (lacks.isSet(cp) or b.system_asked >= max_system_lookups) return null;
        b.system_asked += 1;
        var after: ?[]const u8 = null;
        while (cache.find(b.a, cp, after) catch null) |p| : (after = p) {
            const s = b.systemSource(cache, p) orelse continue;
            if (s.lookup(cp)) |k| {
                const g: Glyph = .{ .src = s, .key = k, .adv = s.advance(k) };
                b.system_found.put(b.a, cp, g) catch {};
                return g;
            }
        }
        lacks.set(cp);
        return null;
    }

    fn systemSource(b: *Book, cache: *sysfonts.Cache, path: []const u8) ?*Source {
        if (b.system_loaded.get(path)) |s| return s;
        if (b.system_loaded.count() >= max_system_fonts) return null;
        b.system_held.ensureUnusedCapacity(b.a, 1) catch return null;
        const s: ?*Source = if (cache.acquire(path)) |f| blk: {
            b.system_held.appendAssumeCapacity(f);
            break :blk loadSystem(b.a, f.bytes, path) catch null;
        } else null;
        b.system_loaded.put(b.a, path, s) catch return null;
        return s;
    }

    /// A character none of `chain` has, from another font of the PDF.
    fn otherPdfFont(b: *Book, chain: []const *Source, cp: u21) ?Glyph {
        for (b.candidates.items) |*c| {
            const s = b.load(c) orelse continue;
            if (std.mem.indexOfScalar(*Source, chain, s) != null) continue;
            if (s.lookup(cp)) |k| return .{ .src = s, .key = k, .adv = s.advance(k) };
        }
        return null;
    }

    fn loaderFor(b: *Book) ?*rfont.Loader {
        const doc = b.doc orelse return null;
        if (b.loader == null) {
            b.loader = .{ .doc = doc, .arena = b.a, .std_fonts = null, .warn = .{ .ctx = b, .warnFn = ignoreWarning } };
        }
        return &b.loader.?;
    }

    fn ignoreWarning(_: *anyopaque, _: []const u8) void {}

    /// Read a font of the PDF: its program, its glyphs by character and
    /// its metrics.
    fn loadPdf(b: *Book, c: *Candidate) !?*Source {
        const doc = b.doc orelse return null;
        const loader = b.loaderFor() orelse return null;
        const rf = try loader.load(c.dict);
        if (rf.prog.* == .none or rf.kind == .type3) return null;
        const s = try b.a.create(Source);
        s.* = .{ .a = b.a, .bundled = false, .name = c.name, .bold = c.bold, .italic = c.italic, .class = c.class, .prog = rf.prog, .dict = c.dict };
        s.descriptor = try descriptorOf(doc, c.dict);
        s.by_code = c.class == .symbol or c.class == .dingbats or rf.symbolic;
        switch (rf.prog.*) {
            .truetype => |*t| {
                s.reuse = .truetype;
                ttMetrics(s, t);
            },
            .cff => |*cf| {
                s.reuse = if (cf.is_cid and rf.kind == .type0) .cid_cff else .none;
                if (!cf.is_cid) try cffNames(s, cf);
            },
            .opentype => |*o| {
                ttMetrics(s, &o.sfnt);
                if (!o.cff.is_cid) try cffNames(s, &o.cff);
            },
            .type1 => |*t| try type1Names(s, t),
            .none => return null,
        }
        // Characters through the PDF's own codes (its ToUnicode or encoding).
        if (b.tfonts == null) b.tfonts = text.Fonts.init(doc, b.a);
        if (b.tfonts.?.get(c.dict)) |tf| {
            var rev: std.AutoHashMapUnmanaged(u21, text.Font.CodeLen) = .empty;
            try tf.unicodeCodes(b.a, &rev, 1 << 16);
            var it = rev.iterator();
            while (it.next()) |e| {
                const code: rfont.Code = .{ .code = e.value_ptr.code, .len = e.value_ptr.len };
                if (!rf.hasGlyph(code)) continue;
                const key: u32 = switch (rf.prog.*) {
                    .type1 => blk: {
                        const n = rf.names[@as(u8, @truncate(code.code))] orelse (if (rf.prog.type1.encoding[@as(u8, @truncate(code.code))]) |nn| nn else continue);
                        break :blk s.nameKey(n) orelse continue;
                    },
                    else => rf.glyphIndex(code) orelse continue,
                };
                const gop = try s.map.getOrPut(b.a, e.key_ptr.*);
                if (!gop.found_existing) gop.value_ptr.* = key;
            }
        }
        // Metrics from the descriptor.
        if (s.descriptor) |fd| {
            const asc = (try doc.getNumber(fd, "Ascent")) orelse 0;
            const dsc = (try doc.getNumber(fd, "Descent")) orelse 0;
            if (asc > 100 and asc < 2000) s.ascent = asc / 1000;
            if (dsc < 0 and dsc > -1000) s.descent = -dsc / 1000;
            if (try doc.getNumber(fd, "CapHeight")) |ch| if (ch > 100 and ch < 2000) {
                s.cap_height = ch / 1000;
            };
            if (try doc.getNumber(fd, "ItalicAngle")) |ia| if (std.math.isFinite(ia)) {
                s.italic_angle = std.math.clamp(ia, -60, 60);
            };
            if (try doc.getRect(fd, "FontBBox")) |bb| {
                var ok = true;
                for (bb) |v| if (!std.math.isFinite(v) or @abs(v) > 10_000) {
                    ok = false;
                };
                if (ok) s.bbox = .{ bb[0] / 1000, bb[1] / 1000, bb[2] / 1000, bb[3] / 1000 };
            }
        }
        return s;
    }

    /// The bundled font of a class and style (null without bundled fonts).
    pub fn bundledFor(b: *Book, class: Class, bold: bool, italic: bool) ?*Source {
        const sf = b.std_fonts orelse return null;
        const style: usize = @as(usize, @intFromBool(bold)) + 2 * @as(usize, @intFromBool(italic));
        const slot: usize, const bytes: []const u8 = switch (class) {
            .serif => .{ style, sf.serif[style] },
            .fixed => .{ 4 + style, sf.fixed[style] },
            .sans => .{ 8 + style, sf.sans[style] },
            .symbol => .{ 12, sf.symbol },
            .dingbats => .{ 13, sf.dingbats },
        };
        if (b.bundled[slot]) |s| return s;
        if (b.bundled_tried[slot] or bytes.len == 0) return null;
        b.bundled_tried[slot] = true;
        b.bundled[slot] = b.loadBundled(class, bold, italic, bytes) catch null;
        return b.bundled[slot];
    }

    fn loadBundled(b: *Book, class: Class, bold: bool, italic: bool, bytes: []const u8) !?*Source {
        const prog = try b.a.create(Program);
        if (bytes.len >= 4 and (std.mem.eql(u8, bytes[0..4], "\x00\x01\x00\x00") or std.mem.eql(u8, bytes[0..4], "true"))) {
            prog.* = .{ .truetype = try truetype.Font.parse(b.a, bytes) };
        } else {
            prog.* = .{ .cff = try cff.Font.parse(b.a, bytes) };
        }
        const m = std14For(class, bold, italic);
        const families = [_][]const u8{ "LiberationSans", "FoxitSerif", "FoxitFixed", "FoxitSymbol", "FoxitDingbats" };
        const fam = switch (class) {
            .sans => families[0],
            .serif => families[1],
            .fixed => families[2],
            .symbol => families[3],
            .dingbats => families[4],
        };
        const styles = [_][]const u8{ "", "-Bold", "-Italic", "-BoldItalic" };
        const style = styles[@as(usize, @intFromBool(bold)) + 2 * @as(usize, @intFromBool(italic))];
        const s = try b.a.create(Source);
        s.* = .{
            .a = b.a,
            .bundled = true,
            .name = try std.fmt.allocPrint(b.a, "{s}{s}", .{ fam, style }),
            .bold = bold,
            .italic = italic,
            .class = class,
            .prog = prog,
            .std = m,
            .by_code = class == .symbol or class == .dingbats,
            .ascent = @as(f64, @floatFromInt(m.ascent)) / 1000,
            .descent = @as(f64, @floatFromInt(@abs(m.descent))) / 1000,
            .cap_height = @as(f64, @floatFromInt(m.cap_height)) / 1000,
            .italic_angle = if (italic) -12 else 0,
            .bbox = .{
                @as(f64, @floatFromInt(m.bbox[0])) / 1000, @as(f64, @floatFromInt(m.bbox[1])) / 1000,
                @as(f64, @floatFromInt(m.bbox[2])) / 1000, @as(f64, @floatFromInt(m.bbox[3])) / 1000,
            },
        };
        switch (prog.*) {
            .truetype => |*t| {
                s.kern = Kern.parse(t);
                ttDecorations(s, t);
            },
            .cff => |*cf| try cffNames(s, cf),
            else => {},
        }
        if (class == .dingbats) try dingbatsMap(s);
        return s;
    }
};

/// A system font file as a source: a TrueType program, or OpenType with
/// CFF outlines (the first font of a collection), embedded as a subset.
fn loadSystem(a: Allocator, bytes: []const u8, path: []const u8) !?*Source {
    const t = try truetype.Font.parse(a, bytes);
    const prog = try a.create(Program);
    if (t.hasGlyf()) {
        prog.* = .{ .truetype = t };
    } else if (t.table("CFF ")) |c| {
        prog.* = .{ .opentype = .{ .sfnt = t, .cff = try cff.Font.parse(a, c) } };
    } else return null;
    const sf = switch (prog.*) {
        .truetype => |*x| x,
        .opentype => |*o| &o.sfnt,
        else => unreachable,
    };
    const s = try a.create(Source);
    s.* = .{ .a = a, .bundled = false, .name = try postScriptName(a, sf, path), .prog = prog };
    const upem: f64 = @floatFromInt(sf.units_per_em);
    if (sf.table("hhea")) |h| if (h.len >= 8) {
        const asc: f64 = @floatFromInt(bei16(h, 4));
        const dsc: f64 = @floatFromInt(bei16(h, 6));
        if (asc > 0 and asc < 2 * upem) s.ascent = asc / upem;
        if (dsc < 0 and -dsc < 2 * upem) s.descent = -dsc / upem;
    };
    ttDecorations(s, sf);
    return s;
}

/// The font's PostScript name (name ID 6), else its file's name; only
/// letters, digits, '-' and '_' (it becomes the PDF font's BaseFont).
fn postScriptName(a: Allocator, t: *const truetype.Font, path: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (t.table("name")) |n| if (n.len >= 6) {
        const count = be16(n, 2);
        const strings: usize = be16(n, 4);
        for (0..count) |k| {
            const r = 6 + 12 * k;
            if (r + 12 > n.len) break;
            if (be16(n, r + 6) != 6) continue;
            const platform = be16(n, r);
            const len: usize = be16(n, r + 8);
            const off = strings + be16(n, r + 10);
            if (off + len > n.len) continue;
            const raw = n[off .. off + len];
            out.clearRetainingCapacity();
            if (platform == 1) {
                for (raw) |ch| try out.append(a, ch);
            } else if (platform == 3 or platform == 0) {
                var j: usize = 0;
                while (j + 1 < raw.len) : (j += 2) if (raw[j] == 0) try out.append(a, raw[j + 1]);
            } else continue;
            if (out.items.len > 0) break;
        }
    };
    if (out.items.len == 0) try out.appendSlice(a, std.fs.path.stem(path));
    var clean: std.ArrayList(u8) = .empty;
    for (out.items) |ch| if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_') try clean.append(a, ch);
    if (clean.items.len == 0) try clean.appendSlice(a, "SystemFont");
    return clean.items[0..@min(clean.items.len, 63)];
}

fn stripQuotes(s: []const u8) []const u8 {
    if (s.len >= 2 and (s[0] == '\'' or s[0] == '"') and s[s.len - 1] == s[0]) return s[1 .. s.len - 1];
    return s;
}

/// A family name for matching: lower case, without spaces, punctuation
/// and style words (as XFA viewers compare them: "Myriad Pro" and
/// "MyriadPro-Bold" are one family).
pub fn familyKey(buf: []u8, name: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    const words = [_][]const u8{ "bolditalic", "boldoblique", "semibold", "demibold", "bold", "italic", "oblique", "regular", "roman", "medium", "book", "black", "heavy", "light", "condensed" };
    outer: while (i < name.len and n < buf.len) {
        const ch = name[i];
        if (ch == ' ' or ch == '-' or ch == '_' or ch == ',' or ch == '\'' or ch == '"') {
            i += 1;
            continue;
        }
        // Style words, not at the start.
        if (n > 0) for (words) |w| {
            if (i + w.len <= name.len and std.ascii.eqlIgnoreCase(name[i .. i + w.len], w)) {
                i += w.len;
                continue :outer;
            }
        };
        // "It" (MyriadPro-It) at the end of a word.
        if (n > 0 and i + 2 <= name.len and std.ascii.eqlIgnoreCase(name[i .. i + 2], "it") and (i + 2 == name.len or !std.ascii.isLower(name[i + 2])) and std.ascii.isUpper(name[i])) {
            i += 2;
            continue;
        }
        buf[n] = std.ascii.toLower(ch);
        n += 1;
        i += 1;
    }
    return buf[0..n];
}

fn stripMt(buf: []u8, key: []const u8) []const u8 {
    var k = key;
    if (std.mem.endsWith(u8, k, "psmt")) k = k[0 .. k.len - 4] else if (std.mem.endsWith(u8, k, "mt")) k = k[0 .. k.len - 2] else return "";
    const n = @min(k.len, buf.len);
    @memcpy(buf[0..n], k[0..n]);
    return buf[0..n];
}

fn descriptorOf(doc: *Document, d: *Dict) !?*Dict {
    if (try doc.getDict(d, "FontDescriptor")) |fd| return fd;
    if (try doc.getArray(d, "DescendantFonts")) |arr| if (arr.items.len > 0) {
        if (try doc.resolveDict(arr.items[0])) |cf| return doc.getDict(cf, "FontDescriptor");
    };
    return null;
}

/// A font of the PDF worth a look: embedded, not Type 3.
fn candidate(a: Allocator, doc: *Document, d: *Dict) !?Candidate {
    const subtype = (try doc.getName(d, "Subtype")) orelse return null;
    if (std.mem.eql(u8, subtype, "Type3")) return null;
    const fd = (try descriptorOf(doc, d)) orelse return null;
    if (!fd.contains("FontFile") and !fd.contains("FontFile2") and !fd.contains("FontFile3")) return null;
    const base = std14.stripSubset((try doc.getName(d, "BaseFont")) orelse (try doc.getName(fd, "FontName")) orelse return null);
    const family_src = (try doc.getString(fd, "FontFamily")) orelse base;
    var buf: [256]u8 = undefined;
    const family = try a.dupe(u8, familyKey(&buf, family_src[0..@min(family_src.len, 200)]));
    const flags = (try doc.getInt(fd, "Flags")) orelse 0;
    const weight = (try doc.getNumber(fd, "FontWeight")) orelse 0;
    const angle = (try doc.getNumber(fd, "ItalicAngle")) orelse 0;
    var bold = weight >= 600 or (flags & (1 << 18)) != 0;
    var italic = angle != 0 or (flags & (1 << 6)) != 0;
    if (weight == 0) bold = bold or lowerContains(base, "bold") or lowerContains(base, "black") or lowerContains(base, "heavy");
    italic = italic or lowerContains(base, "italic") or lowerContains(base, "oblique") or std.mem.endsWith(u8, base, "It") or std.mem.endsWith(u8, base, "-It");
    var class = classify(base);
    if (class == .sans and (flags & 2) != 0 and !lowerContains(base, "sans")) class = .serif;
    if ((flags & 1) != 0 and class != .symbol and class != .dingbats) class = .fixed;
    return .{ .dict = d, .name = try a.dupe(u8, base), .family = family, .bold = bold, .italic = italic, .class = class };
}

/// Metrics of a TrueType or OpenType program: line height and gap
/// (hhea), ascent and descent, decorations.
fn ttMetrics(s: *Source, t: *const truetype.Font) void {
    const upem: f64 = @floatFromInt(t.units_per_em);
    if (t.table("hhea")) |h| if (h.len >= 10) {
        const asc: f64 = @floatFromInt(bei16(h, 4));
        const dsc: f64 = @floatFromInt(bei16(h, 6));
        const gap: f64 = @floatFromInt(bei16(h, 8));
        if (asc > 0 and dsc <= 0) {
            s.ascent = asc / upem;
            s.descent = -dsc / upem;
            s.line_height = std.math.clamp((asc - dsc + @max(gap, 0)) / upem, 0.5, 4);
            s.line_gap = std.math.clamp(@max(gap, 0) / upem, 0, 2);
        }
    };
    if (t.table("head")) |h| if (h.len >= 44) {
        s.bbox = .{
            @as(f64, @floatFromInt(bei16(h, 36))) / upem, @as(f64, @floatFromInt(bei16(h, 38))) / upem,
            @as(f64, @floatFromInt(bei16(h, 40))) / upem, @as(f64, @floatFromInt(bei16(h, 42))) / upem,
        };
    };
    s.kern = Kern.parse(t);
    ttDecorations(s, t);
}

fn ttDecorations(s: *Source, t: *const truetype.Font) void {
    const upem: f64 = @floatFromInt(t.units_per_em);
    if (t.table("post")) |p| if (p.len >= 12) {
        const pos: f64 = @floatFromInt(bei16(p, 8));
        const th: f64 = @floatFromInt(bei16(p, 10));
        if (th > 0 and @abs(pos) < upem) {
            s.underline_pos = pos / upem;
            s.underline_thickness = th / upem;
        }
    };
    if (t.table("OS/2")) |o| if (o.len >= 30) {
        const size: f64 = @floatFromInt(bei16(o, 26));
        const pos: f64 = @floatFromInt(bei16(o, 28));
        if (size > 0 and pos > 0 and pos < upem) {
            s.strike_pos = pos / upem;
            s.strike_thickness = size / upem;
        }
    };
}

/// Characters of a name-keyed CFF program, through its glyph names.
fn cffNames(s: *Source, cf: *const cff.Font) Error!void {
    var buf: [64]u8 = undefined;
    for (0..@min(cf.num_glyphs, max_names)) |gid| {
        const name = cf.glyphName(@intCast(gid)) orelse continue;
        const u = encodings.glyphToUtf8(&buf, name) orelse continue;
        if ((std.unicode.utf8ByteSequenceLength(u[0]) catch continue) != u.len) continue;
        const cp = std.unicode.utf8Decode(u) catch continue;
        const gop = try s.map.getOrPut(s.a, cp);
        if (!gop.found_existing) gop.value_ptr.* = @intCast(gid);
    }
}

/// Characters of a Type 1 program, through its glyph names (keys are
/// indexes into its sorted names).
fn type1Names(s: *Source, t: *const type1.Font) Error!void {
    var names: std.ArrayList([]const u8) = .empty;
    var it = t.glyphs.keyIterator();
    while (it.next()) |k| {
        if (names.items.len >= max_names) break;
        try names.append(s.a, k.*);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    // .notdef first, so that it is key 0 like the other programs'.
    for (names.items, 0..) |n, i| if (std.mem.eql(u8, n, ".notdef")) {
        std.mem.swap([]const u8, &names.items[0], &names.items[i]);
        break;
    };
    s.names = names.items;
    var buf: [64]u8 = undefined;
    for (names.items, 0..) |name, i| {
        const u = encodings.glyphToUtf8(&buf, name) orelse continue;
        if ((std.unicode.utf8ByteSequenceLength(u[0]) catch continue) != u.len) continue;
        const cp = std.unicode.utf8Decode(u) catch continue;
        const gop = try s.map.getOrPut(s.a, cp);
        if (!gop.found_existing) gop.value_ptr.* = @intCast(i);
    }
}

/// The Unicode character of a ZapfDingbats code (Adobe's ITC Zapf
/// Dingbats glyph list).
pub fn dingbatsUnicode(code: u8) ?u21 {
    return switch (code) {
        0x20 => 0x20,
        0x25 => 0x260E,
        0x2A => 0x261B,
        0x2B => 0x261E,
        0x48 => 0x2605,
        0x6C => 0x25CF,
        0x6E => 0x25A0,
        0x73 => 0x25B2,
        0x74 => 0x25BC,
        0x75 => 0x25C6,
        0x77 => 0x25D7,
        0x21...0x24, 0x26...0x29, 0x2C...0x47, 0x49...0x6B, 0x6D, 0x6F...0x72, 0x76, 0x78...0x7E => 0x2700 + @as(u21, code - 0x20),
        0x80...0x8D => 0x2768 + @as(u21, code - 0x80),
        0xA8 => 0x2663,
        0xA9 => 0x2666,
        0xAA => 0x2665,
        0xAB => 0x2660,
        0xAC...0xB5 => 0x2460 + @as(u21, code - 0xAC),
        0xD5 => 0x2192,
        0xD6 => 0x2194,
        0xD7 => 0x2195,
        0xA1...0xA7, 0xB6...0xD4, 0xD8...0xEF, 0xF1...0xFE => 0x2761 + @as(u21, code - 0xA1),
        else => null,
    };
}

fn dingbatsMap(s: *Source) Error!void {
    for (0..256) |c| {
        const code: u8 = @intCast(c);
        const cp = dingbatsUnicode(code) orelse continue;
        const key = s.codeGlyph(code) orelse blk: {
            const n = encnames.zapf_dingbats[code] orelse continue;
            break :blk switch (s.prog.*) {
                .cff => |*cf| cf.gidForName(n) orelse continue,
                else => continue,
            };
        };
        try s.map.put(s.a, cp, key);
    }
}

// Tests

const testing = std.testing;

/// The bundled fonts, read from the source tree (tests).
pub fn testFonts(a: Allocator) !*StdFonts {
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "src/server/assets/pdfjs/standard_fonts", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    const sf = try a.create(StdFonts);
    const read = struct {
        fn f(d: std.Io.Dir, al: Allocator, name: []const u8) ![]const u8 {
            return d.readFileAlloc(testing.io, name, al, .unlimited);
        }
    }.f;
    const styles = [_][]const u8{ "", "Bold", "Italic", "BoldItalic" };
    for (0..4) |i| {
        sf.serif[i] = try read(dir, a, try std.fmt.allocPrint(a, "FoxitSerif{s}.pfb", .{styles[i]}));
        sf.fixed[i] = try read(dir, a, try std.fmt.allocPrint(a, "FoxitFixed{s}.pfb", .{styles[i]}));
        sf.sans[i] = try read(dir, a, try std.fmt.allocPrint(a, "LiberationSans-{s}.ttf", .{if (i == 0) "Regular" else styles[i]}));
    }
    sf.symbol = try read(dir, a, "FoxitSymbol.pfb");
    sf.dingbats = try read(dir, a, "FoxitDingbats.pfb");
    return sf;
}

test "typefaces map to their kind of design" {
    try testing.expectEqual(Class.sans, classify("Arial"));
    try testing.expectEqual(Class.sans, classify("Myriad Pro"));
    try testing.expectEqual(Class.serif, classify("Times New Roman"));
    try testing.expectEqual(Class.fixed, classify("Courier New"));
    try testing.expectEqual(Class.sans, classify("Microsoft Sans Serif"));
    try testing.expectEqual(Class.dingbats, classify("ZapfDingbats"));
    try testing.expectEqual(Class.symbol, classify("Symbol"));
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("myriadpro", familyKey(&buf, "Myriad Pro"));
    try testing.expectEqualStrings("myriadpro", familyKey(&buf, "MyriadPro-BoldIt"));
    try testing.expectEqualStrings("arialmt", familyKey(&buf, "Arial-BoldMT"));
    try testing.expectEqualStrings("timesnew", familyKey(&buf, "Times New Roman"));
}

test "bundled faces: glyphs, fallbacks and the missing-glyph box" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sf = try testFonts(a);
    const book = try Book.init(a, null, sf);
    const helv = try book.face("Helvetica", false, false);
    const g = helv.glyph('a');
    try testing.expect(g.src != null and !g.missing);
    try testing.expectApproxEqAbs(@as(f64, 0.556), g.adv, 0.001);
    try testing.expectEqualStrings("LiberationSans", helv.primary().?.name);
    // Greek and Cyrillic come from Liberation Sans, even for a serif face.
    const times = try book.face("Times New Roman", true, false);
    try testing.expectEqualStrings("FoxitSerif-Bold", times.primary().?.name);
    const alpha = times.glyph(0x3B1);
    try testing.expect(!alpha.missing);
    try testing.expectEqualStrings("LiberationSans-Bold", alpha.src.?.name);
    // Dingbats: the check mark.
    const tick = helv.glyph(0x2714);
    try testing.expect(!tick.missing);
    try testing.expectEqualStrings("FoxitDingbats", tick.src.?.name);
    // In the Symbol font, "a" is alpha, and shows it.
    const sym = try book.face("Symbol", false, false);
    const sym_a = sym.glyph('a');
    try testing.expectEqualStrings("FoxitSymbol", sym_a.src.?.name);
    try testing.expectEqual(@as(u21, 0x03B1), sym_a.src.?.shownChar(sym_a.key, 'a'));
    try testing.expectEqual(@as(u21, 0x2211), sym_a.src.?.shownChar(sym.glyph(0xE5).key, 0xE5));
    try testing.expectEqual(@as(u21, 0x2714), tick.src.?.shownChar(tick.key, '4'));
    // No bundled font has Chinese.
    const han = helv.glyph(0x4E2D);
    try testing.expect(han.missing);
    // Kerning from Liberation Sans' kern table: "AV" closer.
    const av = helv.kerning(helv.glyph('A'), helv.glyph('V'));
    try testing.expect(av < -0.03);
}

test "without fonts a face uses the Standard 14 metrics" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const book = try Book.init(arena.allocator(), null, null);
    const f = try book.face("Arial", true, false);
    try testing.expect(f.std == &std14.helvetica_bold);
    const g = f.glyph(0x20AC);
    try testing.expect(g.src == null);
    try testing.expectEqual(@as(u32, 0x80), g.key);
}

test "dingbats codes" {
    try testing.expectEqual(@as(?u21, 0x2701), dingbatsUnicode(0x21));
    try testing.expectEqual(@as(?u21, 0x2714), dingbatsUnicode(0x34));
    try testing.expectEqual(@as(?u21, 0x2605), dingbatsUnicode(0x48));
    try testing.expectEqual(@as(?u21, 0x2460), dingbatsUnicode(0xAC));
    try testing.expectEqual(@as(?u21, 0x2776), dingbatsUnicode(0xB6));
    try testing.expectEqual(@as(?u21, 0x27BE), dingbatsUnicode(0xFE));
    try testing.expectEqual(@as(?u21, null), dingbatsUnicode(0xF0));
}

test "characters no font has come from the system's fonts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const sf = try testFonts(a);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const font = try std.Io.Dir.cwd().readFileAlloc(io, "tests/fixtures/cjk/NotoSansJP-subset.ttf", a, .limited(1 << 20));
    try tmp.dir.writeFile(io, .{ .sub_path = "NotoSansJP-subset.ttf", .data = font });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);

    // Without system fonts: the missing-glyph box.
    const plain = try Book.init(a, null, sf);
    try testing.expect((try plain.face("Helvetica", false, false)).glyph(0x65E5).missing);
    // With them: the first font that has it, embedded as a subset.
    var cache: sysfonts.Cache = .init(testing.allocator, io, &.{root});
    defer cache.deinit();
    const book = try Book.init(a, null, sf);
    book.useSystemFonts(&cache);
    defer book.deinit();
    const face = try book.face("Helvetica", false, false);
    const g = face.glyph(0x65E5); // 日
    try testing.expect(!g.missing);
    try testing.expect(g.adv > 0.5);
    try testing.expectEqualStrings("CJKTestSubset-Regular", g.src.?.name);
    try testing.expect(g.src.?.reuse == .none);
    // Latin text still comes from the bundled font; what no font has is
    // still the box.
    try testing.expectEqualStrings("LiberationSans", face.glyph('A').src.?.name);
    try testing.expect(face.glyph(0xAC00).missing);
}

test "system fonts: each character looked up once, and so many at most; a full cache still remembers what is missing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const sf = try testFonts(a);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const font = try std.Io.Dir.cwd().readFileAlloc(io, "tests/fixtures/cjk/NotoSansJP-subset.ttf", a, .limited(1 << 20));
    try tmp.dir.writeFile(io, .{ .sub_path = "NotoSansJP-subset.ttf", .data = font });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    var cache: sysfonts.Cache = .init(testing.allocator, io, &.{root});
    defer cache.deinit();
    const book = try Book.init(a, null, sf);
    book.useSystemFonts(&cache);
    defer book.deinit();

    // A character the system's fonts have, then the Hangul syllables
    // (11,172), which no font has: looked up in the system's fonts up to
    // the limit, each once.
    const face = try book.face("Helvetica", false, false);
    try testing.expect(!face.glyph(0x65E5).missing);
    for (0xAC00..0xD7A4) |cp| try testing.expect(face.glyph(@intCast(cp)).missing);
    try testing.expectEqual(Book.max_system_lookups, book.system_asked);
    const other = try book.face("Times", false, false);
    for (0xAC00..0xD7A4) |cp| try testing.expect(other.glyph(@intCast(cp)).missing);
    try testing.expectEqual(Book.max_system_lookups, book.system_asked);
    // What was found is still found, past the limit.
    try testing.expect(!other.glyph(0x65E5).missing);

    // Past the characters a face remembers: those no font has, by a bit.
    const many = try book.face("Courier", false, false);
    for (0x20000..0x20000 + max_cached + 100) |cp| try testing.expect(many.glyph(@intCast(cp)).missing);
    try testing.expectEqual(@as(usize, max_cached), many.cache.count());
    try testing.expect(many.missing.?.isSet(0x20000 + max_cached + 99));
    try testing.expect(many.glyph(0x20000 + max_cached + 99).missing);
    try testing.expect(!many.glyph('A').missing);
}
