//! Tokenizer for PDF object syntax and content streams.

const std = @import("std");
const Allocator = std.mem.Allocator;
const obj = @import("object.zig");

pub const Token = union(enum) {
    eof,
    integer: i64,
    real: f64,
    /// Decoded literal string bytes.
    string: []const u8,
    /// Decoded hex string bytes.
    hex_string: []const u8,
    /// Decoded name, without the leading slash.
    name: []const u8,
    /// Any other run of regular characters: true, obj, R, Tj, ...
    keyword: []const u8,
    array_begin,
    array_end,
    dict_begin,
    dict_end,
    brace_begin,
    brace_end,

    pub fn isKeyword(t: Token, k: []const u8) bool {
        return switch (t) {
            .keyword => |kw| std.mem.eql(u8, kw, k),
            else => false,
        };
    }
};

pub const Error = error{ UnexpectedEof, SyntaxError } || Allocator.Error;

pub const Lexer = struct {
    data: []const u8,
    pos: usize = 0,
    /// Used for decoded strings and escaped names. Plain names and keywords
    /// are returned as slices of `data` (zero copy).
    alloc: Allocator,
    /// Where the next indirect object starts, when known: an unterminated
    /// string stops there instead of running to the end of the file (which,
    /// for each of many damaged objects, took quadratic time and memory).
    object_end: usize = std.math.maxInt(usize),

    fn stringEnd(l: *const Lexer) usize {
        return @min(l.data.len, l.object_end);
    }

    pub fn init(alloc: Allocator, data: []const u8) Lexer {
        return .{ .data = data, .alloc = alloc };
    }

    pub fn atEnd(l: *Lexer) bool {
        return l.pos >= l.data.len;
    }

    pub fn skipWhitespace(l: *Lexer) void {
        while (l.pos < l.data.len) {
            const c = l.data[l.pos];
            if (obj.isWhitespace(c)) {
                l.pos += 1;
            } else if (c == '%') {
                while (l.pos < l.data.len and l.data[l.pos] != '\n' and l.data[l.pos] != '\r') l.pos += 1;
            } else break;
        }
    }

    pub fn peek(l: *Lexer) Error!Token {
        const save = l.pos;
        defer l.pos = save;
        return l.next();
    }

    pub fn next(l: *Lexer) Error!Token {
        // Stray ')' and '>' are skipped: loop rather than recurse, so a long
        // run of them cannot overflow the stack.
        while (true) {
            l.skipWhitespace();
            if (l.pos >= l.data.len) return .eof;
            switch (l.data[l.pos]) {
                '>' => if (l.pos + 1 >= l.data.len or l.data[l.pos + 1] != '>') {
                    l.pos += 1;
                    continue;
                },
                ')' => {
                    l.pos += 1;
                    continue;
                },
                else => {},
            }
            break;
        }
        const c = l.data[l.pos];
        switch (c) {
            '[' => {
                l.pos += 1;
                return .array_begin;
            },
            ']' => {
                l.pos += 1;
                return .array_end;
            },
            '{' => {
                l.pos += 1;
                return .brace_begin;
            },
            '}' => {
                l.pos += 1;
                return .brace_end;
            },
            '<' => {
                if (l.pos + 1 < l.data.len and l.data[l.pos + 1] == '<') {
                    l.pos += 2;
                    return .dict_begin;
                }
                return .{ .hex_string = try l.readHexString() };
            },
            '>' => {
                l.pos += 2;
                return .dict_end;
            },
            '(' => return .{ .string = try l.readLiteralString() },
            '/' => return .{ .name = try l.readName() },
            '0'...'9', '+', '-', '.' => return l.readNumberOrKeyword(),
            else => {
                const start = l.pos;
                while (l.pos < l.data.len and obj.isRegularChar(l.data[l.pos])) l.pos += 1;
                if (l.pos == start) l.pos += 1; // never stall
                return .{ .keyword = l.data[start..l.pos] };
            },
        }
    }

    fn readNumberOrKeyword(l: *Lexer) Error!Token {
        const start = l.pos;
        while (l.pos < l.data.len and obj.isRegularChar(l.data[l.pos])) l.pos += 1;
        const text = l.data[start..l.pos];
        return parseNumber(text) orelse .{ .keyword = text };
    }

    fn readName(l: *Lexer) Error![]const u8 {
        l.pos += 1; // '/'
        const start = l.pos;
        var has_escape = false;
        while (l.pos < l.data.len and obj.isRegularChar(l.data[l.pos])) {
            if (l.data[l.pos] == '#') has_escape = true;
            l.pos += 1;
        }
        const raw = l.data[start..l.pos];
        if (!has_escape) return raw;
        var out = try l.alloc.alloc(u8, raw.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '#' and i + 2 < raw.len) {
                if (std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16)) |v| {
                    out[n] = v;
                    n += 1;
                    i += 2;
                    continue;
                } else |_| {}
            }
            out[n] = raw[i];
            n += 1;
        }
        return out[0..n];
    }

    fn readHexString(l: *Lexer) Error![]const u8 {
        l.pos += 1; // '<'
        var out: std.ArrayList(u8) = .empty;
        var hi: ?u8 = null;
        const end = l.stringEnd();
        while (l.pos < end) {
            const c = l.data[l.pos];
            l.pos += 1;
            if (c == '>') break;
            const v: u8 = switch (c) {
                '0'...'9' => c - '0',
                'a'...'f' => c - 'a' + 10,
                'A'...'F' => c - 'A' + 10,
                else => continue,
            };
            if (hi) |h| {
                try out.append(l.alloc, (h << 4) | v);
                hi = null;
            } else hi = v;
        }
        if (hi) |h| try out.append(l.alloc, h << 4);
        return out.toOwnedSlice(l.alloc);
    }

    fn readLiteralString(l: *Lexer) Error![]const u8 {
        l.pos += 1; // '('
        const end = l.stringEnd();
        // Fast path: no escapes, no nested parens, no CR.
        {
            var i = l.pos;
            while (i < end) : (i += 1) {
                const c = l.data[i];
                if (c == '\\' or c == '(' or c == '\r') break;
                if (c == ')') {
                    const s = l.data[l.pos..i];
                    l.pos = i + 1;
                    return s;
                }
            }
        }
        var out: std.ArrayList(u8) = .empty;
        var depth: usize = 1;
        while (l.pos < end) {
            const c = l.data[l.pos];
            l.pos += 1;
            switch (c) {
                '(' => {
                    depth += 1;
                    try out.append(l.alloc, c);
                },
                ')' => {
                    depth -= 1;
                    if (depth == 0) break;
                    try out.append(l.alloc, c);
                },
                '\r' => {
                    // Unescaped EOL is normalized to LF.
                    if (l.pos < l.data.len and l.data[l.pos] == '\n') l.pos += 1;
                    try out.append(l.alloc, '\n');
                },
                '\\' => {
                    if (l.pos >= end) break;
                    const e = l.data[l.pos];
                    l.pos += 1;
                    switch (e) {
                        'n' => try out.append(l.alloc, '\n'),
                        'r' => try out.append(l.alloc, '\r'),
                        't' => try out.append(l.alloc, '\t'),
                        'b' => try out.append(l.alloc, 0x08),
                        'f' => try out.append(l.alloc, 0x0C),
                        '\r' => {
                            if (l.pos < l.data.len and l.data[l.pos] == '\n') l.pos += 1;
                        },
                        '\n' => {},
                        '0'...'7' => {
                            var v: u32 = e - '0';
                            var k: usize = 0;
                            while (k < 2 and l.pos < end and l.data[l.pos] >= '0' and l.data[l.pos] <= '7') : (k += 1) {
                                v = v * 8 + (l.data[l.pos] - '0');
                                l.pos += 1;
                            }
                            try out.append(l.alloc, @truncate(v));
                        },
                        else => try out.append(l.alloc, e),
                    }
                },
                else => try out.append(l.alloc, c),
            }
        }
        return out.toOwnedSlice(l.alloc);
    }
};

/// Parse a PDF number token. Tolerates common malformations such as `--5`
/// and `1.2.3` (truncated at the second dot).
pub fn parseNumber(text_in: []const u8) ?Token {
    var text = text_in;
    if (text.len == 0) return null;
    var neg = false;
    var i: usize = 0;
    while (i < text.len and (text[i] == '-' or text[i] == '+')) : (i += 1) {
        if (text[i] == '-') neg = !neg;
    }
    text = text[i..];
    if (text.len == 0) return null;
    var saw_dot = false;
    var saw_digit = false;
    var end: usize = 0;
    while (end < text.len) : (end += 1) {
        const c = text[end];
        if (c >= '0' and c <= '9') {
            saw_digit = true;
        } else if (c == '.' and !saw_dot) {
            saw_dot = true;
        } else if (c == '.' or c == '-') {
            break; // tolerate "1.2.3" / "12-3"
        } else return null;
    }
    if (!saw_digit) return if (saw_dot) Token{ .real = 0 } else null;
    const body = text[0..end];
    if (!saw_dot) {
        const v = std.fmt.parseInt(i64, body, 10) catch {
            const f = std.fmt.parseFloat(f64, body) catch return null;
            return .{ .real = if (neg) -f else f };
        };
        return .{ .integer = if (neg) -v else v };
    }
    const f = std.fmt.parseFloat(f64, body) catch return null;
    return .{ .real = if (neg) -f else f };
}

test "lexer tokens" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var l = Lexer.init(arena.allocator(), "<< /Type /Pa#67e /N -3 /R 4. % comment\n /S (a\\(b\\)\\101 (x)) /H <48 65 6c6C6f> >> [ true ]");
    try std.testing.expect((try l.next()) == .dict_begin);
    try std.testing.expectEqualStrings("Type", (try l.next()).name);
    try std.testing.expectEqualStrings("Page", (try l.next()).name);
    try std.testing.expectEqualStrings("N", (try l.next()).name);
    try std.testing.expectEqual(@as(i64, -3), (try l.next()).integer);
    try std.testing.expectEqualStrings("R", (try l.next()).name);
    try std.testing.expectEqual(@as(f64, 4), (try l.next()).real);
    try std.testing.expectEqualStrings("S", (try l.next()).name);
    try std.testing.expectEqualStrings("a(b)A (x)", (try l.next()).string);
    try std.testing.expectEqualStrings("H", (try l.next()).name);
    try std.testing.expectEqualStrings("Hello", (try l.next()).hex_string);
    try std.testing.expect((try l.next()) == .dict_end);
    try std.testing.expect((try l.next()) == .array_begin);
    try std.testing.expect((try l.next()).isKeyword("true"));
    try std.testing.expect((try l.next()) == .array_end);
    try std.testing.expect((try l.next()) == .eof);
}

test "long runs of stray delimiters do not recurse" {
    const gpa = std.testing.allocator;
    const data = try gpa.alloc(u8, 2_000_001);
    defer gpa.free(data);
    for (data, 0..) |*b, i| b.* = if (i % 2 == 0) ')' else '>';
    data[data.len - 1] = 'x';
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var l = Lexer.init(arena.allocator(), data);
    try std.testing.expect((try l.next()).isKeyword("x"));
    try std.testing.expect((try l.next()) == .eof);
}
