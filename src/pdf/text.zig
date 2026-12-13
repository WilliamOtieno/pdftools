//! Text extraction from page content streams.
//!
//! The content stream is interpreted (text state, text/graphics matrices,
//! q/Q, form XObjects) to collect positioned glyphs in page space. Glyphs
//! are mapped to Unicode via ToUnicode CMaps, simple-font encodings
//! (base encoding + /Differences, built-in Type 1 encodings, glyph names),
//! predefined Unicode CMaps, the built-in CID -> Unicode tables of the
//! Adobe CJK collections (cjk.zig), or the cmap of an embedded TrueType
//! font. Layout: glyphs are grouped by writing direction, then into lines
//! by baseline, lines are sorted top to bottom, glyphs left to right, and
//! spaces are inserted at gaps wider than ~0.15 em.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const object = @import("object.zig");
const Object = object.Object;
const Dict = object.Dict;
const Array = object.Array;
const Stream = object.Stream;
const cjk = @import("cjk.zig");
const content = @import("content.zig");
const encodings = @import("encodings.zig");
const lexer = @import("lexer.zig");
const rangemap = @import("rangemap.zig");
const sfnt = @import("sfnt.zig");
const std14 = @import("std14.zig");
const textstr = @import("textstr.zig");

/// Extract one page (zero-based) as UTF-8 text. Caller frees.
pub fn extractPage(doc: *Document, gpa: Allocator, page_index: usize) ![]u8 {
    var ex = Extractor.init(doc, gpa);
    defer ex.deinit();
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try ex.page(page_index, &aw.writer);
    return aw.toOwnedSlice();
}

/// Extract `pages` (zero-based indices; null = all) to `w`, each page
/// followed by a form feed (like pdftotext).
pub fn extract(doc: *Document, gpa: Allocator, pages: ?[]const u32, w: *std.Io.Writer) !void {
    var ex = Extractor.init(doc, gpa);
    defer ex.deinit();
    if (pages) |list| {
        for (list) |p| {
            try ex.page(p, w);
            try w.writeByte(0x0C);
        }
    } else {
        const n = try doc.pageCount();
        for (0..n) |p| {
            try ex.page(p, w);
            try w.writeByte(0x0C);
        }
    }
}

// Geometry

const Matrix = [6]f64;
const identity: Matrix = .{ 1, 0, 0, 1, 0, 0 };

/// m1 × m2: apply m1 first, then m2.
fn mul(m1: Matrix, m2: Matrix) Matrix {
    return .{
        m1[0] * m2[0] + m1[1] * m2[2],
        m1[0] * m2[1] + m1[1] * m2[3],
        m1[2] * m2[0] + m1[3] * m2[2],
        m1[2] * m2[1] + m1[3] * m2[3],
        m1[4] * m2[0] + m1[5] * m2[2] + m2[4],
        m1[4] * m2[1] + m1[5] * m2[3] + m2[5],
    };
}

fn apply(m: Matrix, x: f64, y: f64) [2]f64 {
    return .{ x * m[0] + y * m[2] + m[4], x * m[1] + y * m[3] + m[5] };
}

fn translate(tx: f64, ty: f64) Matrix {
    return .{ 1, 0, 0, 1, tx, ty };
}

fn matrixFrom(doc: *Document, o: ?Object) Matrix {
    const v = o orelse return identity;
    const arr = (doc.resolve(v) catch return identity).asArray() orelse return identity;
    if (arr.items.len < 6) return identity;
    var m: Matrix = undefined;
    for (0..6) |i| m[i] = (doc.resolve(arr.items[i]) catch return identity).asNumber() orelse return identity;
    return m;
}

// CMaps (ToUnicode and CID encodings)

const CodeRange = struct { lo: u32, hi: u32, len: u8 };

const BfRange = struct {
    lo: u32,
    hi: u32,
    len: u8,
    /// UTF-16BE destination of `lo` (last unit incremented per code)...
    base: []const u8 = "",
    /// ...or one UTF-8 string per code (array form).
    list: ?[]const []const u8 = null,
};

const CidRange = struct { lo: u32, hi: u32, len: u8, cid: u32 };

pub const CMap = struct {
    codespace: std.ArrayList(CodeRange) = .empty,
    chars: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    ranges: std.ArrayList(BfRange) = .empty,
    cid_chars: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    cid_ranges: std.ArrayList(CidRange) = .empty,
    /// `ranges` and `cid_ranges` resolved for lookups (see `index`): by
    /// code length and code, by code alone (any length), and by code
    /// length and code. The first range of a code applies.
    range_segs: []const rangemap.Seg = &.{},
    range_any_segs: []const rangemap.Seg = &.{},
    cid_segs: []const rangemap.Seg = &.{},
    wmode: u8 = 0,
    /// Predefined CMap this one builds on (a named encoding, or `usecmap`):
    /// its codespace and CIDs apply where this one has none.
    base: ?*const cjk.CMap = null,
    /// ToUnicode built on an Adobe-*-UCS2 CMap: codes are CIDs of that
    /// collection.
    ucs2: ?cjk.Collection = null,

    fn key(code: u32, len: u8) u64 {
        return (@as(u64, len) << 32) | code;
    }

    /// Resolve the ranges for lookups, after they changed: a scan of
    /// every range for every code took seconds per page with thousands of
    /// ranges.
    fn index(m: *CMap, a: Allocator) Allocator.Error!void {
        const rs = m.ranges.items;
        m.range_segs = try rangemap.build(a, rs.len, rs, struct {
            fn f(r: []const BfRange, i: usize) [2]u64 {
                return .{ key(r[i].lo, r[i].len), key(r[i].hi, r[i].len) };
            }
        }.f, .first);
        m.range_any_segs = try rangemap.build(a, rs.len, rs, struct {
            fn f(r: []const BfRange, i: usize) [2]u64 {
                return .{ r[i].lo, r[i].hi };
            }
        }.f, .first);
        const cs = m.cid_ranges.items;
        m.cid_segs = try rangemap.build(a, cs.len, cs, struct {
            fn f(r: []const CidRange, i: usize) [2]u64 {
                return .{ key(r[i].lo, r[i].len), key(r[i].hi, r[i].len) };
            }
        }.f, .first);
    }

    /// Byte length of the code starting at `bytes[0]` per the codespace ranges.
    fn codeLength(m: *const CMap, bytes: []const u8) ?u8 {
        if (m.codespace.items.len == 0) return if (m.base) |b| b.codeLength(bytes) else null;
        var n: u8 = 1;
        while (n <= 4 and n <= bytes.len) : (n += 1) {
            const c = beCode(bytes[0..n]);
            for (m.codespace.items) |r| {
                if (r.len == n and c >= r.lo and c <= r.hi) return n;
            }
        }
        if (m.base) |b| return b.codeLength(bytes);
        // No match: use the shortest range length that fits.
        var best: u8 = 4;
        for (m.codespace.items) |r| best = @min(best, r.len);
        return @intCast(@min(best, bytes.len));
    }

    /// Unicode (UTF-8) for a code, written to `buf` when computed from a range.
    fn lookup(m: *const CMap, code: u32, len: u8, buf: []u8) ?[]const u8 {
        if (m.chars.get(key(code, len))) |s| return s;
        if (rangemap.find(m.range_segs, key(code, len))) |i| return rangeValue(m.ranges.items[i], code, buf);
        // Lenient: the ToUnicode map may use a different code width.
        for ([_]u8{ 1, 2, 3, 4 }) |l| {
            if (l == len) continue;
            if (m.chars.get(key(code, l))) |s| return s;
        }
        if (rangemap.find(m.range_any_segs, code)) |i| return rangeValue(m.ranges.items[i], code, buf);
        if (m.ucs2) |c| return cjk.cidToUnicode(c, code, buf);
        return null;
    }

    fn rangeValue(r: BfRange, code: u32, buf: []u8) ?[]const u8 {
        const off = code - r.lo;
        if (r.list) |l| return if (off < l.len) l[off] else null;
        if (r.base.len < 2) return null;
        var tmp: [64]u8 = undefined;
        const n = @min(r.base.len, tmp.len);
        @memcpy(tmp[0..n], r.base[0..n]);
        // Increment the last UTF-16 unit (carrying into the previous byte).
        const last = (@as(u32, tmp[n - 2]) << 8 | tmp[n - 1]) +% off;
        tmp[n - 2] = @truncate(last >> 8);
        tmp[n - 1] = @truncate(last);
        return utf16ToUtf8(tmp[0..n], buf);
    }

    fn cid(m: *const CMap, code: u32, len: u8) ?u32 {
        if (m.cid_chars.get(key(code, len))) |c| return c;
        if (rangemap.find(m.cid_segs, key(code, len))) |i| {
            const r = m.cid_ranges.items[i];
            return std.math.add(u32, r.cid, code - r.lo) catch null;
        }
        if (m.base) |b| return b.cid(code, len);
        return null;
    }
};

fn beCode(b: []const u8) u32 {
    var c: u32 = 0;
    for (b) |x| c = (c << 8) | x;
    return c;
}

/// UTF-16BE -> UTF-8 into `buf`; drops NULs, replaces lone surrogates.
fn utf16ToUtf8(src: []const u8, buf: []u8) []const u8 {
    var w: usize = 0;
    var i: usize = 0;
    while (i + 1 < src.len) {
        var cp: u21 = @intCast(@as(u32, src[i]) << 8 | src[i + 1]);
        i += 2;
        if (cp >= 0xD800 and cp <= 0xDBFF and i + 1 < src.len) {
            const lo: u21 = @intCast(@as(u32, src[i]) << 8 | src[i + 1]);
            if (lo >= 0xDC00 and lo <= 0xDFFF) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                i += 2;
            } else cp = 0xFFFD;
        } else if (cp >= 0xD800 and cp <= 0xDFFF) cp = 0xFFFD;
        if (cp == 0 or cp == 0xFEFF) continue;
        if (w + 4 > buf.len) break;
        w += std.unicode.utf8Encode(cp, buf[w..]) catch 0;
    }
    return buf[0..w];
}

fn tokenBytes(t: lexer.Token) ?[]const u8 {
    return switch (t) {
        .hex_string, .string => |s| s,
        else => null,
    };
}

fn tokenInt(t: lexer.Token) ?i64 {
    return switch (t) {
        .integer => |v| v,
        .real => |v| (Object{ .real = @trunc(v) }).asInt(),
        else => null,
    };
}

/// Parse a CMap (ToUnicode or CID encoding) program.
fn parseCMap(a: Allocator, data: []const u8, m: *CMap) !void {
    var lx = lexer.Lexer.init(a, data);
    var prev: lexer.Token = .eof;
    while (true) {
        const t = lx.next() catch break;
        switch (t) {
            .eof => break,
            .keyword => |kw| {
                if (std.mem.eql(u8, kw, "begincodespacerange")) {
                    while (true) {
                        const lo_t = lx.next() catch break;
                        const lo = tokenBytes(lo_t) orelse break;
                        const hi = tokenBytes(lx.next() catch break) orelse break;
                        if (lo.len == 0 or lo.len > 4) continue;
                        try m.codespace.append(a, .{ .lo = beCode(lo), .hi = beCode(hi), .len = @intCast(lo.len) });
                    }
                } else if (std.mem.eql(u8, kw, "beginbfchar")) {
                    while (true) {
                        const src = tokenBytes(lx.next() catch break) orelse break;
                        const dst_t = lx.next() catch break;
                        if (src.len == 0 or src.len > 4) continue;
                        const val = try dstToUtf8(a, dst_t) orelse continue;
                        try m.chars.put(a, CMap.key(beCode(src), @intCast(src.len)), val);
                    }
                } else if (std.mem.eql(u8, kw, "beginbfrange")) {
                    while (true) {
                        const lo = tokenBytes(lx.next() catch break) orelse break;
                        const hi = tokenBytes(lx.next() catch break) orelse break;
                        const dst_t = lx.next() catch break;
                        if (lo.len == 0 or lo.len > 4) continue;
                        var r: BfRange = .{ .lo = beCode(lo), .hi = beCode(hi), .len = @intCast(lo.len) };
                        if (r.hi < r.lo) continue;
                        switch (dst_t) {
                            .hex_string, .string => |s| r.base = s,
                            .array_begin => {
                                var list: std.ArrayList([]const u8) = .empty;
                                while (true) {
                                    const e = lx.next() catch break;
                                    if (e == .array_end or e == .eof) break;
                                    try list.append(a, (try dstToUtf8(a, e)) orelse "");
                                }
                                r.list = list.items;
                            },
                            else => continue,
                        }
                        try m.ranges.append(a, r);
                    }
                } else if (std.mem.eql(u8, kw, "begincidrange")) {
                    while (true) {
                        const lo = tokenBytes(lx.next() catch break) orelse break;
                        const hi = tokenBytes(lx.next() catch break) orelse break;
                        const c = tokenInt(lx.next() catch break) orelse break;
                        if (lo.len == 0 or lo.len > 4) continue;
                        const first = std.math.cast(u32, c) orelse continue;
                        try m.cid_ranges.append(a, .{ .lo = beCode(lo), .hi = beCode(hi), .len = @intCast(lo.len), .cid = first });
                    }
                } else if (std.mem.eql(u8, kw, "begincidchar")) {
                    while (true) {
                        const src = tokenBytes(lx.next() catch break) orelse break;
                        const c = tokenInt(lx.next() catch break) orelse break;
                        if (src.len == 0 or src.len > 4) continue;
                        try m.cid_chars.put(a, CMap.key(beCode(src), @intCast(src.len)), std.math.cast(u32, c) orelse continue);
                    }
                } else if (std.mem.eql(u8, kw, "usecmap")) {
                    if (prev == .name) usePredefined(a, prev.name, m) catch {};
                }
            },
            .integer => |v| if (prev == .name and std.mem.eql(u8, prev.name, "WMode")) {
                m.wmode = @intCast(std.math.clamp(v, 0, 1));
            },
            else => {},
        }
        prev = t;
    }
    try m.index(a);
}

fn dstToUtf8(a: Allocator, t: lexer.Token) !?[]const u8 {
    switch (t) {
        .hex_string, .string => |s| {
            const buf = try a.alloc(u8, s.len * 2 + 4);
            return utf16ToUtf8(s, buf);
        },
        .name => |n| {
            var buf: [32]u8 = undefined;
            const s = encodings.glyphToUtf8(&buf, n) orelse return null;
            return try a.dupe(u8, s);
        },
        else => return null,
    }
}

/// A CMap stream builds on a predefined one: Identity-H/V, the built-in
/// CJK encodings, or (in a ToUnicode stream) an Adobe-*-UCS2 map. Unicode
/// CMaps and unknown names get a two-byte codespace.
fn usePredefined(a: Allocator, name: []const u8, m: *CMap) !void {
    if (std.mem.endsWith(u8, name, "-V")) m.wmode = 1;
    if (cjk.Collection.fromUcs2Name(name)) |c| m.ucs2 = c;
    if (cjk.findCMap(name)) |p| if (!p.unicode()) {
        m.base = p;
        return;
    };
    if (m.codespace.items.len == 0) {
        try m.codespace.append(a, .{ .lo = 0, .hi = 0xFFFF, .len = 2 });
    }
}

// Fonts

/// A font as text extraction sees it: character codes, their Unicode
/// values and their advances.
pub const Font = struct {
    kind: enum { simple, type0, type3 } = .simple,
    to_unicode: ?*CMap = null,
    /// Simple fonts: UTF-8 per code ("" = unknown).
    simple_map: [256][]const u8 = @splat(""),
    /// Type0: encoding CMap (null = Identity).
    encoding: ?*CMap = null,
    /// Type0 with a Unicode predefined CMap (UniXXX-UCS2/UTF16): codes are UTF-16.
    unicode_codes: bool = false,
    /// Type0 whose CIDs belong to an Adobe CJK character collection (from
    /// CIDSystemInfo, the embedded CFF font's ROS, or the encoding CMap):
    /// CIDs the ToUnicode CMap does not map go through the built-in table.
    collection: ?cjk.Collection = null,
    /// Type0 with an embedded TrueType font and no other source of Unicode:
    /// glyph id -> Unicode from the font's own cmap (0 = none), and the
    /// CIDToGIDMap stream (null = Identity).
    glyph_unicode: ?[]const u21 = null,
    cid_to_gid: ?[]const u8 = null,
    vertical: bool = false,
    /// Simple fonts: advance per code in text space (per unit font size).
    widths: [256]f32 = @splat(0),
    has_width: [256]bool = @splat(false),
    missing_width: f32 = 0,
    metrics: ?*const std14.Metrics = null,
    /// Type0: /W entries and /DW.
    cid_widths: std.AutoHashMapUnmanaged(u32, f32) = .empty,
    cid_width_ranges: std.ArrayList(WRange) = .empty,
    /// `cid_width_ranges` resolved for lookups (the first range applies).
    cid_width_segs: []const rangemap.Seg = &.{},
    dw: f32 = 1.0,
    /// Type0, vertical writing: downward advances from /W2 and /DW2.
    cid_vadvances: std.AutoHashMapUnmanaged(u32, f32) = .empty,
    cid_vadvance_ranges: std.ArrayList(WRange) = .empty,
    cid_vadvance_segs: []const rangemap.Seg = &.{},
    dw2: f32 = 1.0,
    /// Em size relative to the font size (Type 3 fonts differ).
    em: f64 = 1.0,
    /// Type 3: horizontal glyph-space -> text-space scale (FontMatrix[0]).
    type3_scale: f64 = 0.001,

    pub const WRange = struct { lo: u32, hi: u32, w: f32 };

    fn rangeSegs(a: Allocator, ranges: []const WRange) Allocator.Error![]const rangemap.Seg {
        return rangemap.build(a, ranges.len, ranges, struct {
            fn f(r: []const WRange, i: usize) [2]u64 {
                return .{ r[i].lo, r[i].hi };
            }
        }.f, .first);
    }

    /// Byte length of the character code at the start of `bytes`.
    pub fn codeLength(f: *const Font, bytes: []const u8) u8 {
        if (f.kind != .type0) return 1;
        if (f.encoding) |e| if (e.codeLength(bytes)) |n| return n;
        if (f.to_unicode) |tu| if (f.encoding == null and !f.unicode_codes) {
            _ = tu;
        };
        return if (bytes.len >= 2) 2 else 1;
    }

    /// Advance in text space per unit font size.
    pub fn width(f: *const Font, code: u32, len: u8, unicode: []const u8) f32 {
        switch (f.kind) {
            .simple, .type3 => {
                const c: u8 = @truncate(code);
                if (f.has_width[c]) return f.widths[c];
                if (f.metrics) |m| {
                    if (m.isSymbolic()) return @as(f32, @floatFromInt(m.widths[c])) / 1000;
                    if (firstCodepoint(unicode)) |cp| if (encodings.winAnsiCode(cp)) |wc| {
                        const w = m.widths[wc];
                        if (w != 0) return @as(f32, @floatFromInt(w)) / 1000;
                    };
                }
                if (f.missing_width > 0) return f.missing_width;
                return guessWidth(unicode);
            },
            .type0 => {
                const cid = f.cidOf(code, len);
                if (f.cid_widths.get(cid)) |w| return w;
                if (rangemap.find(f.cid_width_segs, cid)) |i| return f.cid_width_ranges.items[i].w;
                return f.dw;
            },
        }
    }

    /// Vertical writing: downward advance in text space per unit font size.
    pub fn vAdvance(f: *const Font, code: u32, len: u8) f32 {
        const cid = f.cidOf(code, len);
        if (f.cid_vadvances.get(cid)) |w| return w;
        if (rangemap.find(f.cid_vadvance_segs, cid)) |i| return f.cid_vadvance_ranges.items[i].w;
        return f.dw2;
    }

    /// Type0: the CID of a code, through the encoding CMap. Identity and
    /// Unicode CMaps (except their vertical and half-width forms) use the
    /// code itself; a code a predefined CMap does not map is CID 0.
    fn cidOf(f: *const Font, code: u32, len: u8) u32 {
        const e = f.encoding orelse return code;
        if (e.cid(code, len)) |c| return c;
        return if (e.base != null and !f.unicode_codes) 0 else code;
    }

    /// UTF-8 of a character code ("" when unknown); `buf` may hold it.
    pub fn toUnicode(f: *const Font, code: u32, len: u8, buf: []u8) []const u8 {
        if (f.to_unicode) |tu| if (tu.lookup(code, len, buf)) |s| return s;
        switch (f.kind) {
            .simple, .type3 => return f.simple_map[@as(u8, @truncate(code))],
            .type0 => {
                if (f.unicode_codes) {
                    // Vertical and half-width forms are other CIDs: their
                    // Unicode comes from the collection's table.
                    if (f.encoding) |e| if (e.base) |b| if (e.cid(code, len)) |cid| {
                        if (cjk.cidToUnicode(b.collection(), cid, buf)) |s| return s;
                    };
                    var b: [4]u8 = undefined;
                    var n: usize = 0;
                    var k: usize = len;
                    while (k > 0) : (k -= 1) {
                        b[n] = @truncate(code >> @intCast((k - 1) * 8));
                        n += 1;
                    }
                    return utf16ToUtf8(b[0..n], buf);
                }
                const cid = f.cidOf(code, len);
                if (f.collection) |c| return cjk.cidToUnicode(c, cid, buf) orelse "";
                if (f.glyph_unicode) |gu| {
                    const gid = if (f.cid_to_gid) |m| (if (cid < m.len / 2) std.mem.readInt(u16, m[cid * 2 ..][0..2], .big) else 0) else cid;
                    if (gid < gu.len and gu[gid] != 0) {
                        const n = std.unicode.utf8Encode(gu[gid], buf) catch return "";
                        return buf[0..n];
                    }
                }
                return "";
            },
        }
    }

    pub const CodeLen = struct { code: u32, len: u8 };

    /// Map single code points back to the codes that show them, from the
    /// ToUnicode CMap and (simple fonts) the encoding, looking at no more
    /// than `max` codes. The lowest code wins when several show the same
    /// character.
    pub fn unicodeCodes(f: *const Font, a: Allocator, out: *std.AutoHashMapUnmanaged(u21, CodeLen), max: usize) Allocator.Error!void {
        var buf: [64]u8 = undefined;
        var budget = max;
        const add = struct {
            fn add(fo: *const Font, al: Allocator, o: *std.AutoHashMapUnmanaged(u21, CodeLen), b: *[64]u8, code: u32, len: u8) Allocator.Error!void {
                const s = fo.toUnicode(code, len, b);
                const n = std.unicode.utf8ByteSequenceLength(if (s.len > 0) s[0] else return) catch return;
                if (n != s.len) return;
                const cp = std.unicode.utf8Decode(s) catch return;
                const gop = try o.getOrPut(al, cp);
                if (!gop.found_existing) gop.value_ptr.* = .{ .code = code, .len = len };
            }
        }.add;
        if (f.kind != .type0) {
            for (0..256) |c| try add(f, a, out, &buf, @intCast(c), 1);
            return;
        }
        const tu = f.to_unicode orelse return;
        var codes: std.ArrayList(CodeLen) = .empty;
        defer codes.deinit(a);
        var it = tu.chars.keyIterator();
        while (it.next()) |k| {
            if (budget == 0) break;
            budget -= 1;
            try codes.append(a, .{ .code = @truncate(k.*), .len = @intCast(k.* >> 32) });
        }
        for (tu.ranges.items) |r| {
            var c = r.lo;
            while (c <= r.hi and budget > 0) : (c += 1) {
                budget -= 1;
                try codes.append(a, .{ .code = c, .len = r.len });
                if (c == std.math.maxInt(u32)) break;
            }
        }
        std.mem.sort(CodeLen, codes.items, {}, struct {
            fn lt(_: void, x: CodeLen, y: CodeLen) bool {
                return x.code < y.code or (x.code == y.code and x.len < y.len);
            }
        }.lt);
        for (codes.items) |c| try add(f, a, out, &buf, c.code, c.len);
    }
};

fn firstCodepoint(s: []const u8) ?u21 {
    if (s.len == 0) return null;
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (n > s.len) return null;
    return std.unicode.utf8Decode(s[0..n]) catch null;
}

/// Rough proportional widths when a font has no metrics at all.
fn guessWidth(unicode: []const u8) f32 {
    const cp = firstCodepoint(unicode) orelse return 0.5;
    return switch (cp) {
        ' ' => 0.25,
        'i', 'j', 'l', '.', ',', ';', ':', '\'', '!', '|' => 0.28,
        'f', 't', 'r', 'I', '(', ')', '[', ']', '-' => 0.33,
        'm', 'w', 'M', 'W' => 0.83,
        'A'...'H', 'J'...'L', 'N'...'V', 'X'...'Z' => 0.67,
        else => if (cp >= 0x2E80) 1.0 else 0.5,
    };
}

// Glyph collection

const Glyph = struct {
    /// Origin and advance vector in page space (default user space).
    x: f64,
    y: f64,
    dx: f64,
    dy: f64,
    /// Em size in page space.
    size: f64,
    text: []const u8,
    space: bool,
    seq: u32,
};

const GState = struct {
    ctm: Matrix = identity,
    font: ?*Font = null,
    font_size: f64 = 0,
    char_spacing: f64 = 0,
    word_spacing: f64 = 0,
    hscale: f64 = 1,
    leading: f64 = 0,
    rise: f64 = 0,
};

const max_form_depth = 12;
/// Per-page caps on form XObject and appearance-stream runs and the bytes
/// they interpret, and on collected glyphs. Forms that draw other forms
/// many times over grow exponentially with nesting.
const max_form_runs = 1 << 17;
const max_form_bytes = 256 << 20;
const max_glyphs = 1 << 21;

const Extractor = struct {
    doc: *Document,
    gpa: Allocator,
    /// Fonts and CMaps: live for the whole extraction.
    fonts: Fonts,
    /// Per-page data: glyphs, parsed content.
    page_arena: std.heap.ArenaAllocator,
    glyphs: std.ArrayList(Glyph) = .empty,
    form_stack: std.ArrayList(usize) = .empty,
    /// Decoded forms and appearance streams, by stream ("" when corrupt).
    form_data: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,
    form_runs_left: usize = 0,
    form_bytes_left: usize = 0,
    seq: u32 = 0,

    fn init(doc: *Document, gpa: Allocator) Extractor {
        return .{ .doc = doc, .gpa = gpa, .fonts = .init(doc, gpa), .page_arena = .init(gpa) };
    }

    fn deinit(ex: *Extractor) void {
        ex.fonts.deinit();
        ex.page_arena.deinit();
        ex.form_stack.deinit(ex.gpa);
        ex.form_data.deinit(ex.gpa);
    }

    /// The decoded content of a form or appearance stream, or null once
    /// this page's form budget is spent.
    fn formContent(ex: *Extractor, s: *const Stream) !?[]const u8 {
        const gop = try ex.form_data.getOrPut(ex.gpa, @intFromPtr(s));
        if (!gop.found_existing) gop.value_ptr.* = ex.doc.decodeStream(s) catch "";
        const data = gop.value_ptr.*;
        if (ex.form_runs_left == 0 or data.len > ex.form_bytes_left) return null;
        ex.form_runs_left -= 1;
        ex.form_bytes_left -= data.len;
        return data;
    }

    fn page(ex: *Extractor, index: usize, w: *std.Io.Writer) !void {
        _ = ex.page_arena.reset(.retain_capacity);
        ex.glyphs = .empty;
        ex.seq = 0;
        ex.form_runs_left = max_form_runs;
        ex.form_bytes_left = max_form_bytes;
        const doc = ex.doc;
        const pd = try doc.pageDict(index);
        const res = if (try doc.pageAttr(pd, "Resources")) |r| r.asDict() else null;
        const data = doc.pageContents(pd) catch "";
        var gs: GState = .{};
        ex.run(data, res, &gs, 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {}, // keep what we have
        };
        // Annotation appearances (filled form fields, stamps, free text),
        // as rendered by viewers, pdftotext and Ghostscript.
        ex.annotations(pd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
        const rot = doc.pageRotation(pd) catch 0;
        try layout(ex.page_arena.allocator(), ex.glyphs.items, rot, w);
    }

    fn run(ex: *Extractor, data: []const u8, res: ?*Dict, gs_in: *GState, depth: usize) anyerror!void {
        const a = ex.page_arena.allocator();
        var it = content.Iterator.init(a, data);
        var stack: std.ArrayList(GState) = .empty;
        var gs = gs_in.*;
        var tm: Matrix = identity;
        var tlm: Matrix = identity;
        // Marked-content stack: ActualText spans replace the glyphs drawn inside them.
        const Marked = struct { actual: ?[]const u8, start: usize };
        var marked: std.ArrayList(Marked) = .empty;
        while (try it.next()) |op| {
            const name = op.name;
            if (name.len == 0) continue;
            switch (name[0]) {
                'B' => if (std.mem.eql(u8, name, "BDC") or std.mem.eql(u8, name, "BMC")) {
                    var actual: ?[]const u8 = null;
                    if (name[2] == 'C' and op.operands.len >= 2) {
                        const props: ?*Dict = switch (op.operands[op.operands.len - 1]) {
                            .dict => |d| d,
                            .name => |pn| blk: {
                                const r = res orelse break :blk null;
                                const pd = (ex.doc.getDict(r, "Properties") catch null) orelse break :blk null;
                                break :blk ex.doc.getDict(pd, pn) catch null;
                            },
                            else => null,
                        };
                        if (props) |pd| if (ex.doc.getString(pd, "ActualText") catch null) |at| {
                            actual = try textstr.toUtf8(a, at);
                        };
                    }
                    // Nested spans: the outermost ActualText wins.
                    var inside = false;
                    for (marked.items) |m| {
                        if (m.actual != null) inside = true;
                    }
                    try marked.append(a, .{ .actual = if (inside) null else actual, .start = ex.glyphs.items.len });
                } else if (std.mem.eql(u8, name, "BT")) {
                    tm = identity;
                    tlm = identity;
                },
                'E' => if (std.mem.eql(u8, name, "EMC")) {
                    if (marked.pop()) |m| if (m.actual) |at| try ex.replaceSpan(m.start, at, &gs, tm);
                },
                'q' => if (name.len == 1) try stack.append(a, gs),
                'Q' => if (name.len == 1) {
                    if (stack.pop()) |s| gs = s;
                },
                'c' => if (std.mem.eql(u8, name, "cm")) {
                    if (op.nums(6)) |m| gs.ctm = mul(m, gs.ctm);
                },
                'T' => if (name.len == 2) switch (name[1]) {
                    'f' => {
                        if (op.operands.len >= 2) {
                            gs.font_size = op.num(op.operands.len - 1);
                            if (op.operands[op.operands.len - 2].asName()) |fname| {
                                gs.font = ex.fontFor(res, fname);
                            }
                        }
                    },
                    'c' => gs.char_spacing = op.num(0),
                    'w' => gs.word_spacing = op.num(0),
                    'z' => gs.hscale = op.num(0) / 100,
                    'L' => gs.leading = op.num(0),
                    's' => gs.rise = op.num(0),
                    'd', 'D' => if (op.nums(2)) |v| {
                        if (name[1] == 'D') gs.leading = -v[1];
                        tlm = mul(translate(v[0], v[1]), tlm);
                        tm = tlm;
                    },
                    'm' => if (op.nums(6)) |m| {
                        tlm = m;
                        tm = m;
                    },
                    '*' => {
                        tlm = mul(translate(0, -gs.leading), tlm);
                        tm = tlm;
                    },
                    'j' => if (op.operands.len >= 1) {
                        if (op.operands[op.operands.len - 1].asString()) |s| try ex.show(&gs, &tm, s);
                    },
                    'J' => if (op.operands.len >= 1) {
                        if (op.operands[op.operands.len - 1].asArray()) |arr| {
                            for (arr.items) |item| switch (item) {
                                .string => |s| try ex.show(&gs, &tm, s.bytes),
                                .integer, .real => {
                                    const n = item.asNumber().?;
                                    const adj = -n / 1000 * gs.font_size;
                                    const vertical = if (gs.font) |f| f.vertical else false;
                                    if (vertical) {
                                        tm = mul(translate(0, adj), tm);
                                    } else {
                                        tm = mul(translate(adj * gs.hscale, 0), tm);
                                    }
                                },
                                else => {},
                            };
                        }
                    },
                    else => {},
                },
                '\'' => {
                    tlm = mul(translate(0, -gs.leading), tlm);
                    tm = tlm;
                    if (op.operands.len >= 1) if (op.operands[op.operands.len - 1].asString()) |s| try ex.show(&gs, &tm, s);
                },
                '"' => {
                    if (op.operands.len >= 3) {
                        gs.word_spacing = op.num(op.operands.len - 3);
                        gs.char_spacing = op.num(op.operands.len - 2);
                    }
                    tlm = mul(translate(0, -gs.leading), tlm);
                    tm = tlm;
                    if (op.operands.len >= 1) if (op.operands[op.operands.len - 1].asString()) |s| try ex.show(&gs, &tm, s);
                },
                'D' => if (std.mem.eql(u8, name, "Do") and op.operands.len >= 1) {
                    if (op.operands[op.operands.len - 1].asName()) |xname| try ex.doXObject(res, xname, &gs, depth);
                },
                else => {},
            }
        }
    }

    fn annotations(ex: *Extractor, pd: *Dict) !void {
        const doc = ex.doc;
        const annots = (try doc.getArray(pd, "Annots")) orelse return;
        for (annots.items) |item| {
            const an = (try doc.resolveDict(item)) orelse continue;
            const flags = (try doc.getInt(an, "F")) orelse 0;
            if (flags & (2 | 32) != 0) continue; // Hidden, NoView
            if (try doc.getName(an, "Subtype")) |st| {
                if (std.mem.eql(u8, st, "Popup") or std.mem.eql(u8, st, "Link")) continue;
            }
            const ap = (try doc.getDict(an, "AP")) orelse continue;
            const n = (try doc.getObj(ap, "N")) orelse continue;
            const s: *Stream = switch (n) {
                .stream => |st| st,
                .dict => |states| blk: {
                    const as = (try doc.getName(an, "AS")) orelse continue;
                    break :blk (try doc.getStream(states, as)) orelse continue;
                },
                else => continue,
            };
            const rect = (try doc.getRect(an, "Rect")) orelse continue;
            const bbox = (try doc.getRect(s.dict, "BBox")) orelse continue;
            const m = matrixFrom(doc, s.dict.get("Matrix"));
            // Algorithm 8.1: map the transformed BBox onto Rect.
            var lo: [2]f64 = .{ std.math.inf(f64), std.math.inf(f64) };
            var hi: [2]f64 = .{ -std.math.inf(f64), -std.math.inf(f64) };
            for ([_][2]f64{ .{ bbox[0], bbox[1] }, .{ bbox[2], bbox[1] }, .{ bbox[0], bbox[3] }, .{ bbox[2], bbox[3] } }) |c| {
                const t = apply(m, c[0], c[1]);
                lo = .{ @min(lo[0], t[0]), @min(lo[1], t[1]) };
                hi = .{ @max(hi[0], t[0]), @max(hi[1], t[1]) };
            }
            const bw = hi[0] - lo[0];
            const bh = hi[1] - lo[1];
            if (!(bw > 0) or !(bh > 0)) continue;
            const sx = (rect[2] - rect[0]) / bw;
            const sy = (rect[3] - rect[1]) / bh;
            const fit: Matrix = .{ sx, 0, 0, sy, rect[0] - lo[0] * sx, rect[1] - lo[1] * sy };
            const data = (try ex.formContent(s)) orelse return;
            var gs: GState = .{ .ctm = mul(m, fit) };
            const res = try doc.getDict(s.dict, "Resources");
            ex.run(data, res, &gs, 1) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }
    }

    /// Replace the glyphs collected since `start` by one glyph carrying `text`.
    fn replaceSpan(ex: *Extractor, start: usize, text: []const u8, gs: *const GState, tm: Matrix) !void {
        const a = ex.page_arena.allocator();
        const gl = ex.glyphs.items;
        var g: Glyph = undefined;
        if (start >= gl.len) {
            // Nothing drawn (e.g. a space): anchor at the current text position.
            const m = mul(tm, gs.ctm);
            const o = apply(m, 0, gs.rise);
            const size = @abs(gs.font_size) * @sqrt(m[2] * m[2] + m[3] * m[3]);
            if (!(size > 0.01) or text.len == 0) return;
            g = .{ .x = o[0], .y = o[1], .dx = 0, .dy = 0, .size = size, .text = "", .space = false, .seq = ex.seq };
            ex.seq +%= 1;
        } else {
            g = gl[start];
            // Extent: from the first origin to the furthest glyph end along the first direction.
            const len0 = @sqrt(g.dx * g.dx + g.dy * g.dy);
            const ux = if (len0 > 0) g.dx / len0 else 1;
            const uy = if (len0 > 0) g.dy / len0 else 0;
            var far: f64 = len0;
            for (gl[start..]) |h| {
                g.size = @max(g.size, h.size);
                const e = (h.x + h.dx - g.x) * ux + (h.y + h.dy - g.y) * uy;
                far = @max(far, e);
                const b = (h.x - g.x) * ux + (h.y - g.y) * uy;
                if (b < 0) {
                    // Glyph left of the first one (visual reordering).
                    g.x += b * ux;
                    g.y += b * uy;
                    far -= b;
                }
            }
            g.dx = far * ux;
            g.dy = far * uy;
        }
        g.text = try a.dupe(u8, text);
        g.space = isBlank(text);
        ex.glyphs.items.len = start;
        try ex.glyphs.append(a, g);
    }

    fn doXObject(ex: *Extractor, res: ?*Dict, xname: []const u8, gs: *GState, depth: usize) !void {
        if (depth >= max_form_depth) return;
        const doc = ex.doc;
        const r = res orelse return;
        const xobjs = (doc.getDict(r, "XObject") catch return) orelse return;
        const xo = (doc.getObj(xobjs, xname) catch return) orelse return;
        const s = xo.asStream() orelse return;
        const st = (doc.getName(s.dict, "Subtype") catch return) orelse return;
        if (!std.mem.eql(u8, st, "Form")) return;
        const id = @intFromPtr(s);
        for (ex.form_stack.items) |f| if (f == id) return; // cycle
        const data = (try ex.formContent(s)) orelse return;
        const form_res = (doc.getDict(s.dict, "Resources") catch null) orelse res;
        var inner = gs.*;
        inner.ctm = mul(matrixFrom(doc, s.dict.get("Matrix")), gs.ctm);
        try ex.form_stack.append(ex.gpa, id);
        defer _ = ex.form_stack.pop();
        try ex.run(data, form_res, &inner, depth + 1);
    }

    fn show(ex: *Extractor, gs: *const GState, tm: *Matrix, bytes: []const u8) !void {
        const f = gs.font orelse return;
        const a = ex.page_arena.allocator();
        const fs = gs.font_size;
        var i: usize = 0;
        var buf: [64]u8 = undefined;
        while (i < bytes.len) {
            const n = f.codeLength(bytes[i..]);
            const code = beCode(bytes[i .. i + n]);
            i += n;
            const uni = f.toUnicode(code, n, &buf);
            const w0: f64 = f.width(code, n, uni);
            const is_space_code = n == 1 and code == 32;
            const spacing = gs.char_spacing + (if (is_space_code) gs.word_spacing else 0);

            // Text space -> page space for this glyph.
            const m = mul(tm.*, gs.ctm);
            const o = apply(m, 0, gs.rise);
            var tx: f64 = 0;
            var ty: f64 = 0;
            if (f.vertical) {
                ty = -f.vAdvance(code, n) * fs + spacing;
                if (ty > 0) ty = -ty; // vertical text always advances downwards
            } else {
                tx = (w0 * fs + spacing) * gs.hscale;
            }
            const e = apply(m, tx, gs.rise + ty);
            // Em size: length of the text-space unit vector perpendicular to the baseline.
            const up = if (f.vertical) [2]f64{ m[0], m[1] } else [2]f64{ m[2], m[3] };
            const size = @abs(fs) * f.em * @sqrt(up[0] * up[0] + up[1] * up[1]);
            if (size > 0.01 and std.math.isFinite(o[0]) and std.math.isFinite(o[1]) and ex.glyphs.items.len < max_glyphs) {
                const text = if (uni.len > 0) try a.dupe(u8, uni) else "";
                try ex.glyphs.append(a, .{
                    .x = o[0],
                    .y = o[1],
                    .dx = e[0] - o[0],
                    .dy = e[1] - o[1],
                    .size = size,
                    .text = text,
                    .space = isBlank(text) or (text.len == 0 and is_space_code),
                    .seq = ex.seq,
                });
                ex.seq +%= 1;
            }
            tm.* = mul(translate(tx, ty), tm.*);
        }
    }

    fn fontFor(ex: *Extractor, res: ?*Dict, name: []const u8) ?*Font {
        const doc = ex.doc;
        const r = res orelse return null;
        const fonts = (doc.getDict(r, "Font") catch return null) orelse return null;
        const fd = (doc.getDict(fonts, name) catch return null) orelse return null;
        return ex.fonts.get(fd);
    }
};

/// The fonts of a document, each loaded once per font dictionary (text
/// extraction, and the page content model of pagecontent.zig).
pub const Fonts = struct {
    doc: *Document,
    gpa: Allocator,
    /// Fonts and CMaps.
    arena: std.heap.ArenaAllocator,
    map: std.AutoHashMapUnmanaged(usize, *Font) = .empty,
    /// Decoded font programs ("" when corrupt) and the Unicode of their
    /// glyphs, by stream: font dictionaries that share a font file read it
    /// once.
    programs: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,
    glyph_unicode: std.AutoHashMapUnmanaged(usize, ?[]const u21) = .empty,

    pub fn init(doc: *Document, gpa: Allocator) Fonts {
        return .{ .doc = doc, .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(fc: *Fonts) void {
        fc.arena.deinit();
        fc.map.deinit(fc.gpa);
        fc.programs.deinit(fc.gpa);
        fc.glyph_unicode.deinit(fc.gpa);
    }

    /// The decoded data of a font file stream, "" when it cannot be decoded.
    fn programData(fc: *Fonts, ff: *const Stream) Allocator.Error![]const u8 {
        if (fc.programs.get(@intFromPtr(ff))) |d| return d;
        const data = fc.doc.decodeStream(ff) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => "",
        };
        try fc.programs.put(fc.gpa, @intFromPtr(ff), data);
        return data;
    }

    /// Glyph id -> Unicode from the cmap of a TrueType font file.
    fn glyphUnicodeOf(fc: *Fonts, ff: *const Stream) Allocator.Error!?[]const u21 {
        if (fc.glyph_unicode.get(@intFromPtr(ff))) |g| return g;
        const g = try sfnt.glyphUnicode(fc.arena.allocator(), try fc.programData(ff));
        try fc.glyph_unicode.put(fc.gpa, @intFromPtr(ff), g);
        return g;
    }

    /// The font of a font dictionary: an empty font (no widths, no
    /// Unicode) when it cannot be read, null when out of memory.
    pub fn get(fc: *Fonts, fd: *Dict) ?*Font {
        const key = @intFromPtr(fd);
        if (fc.map.get(key)) |f| return f;
        const f = fc.loadFont(fd) catch |err| switch (err) {
            error.OutOfMemory => return null,
            else => blk: {
                const fb = fc.arena.allocator().create(Font) catch return null;
                fb.* = .{};
                break :blk fb;
            },
        };
        fc.map.put(fc.gpa, key, f) catch {};
        return f;
    }

    fn loadCMapStream(ex: *Fonts, s: *Stream, depth: usize) anyerror!*CMap {
        const a = ex.arena.allocator();
        const m = try a.create(CMap);
        m.* = .{};
        // A CMap stream may build on another one.
        if (depth < 4) if (ex.doc.getObj(s.dict, "UseCMap") catch null) |u| switch (u) {
            .stream => |us| {
                const base = try ex.loadCMapStream(us, depth + 1);
                m.* = base.*;
                m.codespace = try base.codespace.clone(a);
                m.ranges = try base.ranges.clone(a);
                m.cid_ranges = try base.cid_ranges.clone(a);
                m.chars = try base.chars.clone(a);
                m.cid_chars = try base.cid_chars.clone(a);
            },
            .name => |n| try usePredefined(a, n, m),
            else => {},
        };
        const data = try ex.doc.decodeStream(s);
        try parseCMap(a, data, m);
        if (ex.doc.getInt(s.dict, "WMode") catch null) |wm| m.wmode = @intCast(std.math.clamp(wm, 0, 1));
        return m;
    }

    fn loadFont(ex: *Fonts, fd: *Dict) !*Font {
        const doc = ex.doc;
        const a = ex.arena.allocator();
        const f = try a.create(Font);
        f.* = .{};
        const subtype = (try doc.getName(fd, "Subtype")) orelse "Type1";

        if (try doc.getStream(fd, "ToUnicode")) |tu| {
            f.to_unicode = ex.loadCMapStream(tu, 0) catch null;
        }

        if (std.mem.eql(u8, subtype, "Type0")) {
            f.kind = .type0;
            if (try doc.getObj(fd, "Encoding")) |enc| switch (enc) {
                .name => |n| {
                    if (std.mem.endsWith(u8, n, "-V")) f.vertical = true;
                    if (cjk.findCMap(n)) |p| {
                        const m = try a.create(CMap);
                        m.* = .{ .base = p, .wmode = @intFromBool(p.vertical()) };
                        f.encoding = m;
                        f.unicode_codes = p.unicode();
                        f.vertical = p.vertical(); // "V" is vertical too
                    } else if (std.mem.indexOf(u8, n, "UCS2") != null or std.mem.indexOf(u8, n, "UTF16") != null) {
                        f.unicode_codes = true;
                    }
                },
                .stream => |s| {
                    f.encoding = ex.loadCMapStream(s, 0) catch null;
                    if (f.encoding) |e| f.vertical = e.wmode == 1;
                },
                else => {},
            };
            const desc_arr = try doc.getArray(fd, "DescendantFonts");
            const desc: ?*Dict = if (desc_arr) |arr| (if (arr.items.len > 0) try doc.resolveDict(arr.items[0]) else null) else null;
            if (desc) |d| {
                if (try doc.getNumber(d, "DW")) |dw| f.dw = @floatCast(dw / 1000);
                if (try doc.getArray(d, "W")) |warr| try ex.loadCidWidths(f, warr);
                if (f.vertical) try ex.loadCidVAdvances(f, d);
                if (try doc.getDict(d, "CIDSystemInfo")) |csi| if (try doc.getString(csi, "Ordering")) |ord| {
                    f.collection = cjk.Collection.fromOrdering((try doc.getString(csi, "Registry")) orelse "Adobe", ord);
                };
                if (f.to_unicode == null and !f.unicode_codes) {
                    if (try doc.getDict(d, "FontDescriptor")) |fdesc| {
                        ex.cidFontProgram(f, d, fdesc) catch |err| switch (err) {
                            error.OutOfMemory => return err,
                            else => {},
                        };
                    }
                }
            }
            // A predefined encoding implies its character collection.
            if (f.collection == null and !f.unicode_codes) {
                if (f.encoding) |e| if (e.base) |b| {
                    f.collection = b.collection();
                };
            }
            return f;
        }

        const is_type3 = std.mem.eql(u8, subtype, "Type3");
        if (is_type3) {
            f.kind = .type3;
            const fm = matrixFrom(doc, fd.get("FontMatrix"));
            f.type3_scale = if (fm[0] != 0) fm[0] else 0.001;
            const fmd = @abs(if (fm[3] != 0) fm[3] else fm[0]);
            var em: f64 = fmd * 1000;
            if (try doc.getRect(fd, "FontBBox")) |bb| {
                const h = bb[3] - bb[1];
                if (h > 0) em = fmd * h;
            }
            f.em = std.math.clamp(em, 0.2, 5);
        }

        const base_font = (try doc.getName(fd, "BaseFont")) orelse "";
        const descriptor = try doc.getDict(fd, "FontDescriptor");
        f.metrics = std14.lookup(base_font);
        if (descriptor) |desc| {
            if (try doc.getNumber(desc, "MissingWidth")) |mw| f.missing_width = @floatCast(mw / 1000);
            // Embedded fonts are not std14 substitutes: trust only /Widths.
            if (desc.contains("FontFile") or desc.contains("FontFile2") or desc.contains("FontFile3")) f.metrics = null;
        }

        // Widths.
        if (try doc.getArray(fd, "Widths")) |warr| {
            const first = (try doc.getInt(fd, "FirstChar")) orelse 0;
            for (warr.items, 0..) |item, k| {
                const code = first +| @as(i64, @intCast(k));
                if (code < 0 or code > 255) continue;
                const wv = (try doc.resolve(item)).asNumber() orelse continue;
                const c: usize = @intCast(code);
                f.widths[c] = @floatCast(if (is_type3) wv * f.type3_scale else wv / 1000);
                f.has_width[c] = true;
            }
        }

        // Encoding: base table, then built-in font encoding, then /Differences.
        const flags = if (descriptor) |d| (try doc.getInt(d, "Flags")) orelse 0 else 0;
        const symbolic = (flags & 4) != 0 and (flags & 32) == 0;
        const stripped = std14.stripSubset(base_font);
        var base: *const encodings.Table = &encodings.standard;
        var names: [256]?[]const u8 = @splat(null);
        var explicit_base = false;
        if (std.mem.eql(u8, stripped, "Symbol") or (f.metrics != null and f.metrics.? == &std14.symbol)) {
            base = &encodings.symbol;
        } else if (std.mem.eql(u8, subtype, "TrueType")) {
            base = if (symbolic) &latin1_table else &encodings.win_ansi;
        }
        const enc_obj = try doc.getObj(fd, "Encoding");
        var diffs: ?*Array = null;
        if (enc_obj) |enc| switch (enc) {
            .name => |n| if (encodings.baseFromName(n)) |b| {
                base = encodings.table(b);
                explicit_base = true;
            },
            .dict => |d| {
                if (try doc.getName(d, "BaseEncoding")) |n| if (encodings.baseFromName(n)) |b| {
                    base = encodings.table(b);
                    explicit_base = true;
                };
                diffs = try doc.getArray(d, "Differences");
            },
            else => {},
        };
        if (!explicit_base and descriptor != null) {
            // Built-in encoding of an embedded Type 1 font program.
            if (try doc.getStream(descriptor.?, "FontFile")) |ff| {
                ex.type1Encoding(ff, &names) catch {};
            }
        }
        if (diffs) |d| {
            var code: i64 = 0;
            for (d.items) |item| switch (try doc.resolve(item)) {
                .integer => |v| code = v,
                .real => |v| code = (Object{ .real = @trunc(v) }).asInt() orelse -1,
                .name => |n| {
                    if (code >= 0 and code <= 255) names[@intCast(code)] = n;
                    code +|= 1;
                },
                else => {},
            };
        }
        // pdfTeX bitmap fonts name glyphs `a<code>`: interpret the codes as
        // TeX OT1 or T1 (OT1 uses its ligature slots 0x0B-0x0F, T1 does not).
        var code_named = false;
        var ot1_hint = false;
        var t1_hint = false;
        for (0..256) |c| {
            const n = names[c] orelse continue;
            if (n.len < 2 or n[0] != 'a') continue;
            const v = std.fmt.parseInt(usize, n[1..], 10) catch continue;
            if (v != c) continue;
            code_named = true;
            if (c >= 0x0B and c <= 0x0F) ot1_hint = true;
            if ((c >= 0x1B and c <= 0x1F) or c >= 0x80) t1_hint = true;
        }
        const tex_table: *const encodings.Table = if (ot1_hint and !t1_hint) &encodings.tex_ot1 else &encodings.tex_t1;
        var buf8: [32]u8 = undefined;
        for (0..256) |c| {
            if (code_named) if (names[c]) |n| if (n.len >= 2 and n[0] == 'a' and std.ascii.isDigit(n[1])) {
                const cp = tex_table[c];
                if (cp != 0) {
                    var b4: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &b4) catch continue;
                    f.simple_map[c] = try a.dupe(u8, b4[0..len]);
                }
                continue;
            };
            if (names[c]) |n| {
                if (encodings.glyphToUtf8(&buf8, n)) |s| {
                    f.simple_map[c] = try a.dupe(u8, s);
                    continue;
                }
                // Unknown glyph name: fall back to the base encoding.
            }
            const cp = base[c];
            if (cp != 0) {
                var b4: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &b4) catch continue;
                f.simple_map[c] = try a.dupe(u8, b4[0..len]);
            }
        }
        if (std.mem.eql(u8, subtype, "TrueType") and symbolic and enc_obj == null and f.to_unicode == null) {
            if (descriptor) |desc| if (try doc.getStream(desc, "FontFile2")) |ff| try ex.trueTypeUnicode(f, ff);
        }
        return f;
    }

    fn loadCidWidths(ex: *Fonts, f: *Font, warr: *Array) !void {
        const doc = ex.doc;
        const a = ex.arena.allocator();
        var i: usize = 0;
        const items = warr.items;
        while (i < items.len) {
            const first = (try doc.resolve(items[i])).asInt() orelse break;
            if (i + 1 >= items.len) break;
            const second = try doc.resolve(items[i + 1]);
            if (second.asArray()) |list| {
                for (list.items, 0..) |wv, k| {
                    const w = (try doc.resolve(wv)).asNumber() orelse continue;
                    const cid = std.math.cast(u32, first +| @as(i64, @intCast(k))) orelse continue;
                    try f.cid_widths.put(a, cid, @floatCast(w / 1000));
                }
                i += 2;
            } else {
                const last = second.asInt() orelse break;
                if (i + 2 >= items.len) break;
                const w = (try doc.resolve(items[i + 2])).asNumber() orelse 0;
                if (first >= 0 and last >= first and first <= std.math.maxInt(u32)) {
                    try f.cid_width_ranges.append(a, .{ .lo = @intCast(first), .hi = @intCast(@min(last, std.math.maxInt(u32))), .w = @floatCast(w / 1000) });
                }
                i += 3;
            }
        }
        f.cid_width_segs = try Font.rangeSegs(a, f.cid_width_ranges.items);
    }

    /// /DW2 [vy w1y] and /W2 (`c [w1y vx vy ...]` or `first last w1y vx vy`):
    /// only the vertical displacements w1y are kept, as positive advances.
    fn loadCidVAdvances(ex: *Fonts, f: *Font, d: *Dict) !void {
        const doc = ex.doc;
        const a = ex.arena.allocator();
        if (try doc.getArray(d, "DW2")) |dw2| if (dw2.items.len >= 2) {
            if ((try doc.resolve(dw2.items[1])).asNumber()) |w| f.dw2 = @floatCast(@abs(w) / 1000);
        };
        const items = ((try doc.getArray(d, "W2")) orelse return).items;
        var i: usize = 0;
        while (i + 1 < items.len) {
            const first = (try doc.resolve(items[i])).asInt() orelse break;
            const second = try doc.resolve(items[i + 1]);
            if (second.asArray()) |list| {
                var k: usize = 0;
                while (k < list.items.len) : (k += 3) {
                    const cid = std.math.cast(u32, first +| @as(i64, @intCast(k / 3))) orelse continue;
                    const w = (try doc.resolve(list.items[k])).asNumber() orelse continue;
                    try f.cid_vadvances.put(a, cid, @floatCast(@abs(w) / 1000));
                }
                i += 2;
            } else {
                const last = second.asInt() orelse break;
                if (i + 2 >= items.len) break;
                const w = (try doc.resolve(items[i + 2])).asNumber() orelse 1000;
                if (first >= 0 and last >= first and first <= std.math.maxInt(u32)) {
                    try f.cid_vadvance_ranges.append(a, .{ .lo = @intCast(first), .hi = @intCast(@min(last, std.math.maxInt(u32))), .w = @floatCast(@abs(w) / 1000) });
                }
                i += 5;
            }
        }
        f.cid_vadvance_segs = try Font.rangeSegs(a, f.cid_vadvance_ranges.items);
    }

    /// Unicode from the embedded program of a CIDFont without a ToUnicode
    /// CMap: a CID-keyed CFF font's ROS names its character collection
    /// (overriding CIDSystemInfo); a TrueType font outside the Adobe
    /// collections has CIDs that are glyph ids (through CIDToGIDMap), and
    /// its own cmap says what those glyphs are.
    fn cidFontProgram(ex: *Fonts, f: *Font, d: *Dict, fdesc: *Dict) !void {
        const doc = ex.doc;
        if (try doc.getStream(fdesc, "FontFile3")) |ff| {
            const ros = sfnt.cffRos(try ex.programData(ff)) orelse return;
            if (cjk.Collection.fromOrdering(ros.registry, ros.ordering)) |c| f.collection = c;
            return;
        }
        if (f.collection != null) return;
        const ff = (try doc.getStream(fdesc, "FontFile2")) orelse return;
        f.glyph_unicode = (try ex.glyphUnicodeOf(ff)) orelse return;
        if (try doc.getStream(d, "CIDToGIDMap")) |m| f.cid_to_gid = try doc.decodeStream(m);
    }

    /// A symbolic TrueType font without an encoding selects glyphs by code
    /// through its (3,0) or (1,0) cmap; its Unicode cmap, inverted, says
    /// what those glyphs are. Codes it does not resolve keep their mapping.
    fn trueTypeUnicode(ex: *Fonts, f: *Font, ff: *Stream) Allocator.Error!void {
        const a = ex.arena.allocator();
        const data = try ex.programData(ff);
        const cmap = sfnt.table(data, "cmap") orelse return;
        const sym = sfnt.Cmap.find(cmap, 3, 0);
        const mac = sfnt.Cmap.find(cmap, 1, 0);
        if (sym == null and mac == null) return;
        const uni = (try ex.glyphUnicodeOf(ff)) orelse return;
        for (0..256) |c| {
            var gid: u16 = 0;
            if (sym) |s| for ([_]u32{ 0, 0xF000, 0xF100, 0xF200 }) |hi| {
                gid = s.glyph(hi + @as(u32, @intCast(c)));
                if (gid != 0) break;
            };
            if (gid == 0) if (mac) |m| {
                gid = m.glyph(@intCast(c));
            };
            if (gid == 0 or gid >= uni.len) continue;
            const cp = uni[gid];
            // Controls and private-use code points say nothing.
            if (cp < 0x20 or (cp >= 0x7F and cp < 0xA0) or (cp >= 0xE000 and cp <= 0xF8FF)) continue;
            var b4: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &b4) catch continue;
            f.simple_map[c] = try a.dupe(u8, b4[0..n]);
        }
    }

    /// Read `/Encoding` from the clear-text part of a Type 1 font program.
    fn type1Encoding(ex: *Fonts, ff: *Stream, names: *[256]?[]const u8) !void {
        const data = try ex.programData(ff);
        var clear = data;
        if (ex.doc.getInt(ff.dict, "Length1") catch null) |l1| {
            if (l1 > 0 and l1 <= data.len) clear = data[0..@intCast(l1)];
        }
        if (std.mem.indexOf(u8, clear, "eexec")) |e| clear = clear[0..e];
        const idx = std.mem.indexOf(u8, clear, "/Encoding") orelse return;
        var lx = lexer.Lexer.init(ex.arena.allocator(), clear[idx + 9 ..]);
        const first = try lx.next();
        if (first.isKeyword("StandardEncoding")) return;
        var budget: usize = 4096;
        while (budget > 0) : (budget -= 1) {
            const t = try lx.next();
            switch (t) {
                .eof => return,
                .keyword => |kw| {
                    if (std.mem.eql(u8, kw, "def") or std.mem.eql(u8, kw, "readonly")) return;
                    if (!std.mem.eql(u8, kw, "dup")) continue;
                    const code_t = try lx.next();
                    const name_t = try lx.next();
                    if (code_t != .integer or name_t != .name) continue;
                    const code = code_t.integer;
                    if (code < 0 or code > 255) continue;
                    if (std.mem.eql(u8, name_t.name, ".notdef")) continue;
                    names[@intCast(code)] = try ex.arena.allocator().dupe(u8, name_t.name);
                },
                else => {},
            }
        }
    }
};

const latin1_table: encodings.Table = blk: {
    var t: encodings.Table = @splat(0);
    for (32..256) |c| t[c] = @intCast(c);
    t[127] = 0;
    for (128..160) |c| t[c] = 0;
    break :blk t;
};

fn isBlank(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (c != ' ' and c != '\t' and c != '\n' and c != '\r') {
        // U+00A0 (C2 A0) and other Unicode spaces count as blank too.
        if (std.mem.eql(u8, s, "\u{A0}") or std.mem.eql(u8, s, "\u{2002}") or std.mem.eql(u8, s, "\u{2003}") or std.mem.eql(u8, s, "\u{2009}")) return true;
        return false;
    };
    return true;
}

// Layout

/// Glyph in "reading space": baseline along +x, y up.
const RGlyph = struct {
    x0: f64,
    x1: f64,
    y: f64,
    size: f64,
    text: []const u8,
    space: bool,
    seq: u32,
    /// Merged into another glyph (accent composition): ignored entirely.
    dropped: bool = false,
};

const Line = struct {
    start: usize,
    end: usize,
    base: f64,
    size: f64,
};

/// Rotate a point by -90°·k (so a direction at 90°·k becomes +x).
fn rotateK(k: u2, x: f64, y: f64) [2]f64 {
    return switch (k) {
        0 => .{ x, y },
        1 => .{ y, -x },
        2 => .{ -x, -y },
        3 => .{ -y, x },
    };
}

fn layout(a: Allocator, glyphs: []const Glyph, page_rotation: i64, w: *std.Io.Writer) !void {
    // Page /Rotate turns the page clockwise for display.
    const prot: u2 = @intCast(@mod(@divTrunc(page_rotation, 90), 4));
    var buckets: [4]std.ArrayList(RGlyph) = .{ .empty, .empty, .empty, .empty };
    for (glyphs) |g| {
        const p = rotateK(prot, g.x, g.y);
        const d = rotateK(prot, g.dx, g.dy);
        // Writing direction class.
        var k: u2 = 0;
        if (@abs(d[0]) >= @abs(d[1])) {
            k = if (d[0] >= 0) 0 else 2;
        } else {
            k = if (d[1] > 0) 1 else 3;
        }
        if (d[0] == 0 and d[1] == 0) k = 0;
        const q = rotateK(k, p[0], p[1]);
        const qd = rotateK(k, d[0], d[1]);
        try buckets[k].append(a, .{
            .x0 = q[0],
            .x1 = q[0] + @max(0, qd[0]),
            .y = q[1],
            .size = g.size,
            .text = g.text,
            .space = g.space,
            .seq = g.seq,
        });
    }
    var first_line = true;
    for (&buckets) |*b| {
        if (b.items.len == 0) continue;
        try layoutBucket(a, b.items, w, &first_line);
    }
    if (!first_line) try w.writeByte('\n');
}

fn layoutBucket(a: Allocator, gl: []RGlyph, w: *std.Io.Writer, first_line: *bool) !void {
    // Sort by baseline, top first (stable on content order).
    std.mem.sort(RGlyph, gl, {}, struct {
        fn lt(_: void, p: RGlyph, q: RGlyph) bool {
            if (p.y != q.y) return p.y > q.y;
            return p.seq < q.seq;
        }
    }.lt);
    var lines: std.ArrayList(Line) = .empty;
    var i: usize = 0;
    while (i < gl.len) {
        var line: Line = .{ .start = i, .end = i + 1, .base = gl[i].y, .size = gl[i].size };
        var j = i + 1;
        while (j < gl.len) : (j += 1) {
            const g = gl[j];
            // Tolerance from the smaller of the two sizes, so a huge glyph
            // (logo, drop cap, big operator) cannot swallow neighbouring
            // lines; 0.6 em still admits super- and subscripts.
            const tol = 0.6 * @min(line.size, g.size);
            if (@abs(line.base - g.y) > tol) break;
            // Re-anchor on the body text (a superscript may come first).
            if (g.size > line.size and g.size <= 2 * line.size and !g.space) {
                line.base = g.y;
                line.size = g.size;
            }
        }
        line.end = j;
        try lines.append(a, line);
        i = j;
    }
    var out: std.ArrayList(u8) = .empty;
    var pieces: std.ArrayList([]const u8) = .empty;
    for (lines.items) |ln| {
        const lg = gl[ln.start..ln.end];
        std.mem.sort(RGlyph, lg, {}, struct {
            fn lt(_: void, p: RGlyph, q: RGlyph) bool {
                if (p.x0 != q.x0) return p.x0 < q.x0;
                return p.seq < q.seq;
            }
        }.lt);
        try composeAccents(a, lg);
        pieces.clearRetainingCapacity();
        var prev: ?RGlyph = null;
        var last_space = true; // suppress leading spaces
        for (lg) |g| {
            if (g.dropped) continue;
            if (prev) |p| {
                // Overprinted duplicate (fake bold, shadows).
                if (!g.space and std.mem.eql(u8, p.text, g.text) and @abs(g.x0 - p.x0) < 0.1 * g.size and @abs(g.y - p.y) < 0.1 * g.size) continue;
                const gap = g.x0 - p.x1;
                const em = @max(@min(p.size, g.size), 0.01);
                if (!g.space and !p.space and !last_space and gap > 0.15 * em) {
                    try pieces.append(a, " ");
                    last_space = true;
                }
            }
            if (g.space) {
                if (!last_space) try pieces.append(a, " ");
                last_space = true;
            } else if (g.text.len > 0) {
                try pieces.append(a, g.text);
                last_space = false;
            }
            // Unmapped glyphs emit nothing but still take part in spacing.
            prev = g;
        }
        reorderRtl(pieces.items);
        out.clearRetainingCapacity();
        for (pieces.items) |pc| try out.appendSlice(a, pc);
        // Trim trailing blanks.
        var end = out.items.len;
        while (end > 0 and out.items[end - 1] == ' ') end -= 1;
        if (end == 0) continue;
        if (!first_line.*) try w.writeByte('\n');
        first_line.* = false;
        try w.writeAll(out.items[0..end]);
    }
}

const Dir = enum { ltr, rtl, neutral };

fn charDir(cp: u21) Dir {
    return switch (cp) {
        0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF => .rtl,
        '0'...'9', 'A'...'Z', 'a'...'z', 0xC0...0x24F, 0x370...0x58F, 0x900...0x1FFF, 0x2C00...0xFB1C, 0x20000...0x3FFFF => .ltr,
        else => .neutral,
    };
}

fn pieceDir(s: []const u8) Dir {
    var it = (std.unicode.Utf8View.init(s) catch return .neutral).iterator();
    var d: Dir = .neutral;
    while (it.nextCodepoint()) |cp| {
        const cd = charDir(cp);
        if (cd == .rtl) return .rtl;
        if (cd == .ltr) d = .ltr;
    }
    return d;
}

/// Visual (left-to-right) order -> logical order for lines that are
/// mostly right-to-left script: reverse the pieces, then restore the
/// order of embedded left-to-right runs (numbers, Latin words).
fn reorderRtl(pieces: [][]const u8) void {
    var rtl: usize = 0;
    var ltr: usize = 0;
    for (pieces) |pc| switch (pieceDir(pc)) {
        .rtl => rtl += 1,
        .ltr => ltr += 1,
        .neutral => {},
    };
    if (rtl == 0 or rtl < ltr) return;
    std.mem.reverse([]const u8, pieces);
    var i: usize = 0;
    while (i < pieces.len) {
        if (pieceDir(pieces[i]) != .ltr) {
            // Bracket in right-to-left context: the PDF draws the mirrored
            // glyph, the logical character is its counterpart.
            if (mirrored(pieces[i])) |m| pieces[i] = m;
            i += 1;
            continue;
        }
        // Extend over LTR pieces and neutrals that are followed by more LTR.
        var end = i + 1;
        var k = i + 1;
        while (k < pieces.len) : (k += 1) {
            const d = pieceDir(pieces[k]);
            if (d == .rtl) break;
            if (d == .ltr) end = k + 1;
        }
        std.mem.reverse([]const u8, pieces[i..end]);
        i = end;
    }
}

fn mirrored(pc: []const u8) ?[]const u8 {
    const pairs = [_][2][]const u8{
        .{ "(", ")" }, .{ "[", "]" }, .{ "{", "}" }, .{ "<", ">" }, .{ "\u{AB}", "\u{BB}" }, .{ "\u{2039}", "\u{203A}" },
    };
    for (pairs) |pr| {
        if (std.mem.eql(u8, pc, pr[0])) return pr[1];
        if (std.mem.eql(u8, pc, pr[1])) return pr[0];
    }
    return null;
}

test "rtl reordering" {
    // Logical "Apple <alef bet> (<gimel>) 12" as drawn left to right: the
    // bracket shapes are mirrored glyphs, so the leftmost one is "(".
    var pieces = [_][]const u8{ "12", " ", "(", "\u{5D2}", ")", " ", "\u{5D1}", "\u{5D0}", " ", "Apple" };
    reorderRtl(&pieces);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    for (pieces) |pc| try buf.appendSlice(std.testing.allocator, pc);
    try std.testing.expectEqualStrings("Apple \u{5D0}\u{5D1} (\u{5D2}) 12", buf.items);
}

/// Glyph-name suffix and combining mark for spacing/combining accents.
fn accentOf(cp: u21) ?struct { []const u8, u21 } {
    return switch (cp) {
        0x60, 0x2CB, 0x300 => .{ "grave", 0x300 },
        0xB4, 0x2CA, 0x301 => .{ "acute", 0x301 },
        0x5E, 0x2C6, 0x302 => .{ "circumflex", 0x302 },
        0x7E, 0x2DC, 0x303 => .{ "tilde", 0x303 },
        0xAF, 0x2C9, 0x304 => .{ "macron", 0x304 },
        0x2D8, 0x306 => .{ "breve", 0x306 },
        0x2D9, 0x307 => .{ "dotaccent", 0x307 },
        0xA8, 0x308 => .{ "dieresis", 0x308 },
        0x2DA, 0x30A => .{ "ring", 0x30A },
        0x2DD, 0x30B => .{ "hungarumlaut", 0x30B },
        0x2C7, 0x30C => .{ "caron", 0x30C },
        0xB8, 0x327 => .{ "cedilla", 0x327 },
        0x2DB, 0x328 => .{ "ogonek", 0x328 },
        else => null,
    };
}

/// Merge separately drawn accents (TeX's \accent, old Type 1 fonts) into
/// the letter they sit on: "a" + "¨" -> "ä". The accent glyph is emptied.
fn composeAccents(a: Allocator, lg: []RGlyph) !void {
    for (lg, 0..) |*acc, i| {
        if (acc.text.len == 0 or acc.text.len > 3) continue;
        const cp = firstCodepoint(acc.text) orelse continue;
        if (std.unicode.utf8CodepointSequenceLength(cp) catch 0 != acc.text.len) continue;
        const info = accentOf(cp) orelse continue;
        const center = (acc.x0 + acc.x1) / 2;
        // Nearest letter (in x order) whose box contains the accent centre.
        var base: ?*RGlyph = null;
        for ([_]isize{ -1, 1, -2, 2 }) |d| {
            const k = @as(isize, @intCast(i)) + d;
            if (k < 0 or k >= lg.len) continue;
            const b = &lg[@intCast(k)];
            if (b.text.len == 0 or b.space) continue;
            const bcp = firstCodepoint(b.text) orelse continue;
            if (std.unicode.utf8CodepointSequenceLength(bcp) catch 0 != b.text.len) continue;
            if (!(std.ascii.isAlphabetic(@truncate(bcp)) and bcp < 0x80) and bcp != 0x131 and bcp != 0x237) continue;
            const slack = 0.05 * b.size;
            if (center < b.x0 - slack or center > b.x1 + slack) continue;
            base = b;
            break;
        }
        const b = base orelse continue;
        const bcp = firstCodepoint(b.text).?;
        const letter: u8 = switch (bcp) {
            0x131 => 'i',
            0x237 => 'j',
            else => @intCast(bcp),
        };
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{c}{s}", .{ letter, info[0] }) catch continue;
        var out: [8]u8 = undefined;
        var n: usize = 0;
        if (encodings.glyphToUnicode(name)) |composed| {
            n = std.unicode.utf8Encode(composed, &out) catch continue;
        } else {
            n = std.unicode.utf8Encode(bcp, &out) catch continue;
            n += std.unicode.utf8Encode(info[1], out[n..]) catch continue;
        }
        b.text = try a.dupe(u8, out[0..n]);
        acc.text = "";
        acc.dropped = true;
    }
}

const testing = std.testing;

test "extract buildTestPdf pages" {
    const gpa = testing.allocator;
    const bytes = try document.buildTestPdf(gpa, 3);
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const t = try extractPage(doc, gpa, 1);
    defer gpa.free(t);
    try testing.expectEqualStrings("Page 2\n", t);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try extract(doc, gpa, null, &aw.writer);
    try testing.expectEqualStrings("Page 1\n\x0cPage 2\n\x0cPage 3\n\x0c", aw.written());
}

/// Minimal one-page PDF with the given content stream and font resources.
fn testDoc(gpa: Allocator, content_stream: []const u8, extra_objs: []const []const u8, font_res: []const u8) !*Document {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const wr = &aw.writer;
    var offsets: std.ArrayList(usize) = .empty;
    defer offsets.deinit(gpa);
    try wr.writeAll("%PDF-1.7\n");
    try offsets.append(gpa, wr.end);
    try wr.writeAll("1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    try offsets.append(gpa, wr.end);
    try wr.writeAll("2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    try offsets.append(gpa, wr.end);
    try wr.print("3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << {s} >> >> >>\nendobj\n", .{font_res});
    try offsets.append(gpa, wr.end);
    try wr.print("4 0 obj\n<< /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ content_stream.len, content_stream });
    for (extra_objs, 0..) |o, k| {
        try offsets.append(gpa, wr.end);
        try wr.print("{d} 0 obj\n{s}\nendobj\n", .{ 5 + k, o });
    }
    const xref = wr.end;
    try wr.print("xref\n0 {d}\n0000000000 65535 f \n", .{offsets.items.len + 1});
    for (offsets.items) |o| try wr.print("{d:0>10} 00000 n \n", .{o});
    try wr.print("trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ offsets.items.len + 1, xref });
    return Document.open(gpa, aw.written(), .{});
}

test "TJ spacing, lines, differences, ToUnicode" {
    const gpa = testing.allocator;
    const cmap =
        \\/CIDInit /ProcSet findresource begin 12 dict begin begincmap
        \\1 begincodespacerange <0000> <FFFF> endcodespacerange
        \\2 beginbfchar <0001> <0048> <0002> <00660069> endbfchar
        \\1 beginbfrange <0010> <0012> <0061> endbfrange
        \\1 beginbfrange <0020> <0021> [<00C9> <D83DDE00>] endbfrange
        \\endcmap end end
    ;
    var cmap_obj_buf: [1024]u8 = undefined;
    const cmap_obj = try std.fmt.bufPrint(&cmap_obj_buf, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ cmap.len, cmap });
    const doc = try testDoc(gpa,
        \\BT /F1 10 Tf 72 700 Td [(Hel) -20 (lo) -400 (World)] TJ
        \\0 -14 Td (\101\102) Tj ( x) Tj ET
        \\BT /F2 10 Tf 72 650 Td <0001001000110012000200200021> Tj ET
        \\BT /F3 12 Tf 1 0 0 1 300 700 Tm (Up) Tj ET
    , &.{
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /Differences [65 /Aacute /f_f] >> >>",
        "<< /Type /Font /Subtype /Type0 /BaseFont /X /Encoding /Identity-H /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /DW 500 >>] /ToUnicode 8 0 R >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman >>",
        cmap_obj,
    }, "/F1 5 0 R /F2 6 0 R /F3 7 0 R");
    defer doc.deinit();
    const t = try extractPage(doc, gpa, 0);
    defer gpa.free(t);
    try testing.expectEqualStrings("Hello World Up\n\u{C1}ff x\nHabcfi\u{C9}\u{1F600}\n", t);
}

test "CJK fonts without ToUnicode" {
    const gpa = testing.allocator;
    const tu = "/CIDInit /ProcSet findresource begin 12 dict begin begincmap /Adobe-Japan1-UCS2 usecmap endcmap end end";
    var tu_buf: [256]u8 = undefined;
    const tu_obj = try std.fmt.bufPrint(&tu_buf, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ tu.len, tu });
    const doc = try testDoc(gpa,
        \\BT /F1 10 Tf 72 700 Td <4193FA967B8CEA> Tj ET
        \\BT /F2 10 Tf 72 680 Td <034B> Tj ET
        \\BT /F3 10 Tf 72 660 Td <3042D840DC0B> Tj ET
        \\BT /F4 10 Tf 72 640 Td <D6D0CEC4> Tj ET
        \\BT /F5 10 Tf 72 620 Td <C7D1B1B9> Tj ET
        \\BT /F6 10 Tf 72 600 Td <A4A4A4E5> Tj ET
        \\BT /F7 10 Tf 72 580 Td <034B> Tj ET
        \\BT /F8 10 Tf 72 560 Td <82A0> Tj ET
    , &.{
        "<< /Type /Font /Subtype /Type0 /BaseFont /A /Encoding /90ms-RKSJ-H /DescendantFonts [13 0 R] >>",
        "<< /Type /Font /Subtype /Type0 /BaseFont /A /Encoding /Identity-H /DescendantFonts [13 0 R] >>",
        "<< /Type /Font /Subtype /Type0 /BaseFont /A /Encoding /UniJIS-UTF16-H /DescendantFonts [13 0 R] >>",
        "<< /Type /Font /Subtype /Type0 /BaseFont /B /Encoding /GBK-EUC-H /DescendantFonts [<< /Subtype /CIDFontType0 /CIDSystemInfo << /Registry (Adobe) /Ordering (GB1) >> >>] >>",
        "<< /Type /Font /Subtype /Type0 /BaseFont /C /Encoding /KSC-EUC-H /DescendantFonts [<< /Subtype /CIDFontType0 /CIDSystemInfo << /Registry (Adobe) /Ordering (Korea1) >> >>] >>",
        "<< /Type /Font /Subtype /Type0 /BaseFont /D /Encoding /ETen-B5-H /DescendantFonts [<< /Subtype /CIDFontType0 /CIDSystemInfo << /Registry (Adobe) /Ordering (CNS1) >> >>] >>",
        // ToUnicode that builds on Adobe's CID -> Unicode map.
        "<< /Type /Font /Subtype /Type0 /BaseFont /E /Encoding /Identity-H /DescendantFonts [<< /Subtype /CIDFontType0 /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) >> >>] /ToUnicode 14 0 R >>",
        // No CIDSystemInfo: the encoding names the collection.
        "<< /Type /Font /Subtype /Type0 /BaseFont /F /Encoding /90ms-RKSJ-H /DescendantFonts [<< /Subtype /CIDFontType0 >>] >>",
        "<< /Type /Font /Subtype /CIDFontType0 /BaseFont /A /CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 6 >> >>",
        tu_obj,
    }, "/F1 5 0 R /F2 6 0 R /F3 7 0 R /F4 8 0 R /F5 9 0 R /F6 10 0 R /F7 11 0 R /F8 12 0 R");
    defer doc.deinit();
    const t = try extractPage(doc, gpa, 0);
    defer gpa.free(t);
    try testing.expectEqualStrings("A日本語\nあ\nあ\u{2000B}\n中文\n한국\n中文\nあ\nあ\n", t);
}

test "vertical CJK: vertical forms, W2 and DW2" {
    const gpa = testing.allocator;
    // Column 1: a Unicode -V CMap sends the ideographic comma to its
    // vertical form. Column 2: separately placed glyphs whose vertical
    // advances (DW2, W2) differ from their widths: no gaps, no spaces.
    const doc = try testDoc(gpa,
        \\BT /F1 10 Tf 1 0 0 1 300 700 Tm <30423001> Tj ET
        \\BT /F2 10 Tf 1 0 0 1 200 700 Tm <0022> Tj 0 -5 Td <034B> Tj 0 -10 Td <034B> Tj ET
    , &.{
        "<< /Type /Font /Subtype /Type0 /BaseFont /A /Encoding /UniJIS-UTF16-V /DescendantFonts [7 0 R] >>",
        "<< /Type /Font /Subtype /Type0 /BaseFont /A /Encoding /Identity-V /DescendantFonts [8 0 R] >>",
        "<< /Type /Font /Subtype /CIDFontType0 /BaseFont /A /CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 6 >> >>",
        "<< /Type /Font /Subtype /CIDFontType0 /BaseFont /A /CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 6 >> /DW 500 /W [34 [250]] /DW2 [880 -500] /W2 [843 [-1000 500 880]] >>",
    }, "/F1 5 0 R /F2 6 0 R");
    defer doc.deinit();
    const t = try extractPage(doc, gpa, 0);
    defer gpa.free(t);
    try testing.expectEqualStrings("あ\u{FE11}\nAああ\n", t);
}

test {
    _ = rangemap;
}

test "CMaps: overlapping ranges, the first definition applies" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: CMap = .{};
    try parseCMap(a,
        \\1 begincodespacerange <0000> <FFFF> endcodespacerange
        \\3 beginbfrange <0010> <0020> <0041> <0015> <0030> <0061> <05> <06> <0078> endbfrange
        \\3 begincidrange <0010> <0020> 100 <0018> <0030> 200 <0040> <0050> 4294967290 endcidrange
    , &m);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("F", m.lookup(0x15, 2, &buf).?);
    try testing.expectEqualStrings("q", m.lookup(0x25, 2, &buf).?);
    try testing.expectEqualStrings("x", m.lookup(0x05, 1, &buf).?);
    // Lenient: a range of codes of another length.
    try testing.expectEqualStrings("x", m.lookup(0x05, 2, &buf).?);
    try testing.expectEqualStrings("C", m.lookup(0x12, 1, &buf).?);
    try testing.expect(m.lookup(0x31, 2, &buf) == null);
    try testing.expectEqual(@as(?u32, 108), m.cid(0x18, 2));
    try testing.expectEqual(@as(?u32, 209), m.cid(0x21, 2));
    try testing.expectEqual(@as(?u32, 4294967295), m.cid(0x45, 2));
    try testing.expectEqual(@as(?u32, null), m.cid(0x46, 2)); // past the CIDs
    try testing.expectEqual(@as(?u32, null), m.cid(0x18, 1));
}

test "ToUnicode CMaps with thousands of ranges" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // 20000 bfranges and 30000 codes: each code scanned every range.
    var cmap: std.ArrayList(u8) = .empty;
    try cmap.appendSlice(a, "1 begincodespacerange <0000> <FFFF> endcodespacerange\n20000 beginbfrange\n");
    for (0..20_000) |i| try cmap.print(a, "<{X:0>4}> <{X:0>4}> <0041>\n", .{ 2 * i, 2 * i + 1 });
    try cmap.appendSlice(a, "endbfrange\n");
    var page: std.ArrayList(u8) = .empty;
    try page.appendSlice(a, "BT /F1 10 Tf 72 700 Td <");
    for (0..30_000) |i| try page.print(a, "{X:0>4}", .{(2 * i + 1) % 40_000});
    try page.appendSlice(a, "> Tj ET");
    const cmap_obj = try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ cmap.items.len, cmap.items });
    const doc = try testDoc(gpa, page.items, &.{
        "<< /Type /Font /Subtype /Type0 /BaseFont /X /Encoding /Identity-H /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /DW 500 >>] /ToUnicode 6 0 R >>",
        cmap_obj,
    }, "/F1 5 0 R");
    defer doc.deinit();
    const t = try extractPage(doc, gpa, 0);
    defer gpa.free(t);
    try testing.expectEqual(@as(usize, 30_000), std.mem.count(u8, t, "B"));
}

test "font dictionaries that share a font file read it once" {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, "BT /F1 10 Tf <0001> Tj /F2 10 Tf <0001> Tj ET", &.{
        "<< /Type /Font /Subtype /Type0 /BaseFont /X /Encoding /Identity-H /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /FontDescriptor 7 0 R >>] >>",
        "<< /Type /Font /Subtype /Type0 /BaseFont /Y /Encoding /Identity-H /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /FontDescriptor 7 0 R >>] >>",
        "<< /Type /FontDescriptor /FontName /X /Flags 4 /FontFile2 8 0 R >>",
        "<< /Length 10 >>\nstream\nnot a font\nendstream",
    }, "/F1 5 0 R /F2 6 0 R");
    defer doc.deinit();
    var fonts: Fonts = .init(doc, gpa);
    defer fonts.deinit();
    for ([_]u32{ 5, 6 }) |num| _ = fonts.get((try doc.get(.{ .num = num })).asDict().?).?;
    try testing.expectEqual(@as(u32, 1), fonts.programs.count());
    try testing.expectEqual(@as(u32, 1), fonts.glyph_unicode.count());
}

test "CJK fixtures (tests/fixtures/cjk)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/cjk", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    for ([_][]const u8{ "cid-h", "cid-v", "truetype", "cff-ros" }) |name| {
        var path_buf: [32]u8 = undefined;
        const bytes = try dir.readFileAlloc(io, try std.fmt.bufPrint(&path_buf, "{s}.pdf", .{name}), gpa, .unlimited);
        defer gpa.free(bytes);
        const want = try dir.readFileAlloc(io, try std.fmt.bufPrint(&path_buf, "{s}.txt", .{name}), gpa, .unlimited);
        defer gpa.free(want);
        const doc = try Document.open(gpa, bytes, .{});
        defer doc.deinit();
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try extract(doc, gpa, null, &aw.writer);
        testing.expectEqualStrings(want, aw.written()) catch |err| {
            std.debug.print("fixture {s}\n", .{name});
            return err;
        };
    }
}

test "rotated page and form xobject" {
    const gpa = testing.allocator;
    const form = "BT /F1 12 Tf 10 10 Td (Inside) Tj ET";
    var obj_buf: [256]u8 = undefined;
    const form_obj = try std.fmt.bufPrint(&obj_buf, "<< /Type /XObject /Subtype /Form /BBox [0 0 100 100] /Matrix [1 0 0 1 50 50] /Length {d} >>\nstream\n{s}\nendstream", .{ form.len, form });
    const doc = try testDoc(gpa, "q 1 0 0 1 0 600 cm /X1 Do Q BT /F1 12 Tf 72 700 Td (Top) Tj ET", &.{
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>",
        form_obj,
    }, "/F1 5 0 R >> /XObject << /X1 6 0 R");
    defer doc.deinit();
    const t = try extractPage(doc, gpa, 0);
    defer gpa.free(t);
    try testing.expectEqualStrings("Top\nInside\n", t);
}

test "forms drawn exponentially often are cut off" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Forms 6..16 each draw the next one 8 times; 17 shows text.
    var objs: std.ArrayList([]const u8) = .empty;
    try objs.append(a, "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>");
    for (6..17) |n| {
        const body = "/X Do /X Do /X Do /X Do /X Do /X Do /X Do /X Do";
        try objs.append(a, try std.fmt.allocPrint(a, "<< /Subtype /Form /BBox [0 0 9 9] /Resources << /XObject << /X {d} 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream", .{ n + 1, body.len, body }));
    }
    const leaf = "BT /F1 12 Tf 10 10 Td (x) Tj ET";
    try objs.append(a, try std.fmt.allocPrint(a, "<< /Subtype /Form /BBox [0 0 9 9] /Resources << /Font << /F1 5 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream", .{ leaf.len, leaf }));
    const doc = try testDoc(gpa, "/X Do", objs.items, "/F1 5 0 R >> /XObject << /X 6 0 R");
    defer doc.deinit();
    const t = try extractPage(doc, gpa, 0);
    defer gpa.free(t);
    try testing.expect(std.mem.indexOfScalar(u8, t, 'x') != null);
}
