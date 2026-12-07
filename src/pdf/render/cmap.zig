//! Encoding CMaps for composite (Type0) fonts: character codes -> CIDs.
//!
//! Parses embedded CMap streams (codespacerange, cidrange, cidchar,
//! usecmap of another embedded or predefined CMap, /WMode) and provides
//! Identity-H/V. Other predefined CMaps (the Adobe CJK collections) are
//! not built in: they fall back to two-byte codes used as CIDs, except the
//! Unicode ones (UniXXX-UCS2/UTF16), whose codes are reported as Unicode
//! so TrueType fonts can map them through their own cmap.
const std = @import("std");
const Allocator = std.mem.Allocator;
const lexer = @import("../lexer.zig");

pub const Range = struct { lo: u32, hi: u32, len: u8 };
const CidRange = struct { lo: u32, hi: u32, len: u8, cid: u32 };

pub const Code = struct { code: u32, len: u8 };

pub const CMap = struct {
    codespace: []const Range = &.{},
    ranges: []const CidRange = &.{},
    /// Identity mapping (code == CID).
    identity: bool = false,
    /// A predefined CMap we do not have the data for.
    unknown: bool = false,
    /// Codes are Unicode values (UniXXX-UCS2 / UTF16 CMaps).
    unicode: bool = false,
    vertical: bool = false,

    pub const identity_h: CMap = .{ .codespace = &two_byte, .identity = true };
    pub const identity_v: CMap = .{ .codespace = &two_byte, .identity = true, .vertical = true };
    const two_byte = [_]Range{.{ .lo = 0, .hi = 0xFFFF, .len = 2 }};

    /// Read the next code at `bytes[pos.*..]`.
    pub fn next(m: *const CMap, bytes: []const u8, pos: *usize) ?Code {
        const rest = bytes[pos.*..];
        if (rest.len == 0) return null;
        var n: u8 = 1;
        while (n <= 4 and n <= rest.len) : (n += 1) {
            const c = beCode(rest[0..n]);
            for (m.codespace) |r| {
                if (r.len == n and c >= r.lo and c <= r.hi) {
                    pos.* += n;
                    return .{ .code = c, .len = n };
                }
            }
        }
        // No codespace matches: consume the shortest code length (at least 1).
        var best: u8 = 4;
        for (m.codespace) |r| best = @min(best, r.len);
        if (m.codespace.len == 0) best = 2;
        const take: u8 = @intCast(@min(best, rest.len));
        pos.* += take;
        return .{ .code = beCode(rest[0..take]), .len = take };
    }

    pub fn cid(m: *const CMap, c: Code) u32 {
        if (m.identity or m.unknown or m.unicode) return c.code;
        // Ranges are sorted by lo; later definitions win, so search all.
        var result: ?u32 = null;
        for (m.ranges) |r| {
            if (r.len == c.len and c.code >= r.lo and c.code <= r.hi) result = r.cid + (c.code - r.lo);
        }
        return result orelse 0;
    }
};

fn beCode(b: []const u8) u32 {
    var v: u32 = 0;
    for (b) |x| v = (v << 8) | x;
    return v;
}

/// A predefined CMap by name.
pub fn predefined(name: []const u8) CMap {
    if (std.mem.eql(u8, name, "Identity-H")) return CMap.identity_h;
    if (std.mem.eql(u8, name, "Identity-V")) return CMap.identity_v;
    const vertical = std.mem.endsWith(u8, name, "-V");
    const unicode = std.mem.startsWith(u8, name, "Uni") and (std.mem.indexOf(u8, name, "UCS2") != null or std.mem.indexOf(u8, name, "UTF16") != null);
    return .{ .codespace = &CMap.two_byte, .unknown = !unicode, .unicode = unicode, .vertical = vertical };
}

/// Parse an embedded CMap stream. `resolveUse` returns the CMap named by
/// `usecmap` (or null).
pub fn parse(arena: Allocator, data: []const u8, used: ?*const CMap) Allocator.Error!CMap {
    var codespace: std.ArrayList(Range) = .empty;
    var ranges: std.ArrayList(CidRange) = .empty;
    var m: CMap = .{};
    if (used) |u| {
        try codespace.appendSlice(arena, u.codespace);
        try ranges.appendSlice(arena, u.ranges);
        m.identity = u.identity and u.ranges.len == 0;
        m.unicode = u.unicode;
        m.vertical = u.vertical;
    }
    var lx = lexer.Lexer.init(arena, data);
    var prev: [3]lexer.Token = .{ .eof, .eof, .eof };
    var count: usize = 0;
    while (true) {
        const t = lx.next() catch break;
        if (t == .eof) break;
        count += 1;
        if (count > 4_000_000) break;
        if (t == .keyword) {
            const kw = t.keyword;
            if (std.mem.eql(u8, kw, "begincodespacerange")) {
                while (true) {
                    const a = lx.next() catch break;
                    if (a == .keyword or a == .eof) break;
                    const b = lx.next() catch break;
                    const sa = strBytes(a) orelse continue;
                    const sb = strBytes(b) orelse continue;
                    if (sa.len == 0 or sa.len > 4 or sa.len != sb.len) continue;
                    try codespace.append(arena, .{ .lo = beCode(sa), .hi = beCode(sb), .len = @intCast(sa.len) });
                }
                m.identity = false;
            } else if (std.mem.eql(u8, kw, "begincidrange")) {
                while (true) {
                    const a = lx.next() catch break;
                    if (a == .keyword or a == .eof) break;
                    const b = lx.next() catch break;
                    const c = lx.next() catch break;
                    const sa = strBytes(a) orelse continue;
                    const sb = strBytes(b) orelse continue;
                    if (sa.len == 0 or sa.len > 4) continue;
                    const v = intOf(c) orelse continue;
                    try ranges.append(arena, .{ .lo = beCode(sa), .hi = beCode(sb), .len = @intCast(sa.len), .cid = v });
                }
            } else if (std.mem.eql(u8, kw, "begincidchar")) {
                while (true) {
                    const a = lx.next() catch break;
                    if (a == .keyword or a == .eof) break;
                    const c = lx.next() catch break;
                    const sa = strBytes(a) orelse continue;
                    if (sa.len == 0 or sa.len > 4) continue;
                    const v = intOf(c) orelse continue;
                    const code = beCode(sa);
                    try ranges.append(arena, .{ .lo = code, .hi = code, .len = @intCast(sa.len), .cid = v });
                }
            } else if (std.mem.eql(u8, kw, "def")) {
                // /WMode 1 def
                if (prev[1] == .name and std.mem.eql(u8, prev[1].name, "WMode")) {
                    if (intOf(prev[2])) |v| m.vertical = v == 1;
                }
            } else if (std.mem.eql(u8, kw, "usecmap")) {
                if (prev[2] == .name and used == null) {
                    const p = predefined(prev[2].name);
                    if (codespace.items.len == 0) try codespace.appendSlice(arena, p.codespace);
                    if (p.identity and ranges.items.len == 0) m.identity = true;
                    m.unicode = p.unicode;
                    m.unknown = p.unknown and ranges.items.len == 0;
                }
            }
        }
        prev = .{ prev[1], prev[2], t };
    }
    if (codespace.items.len == 0) try codespace.appendSlice(arena, &CMap.two_byte);
    if (ranges.items.len > 0) {
        m.identity = false;
        m.unknown = false;
    }
    m.codespace = codespace.items;
    m.ranges = ranges.items;
    return m;
}

fn strBytes(t: lexer.Token) ?[]const u8 {
    return switch (t) {
        .string, .hex_string => |s| s,
        else => null,
    };
}

fn intOf(t: lexer.Token) ?u32 {
    return switch (t) {
        .integer => |v| if (v >= 0 and v <= std.math.maxInt(u32)) @intCast(v) else null,
        else => null,
    };
}

test "parse an embedded cmap" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src =
        \\/CIDInit /ProcSet findresource begin 12 dict begin begincmap
        \\/WMode 0 def
        \\2 begincodespacerange <00> <80> <8140> <FFFF> endcodespacerange
        \\2 begincidrange <20> <7e> 1 <8140> <817e> 633 endcidrange
        \\1 begincidchar <8150> 9999 endcidchar
        \\endcmap
    ;
    const m = try parse(arena.allocator(), src, null);
    var pos: usize = 0;
    const bytes = "A\x81\x41\x81\x50";
    const c1 = m.next(bytes, &pos).?;
    try std.testing.expectEqual(@as(u8, 1), c1.len);
    try std.testing.expectEqual(@as(u32, 34), m.cid(c1));
    const c2 = m.next(bytes, &pos).?;
    try std.testing.expectEqual(@as(u32, 634), m.cid(c2));
    const c3 = m.next(bytes, &pos).?;
    try std.testing.expectEqual(@as(u32, 9999), m.cid(c3));
    try std.testing.expect(m.next(bytes, &pos) == null);
    var p2: usize = 0;
    try std.testing.expectEqual(@as(u32, 0x4142), CMap.identity_h.cid(CMap.identity_h.next("AB", &p2).?));
}
