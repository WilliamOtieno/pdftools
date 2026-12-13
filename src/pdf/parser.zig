//! Builds `Object`s from the token stream, including indirect objects and
//! streams. Tolerant of the usual real-world damage (bad /Length, missing
//! endobj, truncated dictionaries).

const std = @import("std");
const Allocator = std.mem.Allocator;
const obj = @import("object.zig");
const lexer = @import("lexer.zig");
const Object = obj.Object;
const Ref = obj.Ref;
const Lexer = lexer.Lexer;
const Token = lexer.Token;

pub const Error = lexer.Error || error{NestingTooDeep};

pub const LengthResolver = struct {
    ctx: *anyopaque,
    resolveFn: *const fn (ctx: *anyopaque, r: Ref) ?i64,
};

/// Where the next "endstream" is, remembered across parsers of the same
/// data: streams with a wrong /Length are found by scanning for it, and
/// rescanning to the end of a file for each of many such streams took
/// quadratic time.
pub const EndstreamCache = struct {
    /// The first "endstream" at or after `from` is at `at` (null: none).
    from: usize = std.math.maxInt(usize),
    at: ?usize = null,

    pub fn find(c: *EndstreamCache, data: []const u8, start: usize) ?usize {
        if (start >= c.from and (c.at == null or start <= c.at.?)) return c.at;
        const r = if (start < c.from)
            // Only the part before the remembered range is new.
            std.mem.indexOfPos(u8, data[0..@min(data.len, c.from +| "endstream".len - 1)], start, "endstream") orelse c.at
        else
            std.mem.indexOfPos(u8, data, start, "endstream");
        c.* = .{ .from = start, .at = r };
        return r;
    }
};

pub const IndirectObject = struct {
    ref: Ref,
    object: Object,
};

const max_depth = 512;

pub const Parser = struct {
    lex: Lexer,
    alloc: Allocator,
    length_resolver: ?LengthResolver = null,
    endstream_cache: ?*EndstreamCache = null,

    pub fn init(alloc: Allocator, data: []const u8) Parser {
        return .{ .lex = Lexer.init(alloc, data), .alloc = alloc };
    }

    pub fn initAt(alloc: Allocator, data: []const u8, pos: usize) Parser {
        var p = init(alloc, data);
        p.lex.pos = pos;
        return p;
    }

    pub fn parseObject(p: *Parser) Error!Object {
        const t = try p.lex.next();
        return p.objectFromToken(t, 0);
    }

    fn parseObjectDepth(p: *Parser, depth: usize) Error!Object {
        const t = try p.lex.next();
        return p.objectFromToken(t, depth);
    }

    pub fn objectFromToken(p: *Parser, t: Token, depth: usize) Error!Object {
        if (depth > max_depth) return error.NestingTooDeep;
        return switch (t) {
            .eof => error.UnexpectedEof,
            .integer => |i| blk: {
                // Possible "num gen R" reference.
                const save = p.lex.pos;
                const t2 = try p.lex.next();
                if (t2 == .integer and i >= 0 and t2.integer >= 0 and t2.integer <= 65535) {
                    const t3 = try p.lex.next();
                    if (t3.isKeyword("R")) {
                        break :blk .{ .ref = .{ .num = @intCast(@min(i, std.math.maxInt(u32))), .gen = @intCast(t2.integer) } };
                    }
                }
                p.lex.pos = save;
                break :blk .{ .integer = i };
            },
            .real => |r| .{ .real = r },
            .string => |s| .{ .string = .{ .bytes = s } },
            .hex_string => |s| .{ .string = .{ .bytes = s, .hex = true } },
            .name => |n| .{ .name = n },
            .array_begin => p.parseArray(depth + 1),
            .dict_begin => p.parseDict(depth + 1),
            .keyword => |k| blk: {
                if (std.mem.eql(u8, k, "true")) break :blk .{ .boolean = true };
                if (std.mem.eql(u8, k, "false")) break :blk .{ .boolean = false };
                break :blk .null;
            },
            .array_end, .dict_end, .brace_begin, .brace_end => .null,
        };
    }

    fn isTerminator(t: Token) bool {
        return switch (t) {
            .eof => true,
            .keyword => |k| std.mem.eql(u8, k, "endobj") or std.mem.eql(u8, k, "stream") or
                std.mem.eql(u8, k, "endstream") or std.mem.eql(u8, k, "obj") or
                std.mem.eql(u8, k, "xref") or std.mem.eql(u8, k, "trailer") or
                std.mem.eql(u8, k, "startxref"),
            else => false,
        };
    }

    fn parseArray(p: *Parser, depth: usize) Error!Object {
        const arr = try p.alloc.create(obj.Array);
        arr.* = .empty;
        while (true) {
            const save = p.lex.pos;
            const t = try p.lex.next();
            if (t == .array_end) break;
            if (isTerminator(t) or t == .dict_end) {
                p.lex.pos = save; // truncated array: stop here
                break;
            }
            try arr.append(p.alloc, try p.objectFromToken(t, depth));
        }
        return .{ .array = arr };
    }

    fn parseDict(p: *Parser, depth: usize) Error!Object {
        const d = try obj.Dict.create(p.alloc);
        // Keys to entries, once the dictionary is large: Dict.put looks
        // keys up one by one, which took quadratic time for big ones.
        var index: std.StringHashMapUnmanaged(usize) = .empty;
        defer index.deinit(p.alloc);
        while (true) {
            const save = p.lex.pos;
            const t = try p.lex.next();
            switch (t) {
                .dict_end => break,
                .name => |key| {
                    const vsave = p.lex.pos;
                    const vt = try p.lex.next();
                    if (vt == .dict_end) {
                        // "/Key >>" — missing value
                        try p.putKey(d, &index, key, .null);
                        break;
                    }
                    if (isTerminator(vt)) {
                        p.lex.pos = vsave;
                        try p.putKey(d, &index, key, .null);
                        break;
                    }
                    const v = try p.objectFromToken(vt, depth);
                    // Keys with null values are equivalent to absent keys.
                    if (v != .null) try p.putKey(d, &index, key, v);
                },
                else => {
                    if (isTerminator(t)) {
                        p.lex.pos = save;
                        break;
                    }
                    // Junk in key position: skip it.
                },
            }
        }
        return .{ .dict = d };
    }

    /// Dict.put, through `index` once `d` has more than a few entries.
    fn putKey(p: *Parser, d: *obj.Dict, index: *std.StringHashMapUnmanaged(usize), key: []const u8, v: Object) Allocator.Error!void {
        const small = 16;
        if (index.count() == 0) {
            if (d.entries.items.len < small) return d.put(p.alloc, key, v);
            for (d.entries.items, 0..) |e, i| try index.put(p.alloc, e.key, i);
        }
        const gop = try index.getOrPut(p.alloc, key);
        if (gop.found_existing) {
            d.entries.items[gop.value_ptr.*].value = v;
            return;
        }
        gop.value_ptr.* = d.entries.items.len;
        try d.entries.append(p.alloc, .{ .key = key, .value = v });
    }

    /// Parse "num gen obj <object> [stream...endstream] [endobj]" at the
    /// current position.
    pub fn parseIndirect(p: *Parser) Error!IndirectObject {
        const t1 = try p.lex.next();
        const t2 = try p.lex.next();
        const t3 = try p.lex.next();
        if (t1 != .integer or t2 != .integer or !t3.isKeyword("obj")) return error.SyntaxError;
        if (t1.integer < 0 or t2.integer < 0 or t2.integer > 65535) return error.SyntaxError;
        const ref: Ref = .{ .num = @intCast(@min(t1.integer, std.math.maxInt(u32))), .gen = @intCast(t2.integer) };

        const save = p.lex.pos;
        const vt = try p.lex.next();
        var value: Object = .null;
        if (vt.isKeyword("endobj")) {
            return .{ .ref = ref, .object = .null };
        } else if (isTerminator(vt)) {
            p.lex.pos = save;
        } else {
            value = try p.objectFromToken(vt, 0);
        }

        const after = p.lex.pos;
        const st = try p.lex.next();
        if (st.isKeyword("stream") and value == .dict) {
            const s = try p.alloc.create(obj.Stream);
            s.* = .{ .dict = value.dict, .data = p.readStreamBody(value.dict) };
            value = .{ .stream = s };
            const et = try p.lex.peek();
            if (et.isKeyword("endobj")) _ = try p.lex.next();
        } else if (!st.isKeyword("endobj")) {
            p.lex.pos = after;
        }
        return .{ .ref = ref, .object = value };
    }

    /// Positioned just after the `stream` keyword.
    fn readStreamBody(p: *Parser, dict: *obj.Dict) []const u8 {
        const data = p.lex.data;
        var start = p.lex.pos;
        // Skip spaces some writers put before the EOL, then the EOL itself.
        while (start < data.len and data[start] == ' ') start += 1;
        if (start < data.len and data[start] == '\r') start += 1;
        if (start < data.len and data[start] == '\n') start += 1;

        var length: ?usize = null;
        if (dict.get("Length")) |lv| switch (lv) {
            .integer => |i| if (i >= 0) {
                length = @intCast(i);
            },
            .ref => |r| if (p.length_resolver) |res| {
                if (res.resolveFn(res.ctx, r)) |i| {
                    if (i >= 0) length = @intCast(i);
                }
            },
            else => {},
        };

        if (length) |len| {
            if (start + len <= data.len) {
                var k = start + len;
                while (k < data.len and obj.isWhitespace(data[k])) k += 1;
                if (std.mem.startsWith(u8, data[k..], "endstream")) {
                    p.lex.pos = k + "endstream".len;
                    return data[start .. start + len];
                }
            }
        }

        // /Length is missing or wrong: scan for endstream, within this object.
        const limit = @max(start, @min(data.len, p.lex.object_end));
        const found = if (p.endstream_cache) |c| c.find(data, start) else std.mem.indexOfPos(u8, data, start, "endstream");
        if (found) |idx| if (idx < limit) {
            var end = idx;
            if (end > start and data[end - 1] == '\n') end -= 1;
            if (end > start and data[end - 1] == '\r') end -= 1;
            p.lex.pos = idx + "endstream".len;
            return data[start..end];
        };
        p.lex.pos = limit;
        return data[start..limit];
    }
};

test "large dictionaries parse in linear time, later keys win" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "<<");
    const n = 100_000;
    for (0..n) |i| try src.print(a, "/K{d} {d} ", .{ i, i });
    // Duplicates: the later value replaces the earlier one in place; a
    // null value leaves the key as it was.
    try src.appendSlice(a, "/K5 /five /K7 null /K99999 (last) >>");
    var p = Parser.init(a, src.items);
    const o = try p.parseObject();
    const d = o.asDict().?;
    try std.testing.expectEqual(@as(usize, n), d.count());
    try std.testing.expectEqualStrings("five", d.getName("K5").?);
    try std.testing.expectEqual(@as(?i64, 7), d.getInt("K7"));
    try std.testing.expectEqualStrings("K5", d.entries.items[5].key);
    try std.testing.expectEqualStrings("last", d.get("K99999").?.asString().?);
}

test "endstream cache" {
    const data = "a endstream b c endstream d";
    var c: EndstreamCache = .{};
    try std.testing.expectEqual(@as(?usize, 16), c.find(data, 14));
    try std.testing.expectEqual(@as(?usize, 16), c.find(data, 15));
    try std.testing.expectEqual(@as(?usize, 2), c.find(data, 0));
    try std.testing.expectEqual(@as(?usize, 16), c.find(data, 3));
    try std.testing.expectEqual(@as(?usize, null), c.find(data, 17));
    try std.testing.expectEqual(@as(?usize, null), c.find(data, 20));
    try std.testing.expectEqual(@as(?usize, 16), c.find(data, 12));
}

test "parse indirect objects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "12 0 obj << /Length 5 /Kids [1 0 R 2 0 R 3] >> stream\nhello\nendstream endobj";
    var p = Parser.init(a, src);
    const io = try p.parseIndirect();
    try std.testing.expectEqual(@as(u32, 12), io.ref.num);
    const s = io.object.stream;
    try std.testing.expectEqualStrings("hello", s.data);
    const kids = s.dict.get("Kids").?.array;
    try std.testing.expectEqual(@as(usize, 3), kids.items.len);
    try std.testing.expectEqual(@as(u32, 2), kids.items[1].ref.num);
    try std.testing.expectEqual(@as(i64, 3), kids.items[2].integer);
}

test "parse stream with wrong length" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var p = Parser.init(arena.allocator(), "1 0 obj <</Length 99>>stream\r\nabc\r\nendstream\nendobj");
    const io = try p.parseIndirect();
    try std.testing.expectEqualStrings("abc", io.object.stream.data);
}
