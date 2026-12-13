//! The parts of embedded font programs that text extraction reads: the
//! character maps (cmap) of TrueType/OpenType fonts, inverted to give each
//! glyph its Unicode value, and the Registry/Ordering (ROS) of CID-keyed
//! CFF fonts. Parsing is defensive: malformed data yields null, never an
//! out-of-bounds read.
const std = @import("std");
const Allocator = std.mem.Allocator;

fn be16(d: []const u8, off: usize) ?u16 {
    if (off + 2 > d.len) return null;
    return std.mem.readInt(u16, d[off..][0..2], .big);
}

fn be32(d: []const u8, off: usize) ?u32 {
    if (off + 4 > d.len) return null;
    return std.mem.readInt(u32, d[off..][0..4], .big);
}

/// The table `tag` of a TrueType/OpenType font (the first font of a
/// collection).
pub fn table(font: []const u8, tag: *const [4]u8) ?[]const u8 {
    var base: usize = 0;
    if (font.len >= 16 and std.mem.eql(u8, font[0..4], "ttcf")) base = be32(font, 12) orelse return null;
    const n = be16(font, base + 4) orelse return null;
    for (0..n) |i| {
        const rec = base + 12 + i * 16;
        if (rec + 16 > font.len) return null;
        if (!std.mem.eql(u8, font[rec..][0..4], tag)) continue;
        const off = be32(font, rec + 8).?;
        const len = be32(font, rec + 12).?;
        if (off > font.len or len > font.len - off) return null;
        return font[off..][0..len];
    }
    return null;
}

/// One subtable of a cmap table.
pub const Cmap = struct {
    data: []const u8,
    format: u16,

    /// The subtable for (platform, encoding) with a format we read
    /// (0, 4, 6, 12).
    pub fn find(cmap: []const u8, platform: u16, encoding: u16) ?Cmap {
        const n = be16(cmap, 2) orelse return null;
        for (0..n) |i| {
            const rec = 4 + i * 8;
            if (be16(cmap, rec) != platform or be16(cmap, rec + 2) != encoding) continue;
            const off = be32(cmap, rec + 4) orelse return null;
            if (off >= cmap.len) continue;
            const sub = cmap[off..];
            const format = be16(sub, 0) orelse continue;
            const len: usize = switch (format) {
                0, 4, 6 => be16(sub, 2) orelse continue,
                12 => be32(sub, 4) orelse continue,
                else => continue,
            };
            return .{ .data = sub[0..@min(len, sub.len)], .format = format };
        }
        return null;
    }

    /// Glyph id of a character code; 0 when unmapped.
    pub fn glyph(c: Cmap, code: u32) u16 {
        const d = c.data;
        switch (c.format) {
            0 => return if (code < 256 and 6 + code < d.len) d[6 + code] else 0,
            6 => {
                const first = be16(d, 6) orelse return 0;
                const count = be16(d, 8) orelse return 0;
                if (code < first or code - first >= count) return 0;
                return be16(d, 10 + (code - first) * 2) orelse 0;
            },
            4 => {
                if (code > 0xFFFF) return 0;
                const segs = (be16(d, 6) orelse return 0) / 2;
                for (0..segs) |s| {
                    const end = be16(d, 14 + s * 2) orelse return 0;
                    if (code > end) continue;
                    return segGlyph(d, segs, s, code) orelse 0;
                }
                return 0;
            },
            12 => {
                const groups = be32(d, 12) orelse return 0;
                var lo: usize = 0;
                var hi: usize = groups;
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    const g = 16 + mid * 12;
                    const start = be32(d, g) orelse return 0;
                    const end = be32(d, g + 4) orelse return 0;
                    if (code < start) {
                        hi = mid;
                    } else if (code > end) {
                        lo = mid + 1;
                    } else {
                        // A u32 sum could overflow: glyph ids past 0xFFFF are unmapped.
                        const gid = @as(u64, be32(d, g + 8) orelse return 0) + (code - start);
                        return std.math.cast(u16, gid) orelse 0;
                    }
                }
                return 0;
            },
            else => return 0,
        }
    }

    /// Format 4: glyph of `code` in segment `s` (code <= the segment end).
    fn segGlyph(d: []const u8, segs: usize, s: usize, code: u32) ?u16 {
        const start = be16(d, 16 + segs * 2 + s * 2) orelse return null;
        if (code < start) return null;
        const delta = be16(d, 16 + segs * 4 + s * 2) orelse return null;
        const ro_pos = 16 + segs * 6 + s * 2;
        const range_offset = be16(d, ro_pos) orelse return null;
        if (range_offset == 0) return @truncate(code +% delta);
        const g = be16(d, ro_pos + range_offset + (code - start) * 2) orelse return null;
        return if (g == 0) 0 else g +% delta;
    }

    /// Calls `f(ctx, code, gid)` for every mapped code (at most 0x110000).
    pub fn each(c: Cmap, ctx: anytype, comptime f: fn (@TypeOf(ctx), u32, u16) void) void {
        const d = c.data;
        switch (c.format) {
            0 => for (0..256) |code| {
                if (6 + code >= d.len) break;
                if (d[6 + code] != 0) f(ctx, @intCast(code), d[6 + code]);
            },
            6 => {
                const first = be16(d, 6) orelse return;
                const count = be16(d, 8) orelse return;
                for (0..count) |k| {
                    const g = be16(d, 10 + k * 2) orelse return;
                    if (g != 0) f(ctx, first + @as(u32, @intCast(k)), g);
                }
            },
            4 => {
                const segs = (be16(d, 6) orelse return) / 2;
                // Valid segments are disjoint, 0x10000 codes in all;
                // thousands of overlapping full-range ones took minutes.
                var budget: u32 = 0x10000;
                for (0..segs) |s| {
                    const end = be16(d, 14 + s * 2) orelse return;
                    const start = be16(d, 16 + segs * 2 + s * 2) orelse return;
                    if (start > end) continue;
                    if (end - start >= budget) return;
                    budget -= @as(u32, end - start) + 1;
                    var code: u32 = start;
                    while (code <= end) : (code += 1) {
                        if (code == 0xFFFF) break;
                        const g = segGlyph(d, segs, s, code) orelse break;
                        if (g != 0) f(ctx, code, g);
                    }
                }
            },
            12 => {
                const groups = be32(d, 12) orelse return;
                var budget: u32 = 0x110000;
                for (0..groups) |k| {
                    const g = 16 + k * 12;
                    const start = be32(d, g) orelse return;
                    const end = be32(d, g + 4) orelse return;
                    const gid = be32(d, g + 8) orelse return;
                    if (end < start or end > 0x10FFFF) continue;
                    if (end - start >= budget) return;
                    budget -= end - start + 1;
                    // Glyph ids past 0xFFFF are unmapped (and their u32 sum
                    // could overflow).
                    if (gid > 0xFFFF) continue;
                    var code = start;
                    while (code <= end) : (code += 1) {
                        const v = @as(u64, gid) + (code - start);
                        if (v > 0xFFFF) break;
                        if (v != 0) f(ctx, code, @intCast(v));
                    }
                }
            },
            else => {},
        }
    }
};

/// The font's Unicode cmap: (3,10), (0,4) or (0,6) for the full range,
/// else (3,1), else any other platform-0 subtable.
pub fn unicodeCmap(font: []const u8) ?Cmap {
    const cmap = table(font, "cmap") orelse return null;
    const order = [_][2]u16{ .{ 3, 10 }, .{ 0, 4 }, .{ 0, 6 }, .{ 3, 1 }, .{ 0, 3 }, .{ 0, 2 }, .{ 0, 1 }, .{ 0, 0 } };
    for (order) |pe| if (Cmap.find(cmap, pe[0], pe[1])) |c| return c;
    return null;
}

/// Code points that share a glyph with a better one: radicals and
/// compatibility ideographs (drawn like the unified ideograph), and
/// private use.
fn secondary(cp: u21) bool {
    return switch (cp) {
        0x2E80...0x2FDF, 0xF900...0xFAFF, 0x2F800...0x2FA1F, 0xE000...0xF8FF, 0xF0000...0x10FFFF => true,
        else => false,
    };
}

/// Glyph id -> Unicode (0 = none), from the inverted Unicode cmap. When
/// several code points share a glyph, unified ideographs win over radicals
/// and compatibility forms, then the lowest code point.
pub fn glyphUnicode(a: Allocator, font: []const u8) Allocator.Error!?[]const u21 {
    const cmap = unicodeCmap(font) orelse return null;
    var max: u16 = 0;
    cmap.each(&max, struct {
        fn f(m: *u16, _: u32, gid: u16) void {
            m.* = @max(m.*, gid);
        }
    }.f);
    if (max == 0) return null;
    const map = try a.alloc(u21, @as(usize, max) + 1);
    @memset(map, 0);
    cmap.each(map, struct {
        fn f(m: []u21, code: u32, gid: u16) void {
            if (code == 0 or code > 0x10FFFF or (code >= 0xD800 and code <= 0xDFFF)) return;
            const cp: u21 = @intCast(code);
            const old = m[gid];
            if (old == 0 or (secondary(old) and !secondary(cp)) or (secondary(old) == secondary(cp) and cp < old)) m[gid] = cp;
        }
    }.f);
    return map;
}

// CFF

const Index = struct {
    count: usize,
    off_size: u8,
    /// Offset of the offset array.
    offsets: usize,
    /// Offset of the byte before the data (CFF offsets start at 1).
    data_base: usize,
    end: usize,

    fn parse(d: []const u8, pos: usize) ?Index {
        const count = be16(d, pos) orelse return null;
        if (count == 0) return .{ .count = 0, .off_size = 0, .offsets = pos + 2, .data_base = pos + 2, .end = pos + 2 };
        if (pos + 3 > d.len) return null;
        const off_size = d[pos + 2];
        if (off_size < 1 or off_size > 4) return null;
        var ix: Index = .{ .count = count, .off_size = off_size, .offsets = pos + 3, .data_base = 0, .end = 0 };
        ix.data_base = ix.offsets + (@as(usize, count) + 1) * off_size - 1;
        ix.end = ix.data_base + (ix.offset(d, count) orelse return null);
        if (ix.end > d.len) return null;
        return ix;
    }

    fn offset(ix: Index, d: []const u8, i: usize) ?usize {
        const p = ix.offsets + i * ix.off_size;
        if (p + ix.off_size > d.len) return null;
        var v: usize = 0;
        for (d[p..][0..ix.off_size]) |b| v = v << 8 | b;
        return v;
    }

    fn get(ix: Index, d: []const u8, i: usize) ?[]const u8 {
        if (i >= ix.count) return null;
        const s = ix.data_base + (ix.offset(d, i) orelse return null);
        const e = ix.data_base + (ix.offset(d, i + 1) orelse return null);
        if (s < 1 or e < s or e > d.len) return null;
        return d[s..e];
    }
};

pub const Ros = struct { registry: []const u8, ordering: []const u8, supplement: i32 };

/// Registry, Ordering and Supplement of a CID-keyed CFF font (FontFile3
/// /CIDFontType0C), or of the CFF table of an OpenType font.
pub fn cffRos(font: []const u8) ?Ros {
    const cff = if (font.len >= 4 and std.mem.eql(u8, font[0..4], "OTTO")) table(font, "CFF ") orelse return null else font;
    if (cff.len < 4 or cff[0] != 1) return null;
    const names = Index.parse(cff, cff[2]) orelse return null;
    const top = Index.parse(cff, names.end) orelse return null;
    const strings = Index.parse(cff, top.end) orelse return null;
    const dict = top.get(cff, 0) orelse return null;
    // Top DICT: operands, then an operator; ROS is 12 30 (SID SID number).
    var ops: [48]i32 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < dict.len) {
        const b = dict[i];
        if (b <= 21) {
            var op: u16 = b;
            i += 1;
            if (b == 12) {
                if (i >= dict.len) return null;
                op = 0x0C00 | @as(u16, dict[i]);
                i += 1;
            }
            if (op == 0x0C1E) {
                if (n < 3) return null;
                return .{
                    .registry = sid(cff, strings, ops[n - 3]) orelse return null,
                    .ordering = sid(cff, strings, ops[n - 2]) orelse return null,
                    .supplement = ops[n - 1],
                };
            }
            n = 0;
            continue;
        }
        var v: i32 = 0;
        switch (b) {
            28 => {
                v = @as(i16, @bitCast(be16(dict, i + 1) orelse return null));
                i += 3;
            },
            29 => {
                v = @bitCast(be32(dict, i + 1) orelse return null);
                i += 5;
            },
            30 => { // real: nibbles up to 0xF
                i += 1;
                while (i < dict.len) : (i += 1) {
                    if (dict[i] & 0x0F == 0x0F or dict[i] >> 4 == 0x0F) break;
                }
                i += 1;
            },
            32...246 => {
                v = @as(i32, b) - 139;
                i += 1;
            },
            247...250 => {
                if (i + 1 >= dict.len) return null;
                v = (@as(i32, b) - 247) * 256 + dict[i + 1] + 108;
                i += 2;
            },
            251...254 => {
                if (i + 1 >= dict.len) return null;
                v = -(@as(i32, b) - 251) * 256 - dict[i + 1] - 108;
                i += 2;
            },
            else => return null,
        }
        if (n < ops.len) {
            ops[n] = v;
            n += 1;
        }
    }
    return null;
}

/// A CFF string by SID; the standard strings (SID < 391) never name an
/// Adobe registry or ordering, so they are not built in.
fn sid(cff: []const u8, strings: Index, v: i32) ?[]const u8 {
    if (v < 391) return null;
    return strings.get(cff, @intCast(v - 391));
}

const testing = std.testing;

/// A minimal sfnt with one cmap table holding the given subtables.
fn testFont(a: Allocator, subtables: []const struct { u16, u16, []const u8 }) ![]u8 {
    var cmap: std.ArrayList(u8) = .empty;
    defer cmap.deinit(a);
    var hdr: [4]u8 = undefined;
    std.mem.writeInt(u16, hdr[0..2], 0, .big);
    std.mem.writeInt(u16, hdr[2..4], @intCast(subtables.len), .big);
    try cmap.appendSlice(a, &hdr);
    var off: u32 = @intCast(4 + subtables.len * 8);
    for (subtables) |s| {
        var rec: [8]u8 = undefined;
        std.mem.writeInt(u16, rec[0..2], s[0], .big);
        std.mem.writeInt(u16, rec[2..4], s[1], .big);
        std.mem.writeInt(u32, rec[4..8], off, .big);
        try cmap.appendSlice(a, &rec);
        off += @intCast(s[2].len);
    }
    for (subtables) |s| try cmap.appendSlice(a, s[2]);
    var font: std.ArrayList(u8) = .empty;
    errdefer font.deinit(a);
    try font.appendSlice(a, &.{ 0, 1, 0, 0, 0, 1, 0, 16, 0, 0, 0, 0 });
    var rec: [16]u8 = @splat(0);
    @memcpy(rec[0..4], "cmap");
    std.mem.writeInt(u32, rec[8..12], 28, .big);
    std.mem.writeInt(u32, rec[12..16], @intCast(cmap.items.len), .big);
    try font.appendSlice(a, &rec);
    try font.appendSlice(a, cmap.items);
    return font.toOwnedSlice(a);
}

test "cmap formats 4 and 12, inverted" {
    const a = testing.allocator;
    // Format 4: U+4E00-4E01 -> glyphs 1-2 (delta), U+2F00 -> glyph 1
    // (range offset), and the final 0xFFFF segment.
    const f4 = [_]u8{
        0, 4, 0, 42, 0, 0, 0, 6, 0, 4, 0, 1, 0, 2, //
        0x2F, 0x00, 0x4E, 0x01, 0xFF, 0xFF, // end codes
        0, 0, // pad
        0x2F, 0x00, 0x4E, 0x00, 0xFF, 0xFF, // start codes
        0, 0, 0xB2, 0x01, 0, 1, // deltas: 0, 1 - 0x4E00, 1
        0, 6, 0, 0, 0, 0, // range offsets: first -> glyph array
        0, 1, // glyph array
    };
    // Format 12: U+20000 -> glyph 3.
    const f12 = [_]u8{ 0, 12, 0, 0, 0, 0, 0, 28, 0, 0, 0, 0, 0, 0, 0, 1, 0, 2, 0, 0, 0, 2, 0, 0, 0, 0, 0, 3 };
    const font = try testFont(a, &.{ .{ 3, 1, &f4 }, .{ 3, 10, &f12 } });
    defer a.free(font);
    const c4 = Cmap.find(table(font, "cmap").?, 3, 1).?;
    try testing.expectEqual(@as(u16, 1), c4.glyph(0x2F00));
    try testing.expectEqual(@as(u16, 1), c4.glyph(0x4E00));
    try testing.expectEqual(@as(u16, 2), c4.glyph(0x4E01));
    try testing.expectEqual(@as(u16, 0), c4.glyph(0x4E02));
    // (3,10) is preferred; it holds only U+20000.
    const map = (try glyphUnicode(a, font)).?;
    defer a.free(map);
    try testing.expectEqual(@as(usize, 4), map.len);
    try testing.expectEqual(@as(u21, 0x20000), map[3]);
    // Without (3,10): the unified ideograph wins over the Kangxi radical.
    const font4 = try testFont(a, &.{.{ 3, 1, &f4 }});
    defer a.free(font4);
    const map4 = (try glyphUnicode(a, font4)).?;
    defer a.free(map4);
    try testing.expectEqualSlices(u21, &.{ 0, 0x4E00, 0x4E01 }, map4);
}

test "overlapping format 4 segments" {
    const a = testing.allocator;
    // 4000 segments, each mapping U+0000-FFFE to themselves.
    const segs = 4000;
    var f4: std.ArrayList(u8) = .empty;
    defer f4.deinit(a);
    var hdr: [14]u8 = @splat(0);
    std.mem.writeInt(u16, hdr[0..2], 4, .big);
    std.mem.writeInt(u16, hdr[2..4], 16 + segs * 8, .big);
    std.mem.writeInt(u16, hdr[6..8], segs * 2, .big);
    try f4.appendSlice(a, &hdr);
    for (0..segs) |_| try f4.appendSlice(a, &.{ 0xFF, 0xFE }); // end codes
    try f4.appendSlice(a, &.{ 0, 0 });
    for (0..segs) |_| try f4.appendSlice(a, &.{ 0, 0 }); // start codes
    for (0..segs * 2) |_| try f4.appendSlice(a, &.{ 0, 0 }); // deltas, range offsets
    const font = try testFont(a, &.{.{ 3, 1, f4.items }});
    defer a.free(font);
    const map = (try glyphUnicode(a, font)).?;
    defer a.free(map);
    try testing.expectEqual(@as(u21, 'A'), map['A']);
}

test "format 12 glyph ids near the 32-bit limit" {
    const a = testing.allocator;
    // U+0041-0043 -> glyph 0xFFFFFFFF (+1, +2 overflow a u32), and
    // U+0100-0102 -> glyph 0xFFFE (+2 is past 0xFFFF).
    const f12 = [_]u8{
        0, 12, 0, 0, 0, 0, 0, 40, 0, 0, 0, 0, 0, 0, 0, 2, //
        0, 0, 0, 0x41, 0, 0, 0, 0x43, 0xFF, 0xFF, 0xFF, 0xFF, //
        0, 0, 1, 0,    0, 0, 1, 2,    0,    0,    0xFF, 0xFE,
    };
    const font = try testFont(a, &.{.{ 3, 10, &f12 }});
    defer a.free(font);
    const c = Cmap.find(table(font, "cmap").?, 3, 10).?;
    try testing.expectEqual(@as(u16, 0), c.glyph(0x42));
    try testing.expectEqual(@as(u16, 0), c.glyph(0x43));
    try testing.expectEqual(@as(u16, 0xFFFF), c.glyph(0x101));
    try testing.expectEqual(@as(u16, 0), c.glyph(0x102));
    const map = (try glyphUnicode(a, font)).?;
    defer a.free(map);
    try testing.expectEqual(@as(usize, 0x10000), map.len);
    try testing.expectEqual(@as(u21, 0x100), map[0xFFFE]);
    try testing.expectEqual(@as(u21, 0x101), map[0xFFFF]);
}

test "CFF ROS" {
    // Header, Name INDEX ["F"], Top DICT INDEX [391 392 2 ROS],
    // String INDEX ["Adobe", "Japan1"].
    const header = [_]u8{ 1, 0, 4, 1 };
    const name_index = [_]u8{ 0, 1, 1, 1, 2, 'F' };
    const top_dict_index = [_]u8{ 0, 1, 1, 1, 10, 0x1C, 0x01, 0x87, 0x1C, 0x01, 0x88, 141, 12, 30 };
    const string_index = [_]u8{ 0, 2, 1, 1, 6, 12 } ++ "AdobeJapan1".*;
    const cff = header ++ name_index ++ top_dict_index ++ string_index;
    const ros = cffRos(&cff).?;
    try testing.expectEqualStrings("Adobe", ros.registry);
    try testing.expectEqualStrings("Japan1", ros.ordering);
    try testing.expectEqual(@as(i32, 2), ros.supplement);
    try testing.expect(cffRos(cff[0..20]) == null);
}
