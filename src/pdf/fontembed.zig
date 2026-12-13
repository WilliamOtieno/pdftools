//! PDF fonts for the text xfapages.zig draws: each font program glyphs
//! were drawn with (xfafont.zig) becomes a Type 0 font with the
//! Identity-H encoding, two-byte codes that are CIDs, and a ToUnicode CMap
//! that gives each code its character, so that any Unicode text can be
//! drawn and extracted again.
//!
//! A font file the PDF already holds is used as it is: a TrueType
//! program becomes a CIDFontType2 drawn by glyph id, a CID-keyed CFF
//! program a CIDFontType0 drawn by its CIDs. Other programs (the bundled
//! fonts, Type 1 and name-keyed CFF fonts) are embedded as a subset: a
//! CID-keyed CFF font (FontFile3 /CIDFontType0C) holding only the glyphs
//! drawn, their outlines written as Type 2 charstrings (TrueType
//! quadratic curves become cubic ones).
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const object = @import("object.zig");
const Object = object.Object;
const Dict = object.Dict;
const Ref = object.Ref;
const xfafont = @import("xfafont.zig");
const geom = @import("render/geom.zig");
const Source = xfafont.Source;

pub const Error = document.Error;

/// Glyphs one embedded font holds, at most (CIDs are two bytes).
const max_glyphs = 65535;
/// Coordinates of a charstring stay within this (font units).
const max_unit = 32000;

/// A glyph as drawn: the font it is in and its CID.
pub const Use = struct { out: *Out, cid: u16 };

pub const Out = struct {
    src: *Source,
    /// The Type 0 font (written by `Embedder.finish`).
    ref: Ref,
    /// Number for resource names.
    index: usize,
    /// Subset fonts: CIDs by glyph key and character.
    cids: std.AutoHashMapUnmanaged(u64, u16) = .empty,
    /// Subset fonts: glyphs by CID - 1. Reused fonts: by use.
    glyphs: std.ArrayList(Glyph) = .empty,
    /// Reused fonts: the CIDs drawn.
    used: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Subset fonts full: later glyphs are drawn as CID 0.
    full: bool = false,
};

const Glyph = struct { cid: u32, key: u32, cp: u21, adv: f64, missing: bool };

pub const Embedder = struct {
    doc: *Document,
    a: Allocator,
    outs: std.AutoHashMapUnmanaged(*Source, *Out) = .empty,
    list: std.ArrayList(*Out) = .empty,

    /// The font and CID that draw glyph `g` showing character `cp`.
    pub fn use(e: *Embedder, g: xfafont.Glyph, typed: u21) Error!Use {
        const src = g.src.?;
        // ToUnicode gives what the glyph shows (alpha for "a" in Symbol).
        const cp = src.shownChar(g.key, typed);
        const gop = try e.outs.getOrPut(e.a, src);
        if (!gop.found_existing) {
            const o = try e.a.create(Out);
            o.* = .{ .src = src, .ref = try e.doc.add(.null), .index = e.list.items.len };
            gop.value_ptr.* = o;
            try e.list.append(e.a, o);
        }
        const o = gop.value_ptr.*;
        switch (src.reuse) {
            .none => {
                const k = (@as(u64, g.key) << 21) | cp;
                if (o.cids.get(k)) |c| return .{ .out = o, .cid = c };
                if (o.glyphs.items.len >= max_glyphs - 1) {
                    o.full = true;
                    return .{ .out = o, .cid = 0 };
                }
                const c: u16 = @intCast(o.glyphs.items.len + 1);
                try o.glyphs.append(e.a, .{ .cid = c, .key = g.key, .cp = cp, .adv = g.adv, .missing = g.missing });
                try o.cids.put(e.a, k, c);
                return .{ .out = o, .cid = c };
            },
            .truetype, .cid_cff => {
                const c32 = if (src.reuse == .truetype) g.key else src.cid(g.key);
                const c: u16 = if (c32 > 0xFFFF) 0 else @intCast(c32);
                const u = try o.used.getOrPut(e.a, c);
                if (!u.found_existing) try o.glyphs.append(e.a, .{ .cid = c, .key = g.key, .cp = cp, .adv = g.adv, .missing = g.missing });
                return .{ .out = o, .cid = c };
            },
        }
    }

    /// Write the fonts used.
    pub fn finish(e: *Embedder) Error!void {
        for (e.list.items) |o| try e.write(o);
    }

    fn write(e: *Embedder, o: *Out) Error!void {
        const doc = e.doc;
        const a = doc.allocator();
        const src = o.src;
        // A reused program keeps its font's name (subset tag and all); the
        // name is copied, as the source lives only as long as the layout.
        const base = switch (src.reuse) {
            .none => try subsetName(a, src.name, o.glyphs.items),
            else => try a.dupe(u8, (if (src.dict) |d| try doc.getName(d, "BaseFont") else null) orelse src.name),
        };

        const cidfont = try Dict.create(a);
        try cidfont.put(a, "Type", .{ .name = "Font" });
        try cidfont.put(a, "BaseFont", .{ .name = base });
        try cidfont.put(a, "W", try widths(a, o.glyphs.items));
        try cidfont.put(a, "DW", .{ .integer = 0 });
        switch (src.reuse) {
            .none => {
                try cidfont.put(a, "Subtype", .{ .name = "CIDFontType0" });
                try cidfont.put(a, "CIDSystemInfo", try identityInfo(a));
                const program = try e.subsetProgram(o, base);
                const fd = try e.descriptor(base, src);
                const sd = try Dict.create(a);
                try sd.put(a, "Subtype", .{ .name = "CIDFontType0C" });
                try fd.put(a, "FontFile3", .{ .ref = try doc.addStream(sd, program) });
                try cidfont.put(a, "FontDescriptor", .{ .ref = try doc.add(.{ .dict = fd }) });
            },
            .truetype => {
                try cidfont.put(a, "Subtype", .{ .name = "CIDFontType2" });
                try cidfont.put(a, "CIDSystemInfo", try identityInfo(a));
                try cidfont.put(a, "CIDToGIDMap", .{ .name = "Identity" });
                try cidfont.put(a, "FontDescriptor", .{ .ref = try doc.add(.{ .dict = try e.reusedDescriptor(base, src) }) });
            },
            .cid_cff => {
                try cidfont.put(a, "Subtype", .{ .name = "CIDFontType0" });
                var info = try identityInfo(a);
                if (try originalCidFont(doc, src)) |orig| if (orig.get("CIDSystemInfo")) |csi| {
                    info = try object.clone(a, csi);
                };
                try cidfont.put(a, "CIDSystemInfo", info);
                try cidfont.put(a, "FontDescriptor", .{ .ref = try doc.add(.{ .dict = try e.reusedDescriptor(base, src) }) });
            },
        }

        const t0 = try Dict.create(a);
        try t0.put(a, "Type", .{ .name = "Font" });
        try t0.put(a, "Subtype", .{ .name = "Type0" });
        try t0.put(a, "BaseFont", .{ .name = base });
        try t0.put(a, "Encoding", .{ .name = "Identity-H" });
        try t0.put(a, "DescendantFonts", try Object.newArray(a, &.{.{ .ref = try doc.add(.{ .dict = cidfont }) }}));
        try t0.put(a, "ToUnicode", .{ .ref = try doc.addStream(null, try toUnicode(a, o.glyphs.items)) });
        try doc.set(o.ref, .{ .dict = t0 });
    }

    fn descriptor(e: *Embedder, base: []const u8, src: *const Source) Error!*Dict {
        const a = e.doc.allocator();
        const fd = try Dict.create(a);
        try fd.put(a, "Type", .{ .name = "FontDescriptor" });
        try fd.put(a, "FontName", .{ .name = base });
        var flags: i64 = 4;
        if (src.class == .fixed) flags |= 1;
        if (src.class == .serif) flags |= 2;
        if (src.italic or src.italic_angle != 0) flags |= 64;
        try fd.put(a, "Flags", .{ .integer = flags });
        try fd.put(a, "FontBBox", try Object.rect(a, .{ r(src.bbox[0] * 1000), r(src.bbox[1] * 1000), r(src.bbox[2] * 1000), r(src.bbox[3] * 1000) }));
        try fd.put(a, "ItalicAngle", Object.num(src.italic_angle));
        try fd.put(a, "Ascent", Object.num(r(src.ascent * 1000)));
        try fd.put(a, "Descent", Object.num(r(-src.descent * 1000)));
        try fd.put(a, "CapHeight", Object.num(r(src.cap_height * 1000)));
        try fd.put(a, "StemV", .{ .integer = if (src.bold) 140 else 80 });
        return fd;
    }

    /// A copy of the original font's descriptor (its font file included),
    /// named as the new font.
    fn reusedDescriptor(e: *Embedder, base: []const u8, src: *const Source) Error!*Dict {
        const a = e.doc.allocator();
        const orig = src.descriptor orelse return e.descriptor(base, src);
        const fd = try object.cloneDict(a, orig);
        try fd.put(a, "FontName", .{ .name = base });
        _ = fd.remove("CIDSet");
        _ = fd.remove("CharSet");
        return fd;
    }

    /// The CFF program of a subset font: the missing-glyph box, then the
    /// glyphs drawn in CID order.
    fn subsetProgram(e: *Embedder, o: *const Out, base: []const u8) Error![]u8 {
        const a = e.a;
        const src = o.src;
        const glyphs = try a.alloc(CffGlyph, o.glyphs.items.len + 1);
        const nd = src.notdef();
        glyphs[0] = .{ .path = try e.glyphPath(src, nd), .width = src.advance(nd) };
        for (o.glyphs.items, glyphs[1..]) |g, *out| {
            const key = if (g.missing) nd else g.key;
            out.* = .{ .path = try e.glyphPath(src, key), .width = g.adv };
        }
        return cidCff(e.doc.allocator(), base, glyphs);
    }

    fn glyphPath(e: *Embedder, src: *const Source, key: u32) Error!?*geom.Path {
        const p = try e.a.create(geom.Path);
        p.* = .init(e.a);
        if (!try src.outline(key, p)) return null;
        return p;
    }
};

fn r(v: f64) f64 {
    return @round(v);
}

fn identityInfo(a: Allocator) Error!Object {
    const d = try Dict.create(a);
    try d.put(a, "Registry", .{ .string = .{ .bytes = "Adobe" } });
    try d.put(a, "Ordering", .{ .string = .{ .bytes = "Identity" } });
    try d.put(a, "Supplement", .{ .integer = 0 });
    return .{ .dict = d };
}

fn originalCidFont(doc: *Document, src: *const Source) Error!?*Dict {
    const d = src.dict orelse return null;
    const arr = (try doc.getArray(d, "DescendantFonts")) orelse return null;
    if (arr.items.len == 0) return null;
    return doc.resolveDict(arr.items[0]);
}

/// "ABCDEF+Name": six letters from the glyphs it holds.
fn subsetName(a: Allocator, name: []const u8, glyphs: []const Glyph) Error![]const u8 {
    var h = std.hash.Wyhash.init(0x5846_4120);
    h.update(name);
    for (glyphs) |g| h.update(std.mem.asBytes(&g.key));
    var v = h.final();
    var tag: [6]u8 = undefined;
    for (&tag) |*c| {
        c.* = 'A' + @as(u8, @intCast(v % 26));
        v /= 26;
    }
    var clean: std.ArrayList(u8) = .empty;
    for (name[0..@min(name.len, 100)]) |c| if (object.isRegularChar(c) and c > ' ' and c < 0x7F and c != '#') try clean.append(a, c);
    return std.fmt.allocPrint(a, "{s}+{s}", .{ &tag, clean.items });
}

/// /W: each CID drawn with its width (1/1000 em), runs of consecutive CIDs together.
fn widths(a: Allocator, glyphs: []const Glyph) Error!Object {
    const sorted = try a.dupe(Glyph, glyphs);
    std.mem.sort(Glyph, sorted, {}, struct {
        fn lt(_: void, x: Glyph, y: Glyph) bool {
            return x.cid < y.cid;
        }
    }.lt);
    const out = try a.create(object.Array);
    out.* = .empty;
    var i: usize = 0;
    while (i < sorted.len) {
        var j = i + 1;
        while (j < sorted.len and sorted[j].cid == sorted[j - 1].cid + 1) j += 1;
        const run = try a.create(object.Array);
        run.* = .empty;
        for (sorted[i..j]) |g| try run.append(a, Object.num(@round(g.adv * 1000 * 100) / 100));
        try out.append(a, .{ .integer = sorted[i].cid });
        try out.append(a, .{ .array = run });
        i = j;
    }
    return .{ .array = out };
}

/// The ToUnicode CMap: each CID drawn to its character.
pub fn toUnicode(a: Allocator, glyphs: []const Glyph) Error![]u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    const out = &w.writer;
    const p = struct {
        fn f(wr: *std.Io.Writer, comptime fmt: []const u8, args: anytype) Error!void {
            wr.print(fmt, args) catch return error.OutOfMemory;
        }
    }.f;
    try p(out, "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n" ++
        "/CMapName /Adobe-Identity-UCS def\n/CMapType 2 def\n1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n", .{});
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var list: std.ArrayList(Glyph) = .empty;
    for (glyphs) |g| {
        if (g.cp == 0 or g.cid > 0xFFFF) continue;
        if ((try seen.getOrPut(a, g.cid)).found_existing) continue;
        try list.append(a, g);
    }
    var i: usize = 0;
    while (i < list.items.len) : (i += 100) {
        const chunk = list.items[i..@min(i + 100, list.items.len)];
        try p(out, "{d} beginbfchar\n", .{chunk.len});
        for (chunk) |g| {
            var units: [2]u16 = undefined;
            const n: usize = if (g.cp >= 0x10000) blk: {
                const v = g.cp - 0x10000;
                units = .{ @intCast(0xD800 + (v >> 10)), @intCast(0xDC00 + (v & 0x3FF)) };
                break :blk 2;
            } else blk: {
                units[0] = @intCast(g.cp);
                break :blk 1;
            };
            try p(out, "<{X:0>4}> <", .{g.cid});
            for (units[0..n]) |u| try p(out, "{X:0>4}", .{u});
            try p(out, ">\n", .{});
        }
        try p(out, "endbfchar\n", .{});
    }
    try p(out, "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n", .{});
    return w.written();
}

// CFF

pub const CffGlyph = struct {
    /// Outline in em units, y up; null for an empty glyph.
    path: ?*const geom.Path,
    /// Advance width, em.
    width: f64,
};

/// A CID-keyed CFF font (ROS Adobe-Identity-0) of `glyphs`, glyph i
/// being CID i; glyph 0 is the missing-glyph box.
pub fn cidCff(a: Allocator, name: []const u8, glyphs: []const CffGlyph) Error![]u8 {
    var bbox: [4]f64 = .{ std.math.inf(f64), std.math.inf(f64), -std.math.inf(f64), -std.math.inf(f64) };
    var strings: std.ArrayList([]const u8) = .empty;
    for (glyphs) |g| try strings.append(a, try charstring(a, g, &bbox));
    if (!(bbox[2] >= bbox[0])) bbox = .{ 0, 0, 0, 0 };
    const n = glyphs.len;

    // Pieces whose sizes do not depend on offsets.
    const font_name = name[0..@min(name.len, 120)];
    const name_index = try index(a, &.{font_name});
    const string_index = try index(a, &.{ "Adobe", "Identity" });
    const gsubrs = [_]u8{ 0, 0 };
    var charset: std.ArrayList(u8) = .empty;
    if (n > 1) {
        try charset.append(a, 2);
        try be16(a, &charset, 1);
        try be16(a, &charset, @intCast(n - 2));
    } else try charset.append(a, 0);
    var fdselect: std.ArrayList(u8) = .empty;
    try fdselect.append(a, 3);
    try be16(a, &fdselect, 1);
    try be16(a, &fdselect, 0);
    try fdselect.append(a, 0);
    try be16(a, &fdselect, @intCast(n));
    const cs_index = try index(a, strings.items);
    var private: std.ArrayList(u8) = .empty;
    try dictInt(a, &private, 0);
    try private.append(a, 20); // defaultWidthX
    try dictInt(a, &private, 0);
    try private.append(a, 21); // nominalWidthX

    // The top DICT has fixed-size offsets, so its size is known first.
    const top_len = (try topDict(a, n, bbox, 0, 0, 0, 0)).len;
    const top_index_len = 2 + 1 + 2 + top_len;
    const charset_off = 4 + name_index.len + top_index_len + string_index.len + gsubrs.len;
    const fdselect_off = charset_off + charset.items.len;
    const cs_off = fdselect_off + fdselect.items.len;
    const fdarray_off = cs_off + cs_index.len;
    // Font DICT: Private (size, offset), fixed-size too.
    const fd_len = 11;
    const fdarray_len = 2 + 1 + 2 + fd_len;
    const private_off = fdarray_off + fdarray_len;
    var fdict: std.ArrayList(u8) = .empty;
    try dictInt5(a, &fdict, @intCast(private.items.len));
    try dictInt5(a, &fdict, @intCast(private_off));
    try fdict.append(a, 18);
    std.debug.assert(fdict.items.len == fd_len);
    const fdarray = try index(a, &.{fdict.items});
    const top = try topDict(a, n, bbox, charset_off, fdselect_off, fdarray_off, cs_off);
    const top_index = try index(a, &.{top});
    std.debug.assert(top_index.len == top_index_len);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, &.{ 1, 0, 4, 4 });
    try out.appendSlice(a, name_index);
    try out.appendSlice(a, top_index);
    try out.appendSlice(a, string_index);
    try out.appendSlice(a, &gsubrs);
    try out.appendSlice(a, charset.items);
    try out.appendSlice(a, fdselect.items);
    try out.appendSlice(a, cs_index);
    try out.appendSlice(a, fdarray);
    try out.appendSlice(a, private.items);
    return out.items;
}

fn topDict(a: Allocator, n: usize, bbox: [4]f64, charset: usize, fdselect: usize, fdarray: usize, cs: usize) Error![]u8 {
    var d: std.ArrayList(u8) = .empty;
    // ROS: Adobe Identity 0 (SIDs 391, 392: the first strings after the standard ones).
    try dictInt(a, &d, 391);
    try dictInt(a, &d, 392);
    try dictInt(a, &d, 0);
    try d.appendSlice(a, &.{ 12, 30 });
    try dictInt5(a, &d, @intCast(n));
    try d.appendSlice(a, &.{ 12, 34 }); // CIDCount
    for (bbox) |v| try dictInt5(a, &d, @intFromFloat(std.math.clamp(@round(v * 1000), -max_unit, max_unit)));
    try d.append(a, 5); // FontBBox
    try dictInt5(a, &d, @intCast(charset));
    try d.append(a, 15);
    try dictInt5(a, &d, @intCast(fdselect));
    try d.appendSlice(a, &.{ 12, 37 });
    try dictInt5(a, &d, @intCast(fdarray));
    try d.appendSlice(a, &.{ 12, 36 });
    try dictInt5(a, &d, @intCast(cs));
    try d.append(a, 17);
    return d.items;
}

fn be16(a: Allocator, out: *std.ArrayList(u8), v: u16) Error!void {
    try out.appendSlice(a, &.{ @intCast(v >> 8), @intCast(v & 0xFF) });
}

/// A CFF INDEX of `items`.
fn index(a: Allocator, items: []const []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try be16(a, &out, @intCast(items.len));
    if (items.len == 0) return out.items;
    var total: usize = 1;
    for (items) |it| total += it.len;
    const off_size: u8 = if (total <= 0xFF) 1 else if (total <= 0xFFFF) 2 else if (total <= 0xFFFFFF) 3 else 4;
    try out.append(a, off_size);
    var off: usize = 1;
    for (0..items.len + 1) |i| {
        var k: u8 = off_size;
        while (k > 0) : (k -= 1) try out.append(a, @intCast((off >> @intCast((k - 1) * 8)) & 0xFF));
        if (i < items.len) off += items[i].len;
    }
    for (items) |it| try out.appendSlice(a, it);
    return out.items;
}

fn dictInt(a: Allocator, out: *std.ArrayList(u8), v: i32) Error!void {
    if (v >= -107 and v <= 107) {
        try out.append(a, @intCast(v + 139));
    } else if (v >= 108 and v <= 1131) {
        const u: u32 = @intCast(v - 108);
        try out.appendSlice(a, &.{ @intCast((u >> 8) + 247), @intCast(u & 0xFF) });
    } else if (v >= -1131 and v <= -108) {
        const u: u32 = @intCast(-v - 108);
        try out.appendSlice(a, &.{ @intCast((u >> 8) + 251), @intCast(u & 0xFF) });
    } else try dictInt5(a, out, v);
}

fn dictInt5(a: Allocator, out: *std.ArrayList(u8), v: i32) Error!void {
    const u: u32 = @bitCast(v);
    try out.appendSlice(a, &.{ 29, @intCast(u >> 24), @intCast((u >> 16) & 0xFF), @intCast((u >> 8) & 0xFF), @intCast(u & 0xFF) });
}

fn csNum(a: Allocator, out: *std.ArrayList(u8), v: i32) Error!void {
    if (v >= -107 and v <= 107) {
        try out.append(a, @intCast(v + 139));
    } else if (v >= 108 and v <= 1131) {
        const u: u32 = @intCast(v - 108);
        try out.appendSlice(a, &.{ @intCast((u >> 8) + 247), @intCast(u & 0xFF) });
    } else if (v >= -1131 and v <= -108) {
        const u: u32 = @intCast(-v - 108);
        try out.appendSlice(a, &.{ @intCast((u >> 8) + 251), @intCast(u & 0xFF) });
    } else {
        const s: i16 = @intCast(std.math.clamp(v, -32768, 32767));
        const u: u16 = @bitCast(s);
        try out.appendSlice(a, &.{ 28, @intCast(u >> 8), @intCast(u & 0xFF) });
    }
}

/// Font units (1/1000 em) of an em coordinate.
fn unit(v: f64) i32 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v * 1000), -max_unit, max_unit));
}

const Pen = struct {
    a: Allocator,
    out: *std.ArrayList(u8),
    x: i32 = 0,
    y: i32 = 0,
    /// The advance width goes before the first operator.
    width: ?i32,
    open: bool = false,
    bbox: *[4]f64,

    fn widthFirst(p: *Pen) Error!void {
        if (p.width) |w| try csNum(p.a, p.out, w);
        p.width = null;
    }

    fn track(p: *Pen, x: i32, y: i32) void {
        const fx: f64 = @floatFromInt(x);
        const fy: f64 = @floatFromInt(y);
        p.bbox[0] = @min(p.bbox[0], fx / 1000);
        p.bbox[1] = @min(p.bbox[1], fy / 1000);
        p.bbox[2] = @max(p.bbox[2], fx / 1000);
        p.bbox[3] = @max(p.bbox[3], fy / 1000);
    }

    fn move(p: *Pen, x: i32, y: i32) Error!void {
        try p.widthFirst();
        try csNum(p.a, p.out, x - p.x);
        try csNum(p.a, p.out, y - p.y);
        try p.out.append(p.a, 21); // rmoveto
        p.x = x;
        p.y = y;
        p.open = true;
        p.track(x, y);
    }

    fn line(p: *Pen, x: i32, y: i32) Error!void {
        try csNum(p.a, p.out, x - p.x);
        try csNum(p.a, p.out, y - p.y);
        try p.out.append(p.a, 5); // rlineto
        p.x = x;
        p.y = y;
        p.track(x, y);
    }

    fn curve(p: *Pen, x1: i32, y1: i32, x2: i32, y2: i32, x3: i32, y3: i32) Error!void {
        try csNum(p.a, p.out, x1 - p.x);
        try csNum(p.a, p.out, y1 - p.y);
        try csNum(p.a, p.out, x2 - x1);
        try csNum(p.a, p.out, y2 - y1);
        try csNum(p.a, p.out, x3 - x2);
        try csNum(p.a, p.out, y3 - y2);
        try p.out.append(p.a, 8); // rrcurveto
        p.x = x3;
        p.y = y3;
        p.track(x1, y1);
        p.track(x2, y2);
        p.track(x3, y3);
    }
};

/// The Type 2 charstring of a glyph.
fn charstring(a: Allocator, g: CffGlyph, bbox: *[4]f64) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var pen: Pen = .{ .a = a, .out = &out, .width = unit(g.width), .bbox = bbox };
    if (g.path) |path| {
        const pts = path.points.items;
        var pi: usize = 0;
        var start: [2]i32 = .{ 0, 0 };
        var cur: [2]f64 = .{ 0, 0 };
        var closed = true;
        for (path.verbs.items) |verb| {
            const need = verb.pointCount();
            if (pi + need > pts.len) break;
            switch (verb) {
                .move => {
                    const x = unit(pts[pi].x);
                    const y = unit(pts[pi].y);
                    try pen.move(x, y);
                    start = .{ x, y };
                    cur = .{ pts[pi].x, pts[pi].y };
                    closed = false;
                },
                .close => {
                    closed = true;
                    cur = .{ @as(f64, @floatFromInt(start[0])) / 1000, @as(f64, @floatFromInt(start[1])) / 1000 };
                },
                else => {
                    if (!pen.open or closed) {
                        // A segment after closepath starts at the subpath's start.
                        try pen.move(start[0], start[1]);
                        closed = false;
                    }
                    switch (verb) {
                        .line => {
                            try pen.line(unit(pts[pi].x), unit(pts[pi].y));
                            cur = .{ pts[pi].x, pts[pi].y };
                        },
                        .quad => {
                            const q = pts[pi];
                            const e = pts[pi + 1];
                            const c1x = cur[0] + 2.0 / 3.0 * (q.x - cur[0]);
                            const c1y = cur[1] + 2.0 / 3.0 * (q.y - cur[1]);
                            const c2x = e.x + 2.0 / 3.0 * (q.x - e.x);
                            const c2y = e.y + 2.0 / 3.0 * (q.y - e.y);
                            try pen.curve(unit(c1x), unit(c1y), unit(c2x), unit(c2y), unit(e.x), unit(e.y));
                            cur = .{ e.x, e.y };
                        },
                        .cubic => {
                            const c1 = pts[pi];
                            const c2 = pts[pi + 1];
                            const e = pts[pi + 2];
                            try pen.curve(unit(c1.x), unit(c1.y), unit(c2.x), unit(c2.y), unit(e.x), unit(e.y));
                            cur = .{ e.x, e.y };
                        },
                        else => {},
                    }
                },
            }
            pi += need;
        }
    }
    try pen.widthFirst();
    try out.append(a, 14); // endchar
    return out.items;
}

// Tests

const testing = std.testing;
const cff = @import("render/cff.zig");

test "a CID-keyed CFF font of outlines reads back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var square: geom.Path = .init(a);
    try square.moveTo(0.1, 0);
    try square.lineTo(0.6, 0);
    try square.lineTo(0.6, 0.5);
    try square.lineTo(0.1, 0.5);
    try square.close();
    var bowl: geom.Path = .init(a);
    try bowl.moveTo(0, 0);
    try bowl.quadTo(0.25, 0.7, 0.5, 0);
    try bowl.curveTo(0.4, -0.1, 0.1, -0.1, 0, 0);
    try bowl.close();
    const glyphs = [_]CffGlyph{ .{ .path = null, .width = 0.5 }, .{ .path = &square, .width = 0.7 }, .{ .path = &bowl, .width = 0.55 } };
    const data = try cidCff(a, "ABCDEF+Test", &glyphs);
    var f = try cff.Font.parse(testing.allocator, data);
    defer f.deinit();
    try testing.expect(f.is_cid);
    try testing.expectEqual(@as(u32, 3), f.num_glyphs);
    try testing.expectEqual(@as(?u16, 2), f.gidForCid(2));
    try testing.expectApproxEqAbs(@as(f64, 0.7), f.advanceWidth(1).?, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.55), f.advanceWidth(2).?, 1e-9);
    var p: geom.Path = .init(a);
    try f.glyphPath(1, &p);
    try testing.expectEqual(@as(usize, 4), p.points.items.len - 1 + 1 - 0);
    try testing.expectApproxEqAbs(@as(f64, 0.6), p.points.items[1].x, 1e-9);
    var q: geom.Path = .init(a);
    try f.glyphPath(2, &q);
    // The quadratic curve became a cubic one through the same end points.
    var cubics: usize = 0;
    for (q.verbs.items) |v| if (v == .cubic) {
        cubics += 1;
    };
    try testing.expectEqual(@as(usize, 2), cubics);
}

test "ToUnicode CMap" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const glyphs = [_]Glyph{
        .{ .cid = 1, .key = 5, .cp = 'A', .adv = 0.6, .missing = false },
        .{ .cid = 2, .key = 9, .cp = 0x1F600, .adv = 1, .missing = false },
    };
    const cm = try toUnicode(arena.allocator(), &glyphs);
    try testing.expect(std.mem.indexOf(u8, cm, "<0001> <0041>") != null);
    try testing.expect(std.mem.indexOf(u8, cm, "<0002> <D83DDE00>") != null);
}
