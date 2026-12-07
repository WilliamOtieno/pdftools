//! Built-in CJK tables for text extraction from fonts without a ToUnicode
//! CMap: CID -> Unicode for the Adobe-Japan1, Adobe-GB1, Adobe-CNS1 and
//! Adobe-Korea1 character collections, and the predefined CMaps of
//! ISO 32000-1 table 118 (character code -> CID).
//!
//! scripts/gen_cjk_tables.py derives them from Adobe's mapping-resources-pdf
//! and cmap-resources (BSD-3-Clause, see cjk/LICENSE) into compressed
//! tables (cjk/tables.bin, ~110 KB). Each table is decompressed on first
//! use only, and then kept for the life of the process, shared by every
//! document and thread.
const std = @import("std");
const filters = @import("filters.zig");
const index = @import("cjk/index.zig");

const tables = @embedFile("cjk/tables.bin");

/// Decoded tables live as long as the process.
const table_allocator = std.heap.page_allocator;

pub const Collection = enum(u8) {
    japan1,
    gb1,
    cns1,
    korea1,

    /// The collection named by a CIDSystemInfo or CFF ROS (registry "Adobe").
    pub fn fromOrdering(registry: []const u8, ordering: []const u8) ?Collection {
        if (!std.mem.eql(u8, registry, "Adobe")) return null;
        const map = [_]struct { []const u8, Collection }{
            .{ "Japan1", .japan1 }, .{ "GB1", .gb1 }, .{ "CNS1", .cns1 }, .{ "Korea1", .korea1 },
        };
        for (map) |m| if (std.mem.eql(u8, ordering, m[0])) return m[1];
        return null;
    }

    /// The collection of an Adobe-*-UCS2 CID -> Unicode CMap name, which
    /// some ToUnicode streams name in `usecmap`.
    pub fn fromUcs2Name(name: []const u8) ?Collection {
        const map = [_]struct { []const u8, Collection }{
            .{ "Adobe-Japan1-UCS2", .japan1 }, .{ "Adobe-GB1-UCS2", .gb1 }, .{ "Adobe-CNS1-UCS2", .cns1 }, .{ "Adobe-Korea1-UCS2", .korea1 },
        };
        for (map) |m| if (std.mem.eql(u8, name, m[0])) return m[1];
        return null;
    }
};

// Decoding

fn inflate(chunk: index.Chunk) ?[]u8 {
    const end = @as(usize, chunk.offset) + chunk.len;
    if (end > tables.len) return null;
    const raw = filters.flateDecode(table_allocator, tables[chunk.offset..end]) catch return null;
    if (raw.len != chunk.raw_len) {
        table_allocator.free(raw);
        return null;
    }
    return raw;
}

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn varint64(r: *Reader) error{Corrupt}!u64 {
        var v: u64 = 0;
        var shift: u6 = 0;
        while (r.pos < r.data.len) {
            const b = r.data[r.pos];
            r.pos += 1;
            v |= @as(u64, b & 0x7F) << shift;
            if (b < 0x80) return v;
            if (shift >= 35) return error.Corrupt;
            shift += 7;
        }
        return error.Corrupt;
    }

    fn varint(r: *Reader) error{Corrupt}!u32 {
        return std.math.cast(u32, try r.varint64()) orelse error.Corrupt;
    }

    /// Zigzag-encoded signed value.
    fn signed(r: *Reader) error{Corrupt}!i64 {
        return unzigzag(try r.varint64());
    }
};

fn unzigzag(v: u64) i64 {
    const half: i64 = @intCast(v >> 1);
    return if (v & 1 == 0) half else -half - 1;
}

fn addSigned(base: u32, delta: i64) error{Corrupt}!u32 {
    return std.math.cast(u32, @as(i64, base) + delta) orelse error.Corrupt;
}

// CID -> Unicode

const CidTable = struct {
    /// Per CID: 0 = no mapping, a code point below 0x110000, or
    /// `seq_flag | offset << 5 | len` for a sequence in `seqs`.
    map: []const u32,
    seqs: []const u21,

    const seq_flag: u32 = 1 << 31;

    fn decode(raw: []const u8) (error{Corrupt} || std.mem.Allocator.Error)!*CidTable {
        var r: Reader = .{ .data = raw };
        const n = try r.varint();
        if (n > 0x10000) return error.Corrupt;
        const map = try table_allocator.alloc(u32, n);
        errdefer table_allocator.free(map);
        var seqs: std.ArrayList(u21) = .empty;
        defer seqs.deinit(table_allocator);
        var prev: u32 = 0;
        for (map) |*e| {
            const tag = try r.varint();
            switch (tag) {
                0 => e.* = 0,
                1 => {
                    const len = try r.varint();
                    if (len == 0 or len > 31) return error.Corrupt;
                    e.* = seq_flag | @as(u32, @intCast(seqs.items.len)) << 5 | len;
                    for (0..len) |_| {
                        const cp = try r.varint();
                        if (cp > 0x10FFFF) return error.Corrupt;
                        try seqs.append(table_allocator, @intCast(cp));
                    }
                },
                else => {
                    prev = try addSigned(prev, unzigzag(tag - 2));
                    if (prev == 0 or prev > 0x10FFFF) return error.Corrupt;
                    e.* = prev;
                },
            }
        }
        const t = try table_allocator.create(CidTable);
        t.* = .{ .map = map, .seqs = try seqs.toOwnedSlice(table_allocator) };
        return t;
    }

    fn destroy(t: *CidTable) void {
        table_allocator.free(t.map);
        table_allocator.free(t.seqs);
        table_allocator.destroy(t);
    }
};

var cid_tables: [index.cid_to_unicode.len]std.atomic.Value(?*const CidTable) = @splat(.init(null));

fn cidTable(c: Collection) ?*const CidTable {
    const slot = &cid_tables[@backingInt(c)];
    if (slot.load(.acquire)) |t| return t;
    const raw = inflate(index.cid_to_unicode[@backingInt(c)]) orelse return null;
    defer table_allocator.free(raw);
    const t = CidTable.decode(raw) catch return null;
    // Another thread may have decoded it meanwhile: keep the first one.
    if (slot.cmpxchgStrong(null, t, .acq_rel, .acquire)) |other| {
        t.destroy();
        return other;
    }
    return t;
}

/// Unicode (UTF-8, written to `buf`) of a CID in a collection; null when
/// the CID has none. The first call for a collection decodes its table.
pub fn cidToUnicode(c: Collection, cid: u32, buf: []u8) ?[]const u8 {
    const t = cidTable(c) orelse return null;
    if (cid >= t.map.len) return null;
    const e = t.map[cid];
    if (e == 0) return null;
    var w: usize = 0;
    if (e & CidTable.seq_flag == 0) {
        w = std.unicode.utf8Encode(@intCast(e), buf) catch return null;
    } else {
        const off = (e & ~CidTable.seq_flag) >> 5;
        const len = e & 31;
        if (off + len > t.seqs.len) return null;
        for (t.seqs[off..][0..len]) |cp| {
            if (w + 4 > buf.len) break;
            w += std.unicode.utf8Encode(cp, buf[w..]) catch 0;
        }
    }
    return buf[0..w];
}

// Predefined CMaps

const CodeRange = struct { lo: u32, hi: u32, len: u8 };
const CidRange = struct { lo: u32, hi: u32, cid: u32, len: u8 };

/// A predefined CMap: character codes (1-4 bytes) -> CIDs.
pub const CMap = struct {
    info: *const index.CMap,
    codespace: []const CodeRange,
    /// Sorted by byte length, then code; not overlapping.
    ranges: []const CidRange,
    parent: ?*const CMap,

    pub fn collection(m: *const CMap) Collection {
        return @fromBackingInt(@intCast(@backingInt(m.info.collection)));
    }

    /// Vertical writing mode (a -V CMap).
    pub fn vertical(m: *const CMap) bool {
        return m.info.vertical;
    }

    /// A Unicode CMap (UniXX-UCS2/UTF16): codes are UTF-16, and `cid`
    /// maps only the codes that do not stand for their own Unicode value
    /// (vertical and half-width forms).
    pub fn unicode(m: *const CMap) bool {
        return m.info.unicode;
    }

    /// Byte length of the code starting at `bytes[0]`, per the codespace
    /// ranges (compared byte by byte); the shortest range length when none
    /// matches.
    pub fn codeLength(m: *const CMap, bytes: []const u8) u8 {
        var n: u8 = 1;
        while (n <= 4 and n <= bytes.len) : (n += 1) {
            for (m.codespace) |r| {
                if (r.len != n) continue;
                var ok = true;
                for (0..n) |i| {
                    const shift: u5 = @intCast((n - 1 - i) * 8);
                    const b = bytes[i];
                    if (b < @as(u8, @truncate(r.lo >> shift)) or b > @as(u8, @truncate(r.hi >> shift))) {
                        ok = false;
                        break;
                    }
                }
                if (ok) return n;
            }
        }
        var best: u8 = 4;
        for (m.codespace) |r| best = @min(best, r.len);
        return @intCast(@max(1, @min(best, bytes.len)));
    }

    /// CID of a code of `len` bytes; null when neither this CMap nor the
    /// ones it builds on map it.
    pub fn cid(m: *const CMap, code: u32, len: u8) ?u32 {
        var cur: ?*const CMap = m;
        while (cur) |c| : (cur = c.parent) {
            // Last range starting at or before (len, code).
            var lo: usize = 0;
            var hi: usize = c.ranges.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const r = c.ranges[mid];
                if (r.len < len or (r.len == len and r.lo <= code)) lo = mid + 1 else hi = mid;
            }
            if (lo > 0) {
                const r = c.ranges[lo - 1];
                if (r.len == len and code <= r.hi) return r.cid + (code - r.lo);
            }
        }
        return null;
    }

    fn decode(info: *const index.CMap, raw: []const u8, parent: ?*const CMap) (error{Corrupt} || std.mem.Allocator.Error)!*CMap {
        var r: Reader = .{ .data = raw };
        const ncs = try r.varint();
        if (ncs > 64) return error.Corrupt;
        const codespace = try table_allocator.alloc(CodeRange, ncs);
        errdefer table_allocator.free(codespace);
        for (codespace) |*c| {
            const len = try r.varint();
            if (len == 0 or len > 4) return error.Corrupt;
            c.* = .{ .len = @intCast(len), .lo = try r.varint(), .hi = try r.varint() };
        }
        const nr = try r.varint();
        if (nr > 0x40000) return error.Corrupt;
        const ranges = try table_allocator.alloc(CidRange, nr);
        errdefer table_allocator.free(ranges);
        var prev_hi: u32 = 0;
        var prev_end: u32 = 0;
        for (ranges) |*c| {
            const len = try r.varint();
            if (len == 0 or len > 4) return error.Corrupt;
            const lo = try addSigned(prev_hi, try r.signed());
            const span = try r.varint();
            const hi = std.math.add(u32, lo, span) catch return error.Corrupt;
            const first = try addSigned(prev_end, try r.signed());
            c.* = .{ .len = @intCast(len), .lo = lo, .hi = hi, .cid = first };
            prev_hi = hi;
            prev_end = std.math.add(u32, first, span) catch return error.Corrupt;
        }
        const m = try table_allocator.create(CMap);
        m.* = .{ .info = info, .codespace = codespace, .ranges = ranges, .parent = parent };
        return m;
    }

    fn destroy(m: *CMap) void {
        table_allocator.free(m.codespace);
        table_allocator.free(m.ranges);
        table_allocator.destroy(m);
    }
};

var cmap_cache: [index.cmaps.len]std.atomic.Value(?*const CMap) = @splat(.init(null));

fn loadCMap(i: usize, depth: usize) ?*const CMap {
    const slot = &cmap_cache[i];
    if (slot.load(.acquire)) |m| return m;
    const info = &index.cmaps[i];
    const parent: ?*const CMap = if (info.parent) |p| blk: {
        if (depth >= 4) return null;
        break :blk loadCMap(p, depth + 1) orelse return null;
    } else null;
    const raw = inflate(info.chunk) orelse return null;
    defer table_allocator.free(raw);
    const m = CMap.decode(info, raw, parent) catch return null;
    if (slot.cmpxchgStrong(null, m, .acq_rel, .acquire)) |other| {
        m.destroy();
        return other;
    }
    return m;
}

/// The predefined CMap called `name` (e.g. 90ms-RKSJ-H, UniGB-UTF16-V),
/// decoded on first use; null for unknown names and Identity-H/V.
pub fn findCMap(name: []const u8) ?*const CMap {
    for (index.cmaps, 0..) |info, i| {
        if (std.mem.eql(u8, info.name, name)) return loadCMap(i, 0);
    }
    return null;
}

const testing = std.testing;

test "every table decodes" {
    var buf: [64]u8 = undefined;
    inline for (.{ Collection.japan1, Collection.gb1, Collection.cns1, Collection.korea1 }) |c| {
        try testing.expect(cidTable(c) != null);
        // CID 34 is "A" in every collection.
        try testing.expectEqualStrings("A", cidToUnicode(c, 34, &buf).?);
    }
    for (index.cmaps) |info| {
        const m = findCMap(info.name) orelse {
            std.debug.print("cannot decode {s}\n", .{info.name});
            return error.TestUnexpectedResult;
        };
        try testing.expect(m.codespace.len > 0);
        // Ranges must be sorted and disjoint for the binary search.
        for (1..@max(1, m.ranges.len)) |i| {
            const r = m.ranges[i];
            const p = m.ranges[i - 1];
            try testing.expect(r.len > p.len or (r.len == p.len and r.lo > p.hi));
        }
    }
    try testing.expect(findCMap("Identity-H") == null);
}

test "CID to Unicode" {
    var buf: [64]u8 = undefined;
    // Japan1: hiragana a, the kanji for "day", the vertical ideographic comma.
    try testing.expectEqualStrings("\u{3042}", cidToUnicode(.japan1, 843, &buf).?);
    try testing.expectEqualStrings("\u{65E5}", cidToUnicode(.japan1, 3284, &buf).?);
    try testing.expectEqualStrings("\u{FE11}", cidToUnicode(.japan1, 7887, &buf).?);
    // GB1: zhong; CNS1: zhong; Korea1: the syllable ga.
    try testing.expectEqualStrings("\u{4E2D}", cidToUnicode(.gb1, 4559, &buf).?);
    try testing.expectEqualStrings("\u{4E2D}", cidToUnicode(.cns1, 661, &buf).?);
    try testing.expectEqualStrings("\u{AC00}", cidToUnicode(.korea1, 1086, &buf).?);
    try testing.expect(cidToUnicode(.japan1, 0, &buf) == null);
    try testing.expect(cidToUnicode(.japan1, 1_000_000, &buf) == null);
}

test "predefined CMaps" {
    // Shift-JIS: "A" is one byte, hiragana a (82 A0) two.
    const sjis = findCMap("90ms-RKSJ-H").?;
    try testing.expectEqual(Collection.japan1, sjis.collection());
    try testing.expect(!sjis.vertical());
    try testing.expectEqual(@as(u8, 1), sjis.codeLength("A\x82"));
    try testing.expectEqual(@as(u8, 2), sjis.codeLength("\x82\xA0"));
    try testing.expectEqual(@as(?u32, 843), sjis.cid(0x82A0, 2));
    // The vertical variant sends the ideographic comma (81 41) to its vertical form.
    const sjis_v = findCMap("90ms-RKSJ-V").?;
    try testing.expect(sjis_v.vertical());
    try testing.expectEqual(@as(?u32, 7887), sjis_v.cid(0x8141, 2));
    try testing.expectEqual(@as(?u32, 843), sjis_v.cid(0x82A0, 2));
    // GBK: zhong is D6 D0.
    try testing.expectEqual(@as(?u32, 4559), findCMap("GBK-EUC-H").?.cid(0xD6D0, 2));
    // Unicode CMaps map only the forms that differ.
    const uni = findCMap("UniJIS-UTF16-V").?;
    try testing.expect(uni.unicode());
    try testing.expectEqual(@as(?u32, 7887), uni.cid(0x3001, 2));
    try testing.expectEqual(@as(?u32, null), uni.cid(0x3042, 2));
    try testing.expectEqual(@as(u8, 4), uni.codeLength("\xD8\x40\xDC\x0B"));
}
