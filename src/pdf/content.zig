//! Content stream parsing: a generic operator iterator.
//!
//!   var it = content.Iterator.init(arena, bytes);
//!   while (try it.next()) |op| {
//!       // op.name: "Tj", "cm", "BI", ...; op.operands: []const Object
//!   }
//!
//! Operands are full `Object`s (numbers, strings, names, arrays, dicts,
//! booleans, null). Inline images (`BI <dict> ID <data> EI`) are returned as
//! a single operator named "BI" with `inline_image` set. Allocation (arrays,
//! dicts, escaped strings) goes to the allocator given to `init`; use an
//! arena. The operand slice is only valid until the next call to `next`.
//! `start` and `end` give each operator's bytes in the stream, operands
//! included, so that content can be rewritten one operator at a time.
const std = @import("std");
const Allocator = std.mem.Allocator;
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const Object = object.Object;
const Dict = object.Dict;
const Array = object.Array;

pub const InlineImage = struct {
    dict: *Dict,
    /// Raw (still encoded) image data between ID and EI.
    data: []const u8,
};

pub const Op = struct {
    name: []const u8,
    operands: []const Object,
    inline_image: ?InlineImage = null,
    /// Byte range of the operator in the stream: from its first operand
    /// (or the operator itself) to the end of the operator (after `EI` for
    /// an inline image).
    start: usize = 0,
    end: usize = 0,

    pub fn is(op: Op, name: []const u8) bool {
        return std.mem.eql(u8, op.name, name);
    }

    /// Operand `i` as a number (0 when missing or not a number).
    pub fn num(op: Op, i: usize) f64 {
        if (i >= op.operands.len) return 0;
        return op.operands[i].asNumber() orelse 0;
    }

    /// The last `n` operands as numbers, or null if there are fewer or some are not numbers.
    pub fn nums(op: Op, comptime n: usize) ?[n]f64 {
        if (op.operands.len < n) return null;
        const base = op.operands.len - n;
        var out: [n]f64 = undefined;
        for (0..n) |i| out[i] = op.operands[base + i].asNumber() orelse return null;
        return out;
    }
};

pub const Error = lexer.Error;

const max_depth = 32;

pub const Iterator = struct {
    lex: lexer.Lexer,
    alloc: Allocator,
    operands: std.ArrayList(Object) = .empty,

    pub fn init(alloc: Allocator, data: []const u8) Iterator {
        return .{ .lex = lexer.Lexer.init(alloc, data), .alloc = alloc };
    }

    pub fn deinit(it: *Iterator) void {
        it.operands.deinit(it.alloc);
    }

    /// Next operator, or null at the end of the stream.
    pub fn next(it: *Iterator) Error!?Op {
        it.operands.clearRetainingCapacity();
        var start = it.lex.pos;
        while (true) {
            if (it.operands.items.len == 0) {
                it.lex.skipWhitespace();
                start = it.lex.pos;
            }
            const t = try it.lex.next();
            switch (t) {
                .eof => {
                    // Trailing operands without an operator are dropped.
                    return null;
                },
                .keyword => |kw| {
                    if (std.mem.eql(u8, kw, "true")) {
                        try it.push(.{ .boolean = true });
                    } else if (std.mem.eql(u8, kw, "false")) {
                        try it.push(.{ .boolean = false });
                    } else if (std.mem.eql(u8, kw, "null")) {
                        try it.push(.null);
                    } else if (std.mem.eql(u8, kw, "BI")) {
                        const img = try it.readInlineImage();
                        return .{ .name = kw, .operands = it.operands.items, .inline_image = img, .start = start, .end = it.lex.pos };
                    } else {
                        return .{ .name = kw, .operands = it.operands.items, .start = start, .end = it.lex.pos };
                    }
                },
                else => try it.push(try it.objectFrom(t, 0)),
            }
        }
    }

    fn push(it: *Iterator, o: Object) Error!void {
        // Guard against garbage streams accumulating huge operand lists.
        if (it.operands.items.len >= 4096) it.operands.clearRetainingCapacity();
        try it.operands.append(it.alloc, o);
    }

    fn objectFrom(it: *Iterator, t: lexer.Token, depth: usize) Error!Object {
        return switch (t) {
            .integer => |v| .{ .integer = v },
            .real => |v| .{ .real = v },
            .string => |s| .{ .string = .{ .bytes = s } },
            .hex_string => |s| .{ .string = .{ .bytes = s, .hex = true } },
            .name => |n| .{ .name = n },
            .keyword => |kw| if (std.mem.eql(u8, kw, "true"))
                Object{ .boolean = true }
            else if (std.mem.eql(u8, kw, "false"))
                Object{ .boolean = false }
            else
                Object.null,
            .array_begin => it.readArray(depth + 1),
            .dict_begin => it.readDict(depth + 1),
            else => .null, // stray ] >> { } : ignored
        };
    }

    fn readArray(it: *Iterator, depth: usize) Error!Object {
        const arr = try it.alloc.create(Array);
        arr.* = .empty;
        while (true) {
            const save = it.lex.pos;
            const t = try it.lex.next();
            switch (t) {
                .eof, .array_end => break,
                .keyword => |kw| {
                    // An operator inside an array means the array was never
                    // closed: stop here and let the operator be read again.
                    if (!std.mem.eql(u8, kw, "true") and !std.mem.eql(u8, kw, "false") and !std.mem.eql(u8, kw, "null")) {
                        it.lex.pos = save;
                        break;
                    }
                    try arr.append(it.alloc, try it.objectFrom(t, depth));
                },
                else => {
                    if (depth > max_depth) continue;
                    try arr.append(it.alloc, try it.objectFrom(t, depth));
                },
            }
        }
        return .{ .array = arr };
    }

    fn readDict(it: *Iterator, depth: usize) Error!Object {
        const d = try Dict.create(it.alloc);
        while (true) {
            const save = it.lex.pos;
            const t = try it.lex.next();
            switch (t) {
                .eof, .dict_end => break,
                .name => |key| {
                    const save2 = it.lex.pos;
                    const vt = try it.lex.next();
                    if (vt == .dict_end or vt == .eof) break;
                    if (vt == .keyword and !isConstKeyword(vt.keyword)) {
                        it.lex.pos = save2;
                        break;
                    }
                    if (depth <= max_depth) try d.put(it.alloc, key, try it.objectFrom(vt, depth));
                },
                .keyword => |kw| {
                    if (!isConstKeyword(kw)) {
                        it.lex.pos = save;
                        break;
                    }
                },
                else => {}, // junk key
            }
        }
        return .{ .dict = d };
    }

    fn isConstKeyword(kw: []const u8) bool {
        return std.mem.eql(u8, kw, "true") or std.mem.eql(u8, kw, "false") or std.mem.eql(u8, kw, "null");
    }

    /// After `BI`: read the dictionary up to `ID`, then the binary data up to `EI`.
    fn readInlineImage(it: *Iterator) Error!InlineImage {
        const d = try Dict.create(it.alloc);
        while (true) {
            const t = try it.lex.next();
            switch (t) {
                .eof => return .{ .dict = d, .data = "" },
                .keyword => |kw| {
                    if (std.mem.eql(u8, kw, "ID")) break;
                    if (std.mem.eql(u8, kw, "EI")) return .{ .dict = d, .data = "" };
                },
                .name => |key| {
                    const vt = try it.lex.next();
                    if (vt == .keyword and std.mem.eql(u8, vt.keyword, "ID")) break;
                    try d.put(it.alloc, key, try it.objectFrom(vt, 1));
                },
                else => {},
            }
        }
        const data = it.lex.data;
        var start = it.lex.pos;
        // Exactly one whitespace byte separates ID from the data (CRLF tolerated).
        if (start < data.len and object.isWhitespace(data[start])) {
            if (data[start] == '\r' and start + 1 < data.len and data[start + 1] == '\n') start += 1;
            start += 1;
        }
        // Unfiltered images have a computable size: trust it when EI follows.
        if (inlineImageSize(d)) |size| {
            const end = start + size;
            if (end <= data.len) {
                var p = end;
                while (p < data.len and object.isWhitespace(data[p])) p += 1;
                if (p + 2 <= data.len and data[p] == 'E' and data[p + 1] == 'I' and
                    (p + 2 == data.len or !object.isRegularChar(data[p + 2])))
                {
                    it.lex.pos = p + 2;
                    return .{ .dict = d, .data = data[start..end] };
                }
            }
        }
        // Otherwise scan for "EI" delimited by whitespace and followed by
        // something that looks like content-stream text.
        var p = start;
        while (p + 1 < data.len) : (p += 1) {
            if (data[p] != 'E' or data[p + 1] != 'I') continue;
            if (p > start and !object.isWhitespace(data[p - 1])) continue;
            const after = p + 2;
            if (after < data.len and !object.isWhitespace(data[after])) continue;
            if (!looksLikeOperators(data[@min(after, data.len)..])) continue;
            var end = p;
            if (end > start and object.isWhitespace(data[end - 1])) end -= 1;
            it.lex.pos = after;
            return .{ .dict = d, .data = data[start..end] };
        }
        it.lex.pos = data.len;
        return .{ .dict = d, .data = data[start..] };
    }
};

/// Heuristic: the bytes after a candidate EI are printable ASCII.
fn looksLikeOperators(rest: []const u8) bool {
    const n = @min(rest.len, 48);
    for (rest[0..n]) |c| {
        if (c >= 0x7F) return false;
        if (c < 0x20 and !object.isWhitespace(c)) return false;
    }
    return true;
}

fn get2(d: *const Dict, short: []const u8, long: []const u8) ?Object {
    return d.get(short) orelse d.get(long);
}

/// Byte size of an unfiltered inline image, when it can be computed.
pub fn inlineImageSize(d: *const Dict) ?usize {
    if (get2(d, "F", "Filter")) |f| {
        switch (f) {
            .null => {},
            .array => |a| if (a.items.len != 0) return null,
            else => return null,
        }
    }
    const w = (get2(d, "W", "Width") orelse return null).asInt() orelse return null;
    const h = (get2(d, "H", "Height") orelse return null).asInt() orelse return null;
    if (w <= 0 or h <= 0 or w > 1 << 16 or h > 1 << 16) return null;
    const is_mask = if (get2(d, "IM", "ImageMask")) |v| v.asBool() orelse false else false;
    var bpc: i64 = 1;
    var comps: i64 = 1;
    if (!is_mask) {
        bpc = (get2(d, "BPC", "BitsPerComponent") orelse return null).asInt() orelse return null;
        const cs = get2(d, "CS", "ColorSpace") orelse return null;
        comps = switch (cs) {
            .name => |n| if (std.mem.eql(u8, n, "G") or std.mem.eql(u8, n, "DeviceGray") or std.mem.eql(u8, n, "I") or std.mem.eql(u8, n, "Indexed"))
                1
            else if (std.mem.eql(u8, n, "RGB") or std.mem.eql(u8, n, "DeviceRGB"))
                3
            else if (std.mem.eql(u8, n, "CMYK") or std.mem.eql(u8, n, "DeviceCMYK"))
                4
            else
                return null,
            .array => |a| blk: {
                if (a.items.len == 0) return null;
                const n = a.items[0].asName() orelse return null;
                if (std.mem.eql(u8, n, "I") or std.mem.eql(u8, n, "Indexed")) break :blk 1;
                return null;
            },
            else => return null,
        };
        if (bpc != 1 and bpc != 2 and bpc != 4 and bpc != 8 and bpc != 16) return null;
    }
    const row: usize = @intCast(@divTrunc(w * comps * bpc + 7, 8));
    return row * @as(usize, @intCast(h));
}

test "content iterator basic operators" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src = "q 1 0 0 1 72 700 cm BT /F1 12 Tf [(Hel) -250 (lo)] TJ (a\\)b) Tj /Span <</MCID 3>> BDC ET Q";
    var it = Iterator.init(arena.allocator(), src);
    const expect = [_][]const u8{ "q", "cm", "BT", "Tf", "TJ", "Tj", "BDC", "ET", "Q" };
    var i: usize = 0;
    while (try it.next()) |op| : (i += 1) {
        try std.testing.expectEqualStrings(expect[i], op.name);
        if (op.is("cm")) try std.testing.expectEqual([6]f64{ 1, 0, 0, 1, 72, 700 }, op.nums(6).?);
        if (op.is("TJ")) {
            const arr = op.operands[0].asArray().?;
            try std.testing.expectEqual(@as(usize, 3), arr.items.len);
            try std.testing.expectEqualStrings("lo", arr.items[2].asString().?);
        }
        if (op.is("Tj")) try std.testing.expectEqualStrings("a)b", op.operands[0].asString().?);
        if (op.is("BDC")) try std.testing.expectEqual(@as(i64, 3), op.operands[1].asDict().?.getInt("MCID").?);
    }
    try std.testing.expectEqual(expect.len, i);
}

test "content iterator byte ranges" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src = " q % note\n 1 0 0 1 72 700 cm\nBT [(a) 2 (b)] TJ ET BI /W 1 /H 1 /CS /G /BPC 8 ID x EI Q";
    var it = Iterator.init(arena.allocator(), src);
    const expect = [_][]const u8{ "q", "1 0 0 1 72 700 cm", "BT", "[(a) 2 (b)] TJ", "ET", "BI /W 1 /H 1 /CS /G /BPC 8 ID x EI", "Q" };
    var i: usize = 0;
    while (try it.next()) |op| : (i += 1) {
        try std.testing.expectEqualStrings(expect[i], src[op.start..op.end]);
    }
    try std.testing.expectEqual(expect.len, i);
}

test "content iterator inline images" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Unfiltered: 2x2 gray 8-bit = 4 bytes, containing "EI" bytes.
    const src = "q BI /W 2 /H 2 /CS /G /BPC 8 ID EI\x00\xff EI Q " ++
        "BI /W 4 /H 4 /F /AHx /CS /RGB /BPC 8 ID 0a0b EI\n(x) Tj";
    var it = Iterator.init(arena.allocator(), src);
    try std.testing.expectEqualStrings("q", (try it.next()).?.name);
    const bi = (try it.next()).?;
    try std.testing.expectEqualStrings("BI", bi.name);
    try std.testing.expectEqualStrings("EI\x00\xff", bi.inline_image.?.data);
    try std.testing.expectEqualStrings("Q", (try it.next()).?.name);
    const bi2 = (try it.next()).?;
    try std.testing.expectEqualStrings("0a0b", bi2.inline_image.?.data);
    const tj = (try it.next()).?;
    try std.testing.expectEqualStrings("Tj", tj.name);
    try std.testing.expectEqualStrings("x", tj.operands[0].asString().?);
    try std.testing.expect((try it.next()) == null);
}
