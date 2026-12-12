//! The lexer of the JavaScript interpreter. It scans on demand: the
//! parser asks for the next token, and rescans a `/` as a regular
//! expression or a `}` as the rest of a template where the grammar
//! says so. Strings and names come out as the interpreter keeps
//! strings: CESU-8, one 1-3 byte sequence per UTF-16 code unit.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ustr = @import("str.zig");
const unicode = @import("unicode.zig");

pub const Tag = enum {
    eof,
    ident,
    num,
    str,
    regex,
    /// A template without substitutions, or its last part (`...\``).
    template_full,
    /// The part of a template before the first substitution (`...${`).
    template_head,
    template_middle,
    template_tail,
    lbrace,
    rbrace,
    lparen,
    rparen,
    lbracket,
    rbracket,
    dot,
    ellipsis,
    semi,
    comma,
    lt,
    gt,
    le,
    ge,
    eq2,
    ne,
    eq3,
    ne2,
    plus,
    minus,
    star,
    star2,
    slash,
    percent,
    inc,
    dec,
    shl,
    shr,
    ushr,
    amp,
    pipe,
    caret,
    bang,
    tilde,
    and2,
    or2,
    question,
    colon,
    assign,
    plus_eq,
    minus_eq,
    star_eq,
    star2_eq,
    slash_eq,
    percent_eq,
    shl_eq,
    shr_eq,
    ushr_eq,
    amp_eq,
    pipe_eq,
    caret_eq,
    arrow,
    // Reserved words.
    kw_break,
    kw_case,
    kw_catch,
    kw_class,
    kw_const,
    kw_continue,
    kw_debugger,
    kw_default,
    kw_delete,
    kw_do,
    kw_else,
    kw_enum,
    kw_export,
    kw_extends,
    kw_false,
    kw_finally,
    kw_for,
    kw_function,
    kw_if,
    kw_import,
    kw_in,
    kw_instanceof,
    kw_new,
    kw_null,
    kw_return,
    kw_super,
    kw_switch,
    kw_this,
    kw_throw,
    kw_true,
    kw_try,
    kw_typeof,
    kw_var,
    kw_void,
    kw_while,
    kw_with,
};

const keywords = [_]struct { []const u8, Tag }{
    .{ "break", .kw_break },     .{ "case", .kw_case },             .{ "catch", .kw_catch },
    .{ "class", .kw_class },     .{ "const", .kw_const },           .{ "continue", .kw_continue },
    .{ "debugger", .kw_debugger }, .{ "default", .kw_default },     .{ "delete", .kw_delete },
    .{ "do", .kw_do },           .{ "else", .kw_else },             .{ "enum", .kw_enum },
    .{ "export", .kw_export },   .{ "extends", .kw_extends },       .{ "false", .kw_false },
    .{ "finally", .kw_finally }, .{ "for", .kw_for },               .{ "function", .kw_function },
    .{ "if", .kw_if },           .{ "import", .kw_import },         .{ "in", .kw_in },
    .{ "instanceof", .kw_instanceof }, .{ "new", .kw_new },         .{ "null", .kw_null },
    .{ "return", .kw_return },   .{ "super", .kw_super },           .{ "switch", .kw_switch },
    .{ "this", .kw_this },       .{ "throw", .kw_throw },           .{ "true", .kw_true },
    .{ "try", .kw_try },         .{ "typeof", .kw_typeof },         .{ "var", .kw_var },
    .{ "void", .kw_void },       .{ "while", .kw_while },           .{ "with", .kw_with },
};

pub fn keyword(text: []const u8) ?Tag {
    if (text.len < 2 or text.len > 10) return null;
    for (keywords) |k| if (std.mem.eql(u8, text, k[0])) return k[1];
    return null;
}

/// Reserved only in strict code.
pub fn strictReserved(text: []const u8) bool {
    const words = [_][]const u8{ "implements", "interface", "let", "package", "private", "protected", "public", "static", "yield" };
    for (words) |w| if (std.mem.eql(u8, text, w)) return true;
    return false;
}

pub const Token = struct {
    tag: Tag,
    /// Byte offsets in the source.
    start: u32,
    end: u32,
    line: u32,
    /// A line terminator comes before this token.
    nl: bool = false,
    /// A name written with escapes (never a keyword then).
    escaped: bool = false,
    /// A legacy octal literal or escape, or `\8`/`\9` (strict errors).
    octal: bool = false,
    /// Name (decoded), string or template value (cooked; null when it has
    /// an invalid escape), regular expression body.
    text: ?[]const u8 = null,
    /// Template raw text; regular expression flags.
    raw: []const u8 = "",
    num: f64 = 0,

    pub fn name(t: Token) []const u8 {
        return t.text orelse "";
    }
};

pub const Error = error{ ScriptError, OutOfMemory };

pub const Lexer = struct {
    a: Allocator,
    src: []const u8,
    i: u32 = 0,
    line: u32 = 1,
    /// Why the last scan failed.
    msg: []const u8 = "",
    err_line: u32 = 0,

    pub const State = struct { i: u32, line: u32 };

    pub fn save(l: *const Lexer) State {
        return .{ .i = l.i, .line = l.line };
    }

    pub fn restore(l: *Lexer, s: State) void {
        l.i = s.i;
        l.line = s.line;
    }

    fn fail(l: *Lexer, msg: []const u8) Error {
        l.msg = msg;
        l.err_line = l.line;
        return error.ScriptError;
    }

    fn at(l: *const Lexer, k: usize) u8 {
        const j = l.i + k;
        return if (j < l.src.len) l.src[j] else 0;
    }

    /// The code point at `i` (UTF-8; a stray byte stands for itself) and
    /// its length.
    fn cpAt(l: *const Lexer, i: usize) struct { u21, u3 } {
        const c = l.src[i];
        if (c < 0x80) return .{ c, 1 };
        const n = std.unicode.utf8ByteSequenceLength(c) catch return .{ 0xFFFD, 1 };
        if (i + n > l.src.len) return .{ 0xFFFD, 1 };
        const cp = std.unicode.utf8Decode(l.src[i .. i + n]) catch return .{ 0xFFFD, 1 };
        return .{ cp, n };
    }

    /// Skip blanks and comments; whether a line terminator was crossed.
    fn skip(l: *Lexer) Error!bool {
        var nl = false;
        while (l.i < l.src.len) {
            const c = l.src[l.i];
            switch (c) {
                '\n' => {
                    l.line += 1;
                    nl = true;
                    l.i += 1;
                },
                '\r' => {
                    l.line += 1;
                    nl = true;
                    l.i += 1;
                    if (l.at(0) == '\n') l.i += 1;
                },
                ' ', '\t', 0x0b, 0x0c => l.i += 1,
                '/' => {
                    if (l.at(1) == '/') {
                        l.i += 2;
                        while (l.i < l.src.len) {
                            const ch = l.src[l.i];
                            if (ch == '\n' or ch == '\r') break;
                            if (ch == 0xE2 and l.at(1) == 0x80 and (l.at(2) == 0xA8 or l.at(2) == 0xA9)) break;
                            l.i += 1;
                        }
                    } else if (l.at(1) == '*') {
                        l.i += 2;
                        while (true) {
                            if (l.i >= l.src.len) return l.fail("unterminated comment");
                            const ch = l.src[l.i];
                            if (ch == '*' and l.at(1) == '/') {
                                l.i += 2;
                                break;
                            }
                            if (ch == '\n') {
                                l.line += 1;
                                nl = true;
                            } else if (ch == '\r') {
                                l.line += 1;
                                nl = true;
                                if (l.at(1) == '\n') l.i += 1;
                            } else if (ch == 0xE2 and l.at(1) == 0x80 and (l.at(2) == 0xA8 or l.at(2) == 0xA9)) {
                                l.line += 1;
                                nl = true;
                                l.i += 2;
                            }
                            l.i += 1;
                        }
                    } else return nl;
                },
                else => {
                    if (c < 0x80) return nl;
                    const cp, const n = l.cpAt(l.i);
                    if (cp == 0x2028 or cp == 0x2029) {
                        l.line += 1;
                        nl = true;
                    } else if (!ustr.isSpace(cp)) return nl;
                    l.i += n;
                },
            }
        }
        return nl;
    }

    pub fn next(l: *Lexer) Error!Token {
        const nl = try l.skip();
        const start = l.i;
        var t: Token = .{ .tag = .eof, .start = start, .end = start, .line = l.line, .nl = nl or start == 0 };
        if (l.i >= l.src.len) return t;
        const c = l.src[l.i];
        if (std.ascii.isDigit(c) or (c == '.' and std.ascii.isDigit(l.at(1)))) {
            try l.number(&t);
        } else if (c == '"' or c == '\'') {
            try l.string(&t, c);
        } else if (c == '`') {
            l.i += 1;
            try l.template(&t, true);
        } else if (isIdStartAscii(c) or c == '\\' or c >= 0x80) {
            try l.identifier(&t);
        } else {
            try l.punct(&t);
        }
        t.end = l.i;
        return t;
    }

    fn punct(l: *Lexer, t: *Token) Error!void {
        const puncts = [_]struct { []const u8, Tag }{
            .{ ">>>=", .ushr_eq },  .{ "...", .ellipsis }, .{ "===", .eq3 },     .{ "!==", .ne2 },     .{ "<<=", .shl_eq },
            .{ ">>=", .shr_eq },    .{ ">>>", .ushr },     .{ "**=", .star2_eq }, .{ "==", .eq2 },      .{ "!=", .ne },
            .{ "<=", .le },         .{ ">=", .ge },        .{ "&&", .and2 },      .{ "||", .or2 },      .{ "++", .inc },
            .{ "--", .dec },        .{ "<<", .shl },       .{ ">>", .shr },       .{ "+=", .plus_eq },  .{ "-=", .minus_eq },
            .{ "*=", .star_eq },    .{ "/=", .slash_eq },  .{ "%=", .percent_eq }, .{ "&=", .amp_eq }, .{ "|=", .pipe_eq },
            .{ "^=", .caret_eq },   .{ "=>", .arrow },     .{ "**", .star2 },     .{ "{", .lbrace },    .{ "}", .rbrace },
            .{ "(", .lparen },      .{ ")", .rparen },     .{ "[", .lbracket },   .{ "]", .rbracket },  .{ ".", .dot },
            .{ ";", .semi },        .{ ",", .comma },      .{ "<", .lt },         .{ ">", .gt },        .{ "+", .plus },
            .{ "-", .minus },       .{ "*", .star },       .{ "/", .slash },      .{ "%", .percent },   .{ "&", .amp },
            .{ "|", .pipe },        .{ "^", .caret },      .{ "!", .bang },       .{ "~", .tilde },     .{ "?", .question },
            .{ ":", .colon },       .{ "=", .assign },
        };
        const rest = l.src[l.i..];
        for (puncts) |p| if (std.mem.startsWith(u8, rest, p[0])) {
            t.tag = p[1];
            l.i += @intCast(p[0].len);
            return;
        };
        return l.fail("unexpected character");
    }

    fn number(l: *Lexer, t: *Token) Error!void {
        t.tag = .num;
        const start = l.i;
        const c = l.src[l.i];
        if (c == '0' and (l.at(1) | 0x20) == 'x' or c == '0' and (l.at(1) | 0x20) == 'o' or c == '0' and (l.at(1) | 0x20) == 'b') {
            const radix: u8 = switch (l.at(1) | 0x20) {
                'x' => 16,
                'o' => 8,
                else => 2,
            };
            l.i += 2;
            const ds = l.i;
            while (l.i < l.src.len and (std.fmt.charToDigit(l.src[l.i], radix) catch null) != null) l.i += 1;
            if (l.i == ds) return l.fail("invalid number");
            t.num = parseRadix(l.src[ds..l.i], radix);
        } else if (c == '0' and std.ascii.isDigit(l.at(1))) {
            // Legacy octal (0777) or a decimal with a leading zero (089).
            t.octal = true;
            l.i += 1;
            var octal = true;
            while (l.i < l.src.len and std.ascii.isDigit(l.src[l.i])) : (l.i += 1) {
                if (l.src[l.i] > '7') octal = false;
            }
            if (octal) {
                t.num = parseRadix(l.src[start + 1 .. l.i], 8);
            } else {
                // NonOctalDecimalIntegerLiteral: may go on as a decimal.
                if (l.at(0) == '.') {
                    l.i += 1;
                    while (l.i < l.src.len and std.ascii.isDigit(l.src[l.i])) l.i += 1;
                }
                try l.exponent();
                t.num = parseDecimal(l.src[start..l.i]);
            }
        } else {
            while (l.i < l.src.len and std.ascii.isDigit(l.src[l.i])) l.i += 1;
            if (l.at(0) == '.') {
                l.i += 1;
                while (l.i < l.src.len and std.ascii.isDigit(l.src[l.i])) l.i += 1;
            }
            try l.exponent();
            t.num = parseDecimal(l.src[start..l.i]);
        }
        // A literal may not run into a name or a digit.
        if (l.i < l.src.len) {
            const n = l.src[l.i];
            if (std.ascii.isDigit(n) or isIdStartAscii(n) or n == '\\') return l.fail("invalid number");
            if (n >= 0x80) {
                const cp, _ = l.cpAt(l.i);
                if (isIdStart(cp)) return l.fail("invalid number");
            }
        }
    }

    fn exponent(l: *Lexer) Error!void {
        if ((l.at(0) | 0x20) != 'e') return;
        var j: u32 = l.i + 1;
        if (j < l.src.len and (l.src[j] == '+' or l.src[j] == '-')) j += 1;
        if (j >= l.src.len or !std.ascii.isDigit(l.src[j])) return l.fail("invalid number");
        while (j < l.src.len and std.ascii.isDigit(l.src[j])) j += 1;
        l.i = j;
    }

    fn hexValue(s: []const u8) ?u32 {
        var v: u32 = 0;
        for (s) |ch| v = v * 16 + (std.fmt.charToDigit(ch, 16) catch return null);
        return v;
    }

    /// `\u` escapes (l.i after the `u`): the code point.
    fn unicodeEscape(l: *Lexer) Error!u21 {
        if (l.at(0) == '{') {
            const end = std.mem.indexOfScalarPos(u8, l.src, l.i, '}') orelse return l.fail("invalid escape");
            const digits = l.src[l.i + 1 .. end];
            if (digits.len == 0) return l.fail("invalid escape");
            var v: u32 = 0;
            for (digits) |ch| {
                v = v * 16 + (std.fmt.charToDigit(ch, 16) catch return l.fail("invalid escape"));
                if (v > 0x10FFFF) return l.fail("invalid escape");
            }
            l.i = @intCast(end + 1);
            return @intCast(v);
        }
        if (l.i + 4 > l.src.len) return l.fail("invalid escape");
        const v = hexValue(l.src[l.i .. l.i + 4]) orelse return l.fail("invalid escape");
        l.i += 4;
        return @intCast(v);
    }

    fn string(l: *Lexer, t: *Token, quote: u8) Error!void {
        t.tag = .str;
        l.i += 1;
        const body_start = l.i;
        // Fast path: no escapes, ASCII or BMP text.
        while (l.i < l.src.len) {
            const ch = l.src[l.i];
            if (ch == quote) {
                const body = l.src[body_start..l.i];
                if (ustr.isCesu(body)) {
                    t.text = body;
                    l.i += 1;
                    return;
                }
                break;
            }
            if (ch == '\\' or ch == '\n' or ch == '\r') break;
            l.i += 1;
        }
        l.i = body_start;
        var s: std.ArrayList(u8) = .empty;
        while (true) {
            if (l.i >= l.src.len) return l.fail("unterminated string");
            const ch = l.src[l.i];
            if (ch == quote) {
                l.i += 1;
                break;
            }
            if (ch == '\n' or ch == '\r') return l.fail("unterminated string");
            if (ch != '\\') {
                if (ch < 0x80) {
                    try s.append(l.a, ch);
                    l.i += 1;
                } else {
                    const cp, const n = l.cpAt(l.i);
                    try ustr.appendCp(l.a, &s, cp);
                    l.i += n;
                }
                continue;
            }
            l.i += 1;
            try l.escape(&s, t, false);
        }
        t.text = try s.toOwnedSlice(l.a);
    }

    /// One escape after `\` (l.i at the character after it). In a
    /// template, octal escapes make the cooked value invalid (returns
    /// false).
    fn escape(l: *Lexer, s: *std.ArrayList(u8), t: *Token, in_template: bool) Error!void {
        if (l.i >= l.src.len) return l.fail("unterminated string");
        const e = l.src[l.i];
        l.i += 1;
        switch (e) {
            'n' => try s.append(l.a, '\n'),
            't' => try s.append(l.a, '\t'),
            'r' => try s.append(l.a, '\r'),
            'b' => try s.append(l.a, 8),
            'f' => try s.append(l.a, 12),
            'v' => try s.append(l.a, 11),
            '\r' => {
                if (l.at(0) == '\n') l.i += 1;
                l.line += 1;
            },
            '\n' => l.line += 1,
            'x' => {
                if (l.i + 2 > l.src.len) return l.fail("invalid escape");
                const v = hexValue(l.src[l.i .. l.i + 2]) orelse return l.fail("invalid escape");
                try ustr.appendCp(l.a, s, @intCast(v));
                l.i += 2;
            },
            'u' => try ustr.appendCp(l.a, s, try l.unicodeEscape()),
            '0'...'7' => {
                if (e == '0' and !std.ascii.isDigit(l.at(0))) {
                    try s.append(l.a, 0);
                    return;
                }
                if (in_template) return l.fail("octal escape in a template");
                t.octal = true;
                var v: u21 = e - '0';
                const max_digits: usize = if (e <= '3') 3 else 2;
                var n: usize = 1;
                while (n < max_digits and l.i < l.src.len and l.src[l.i] >= '0' and l.src[l.i] <= '7') : (n += 1) {
                    v = v * 8 + (l.src[l.i] - '0');
                    l.i += 1;
                }
                try ustr.appendCp(l.a, s, v);
            },
            '8', '9' => {
                if (in_template) return l.fail("invalid escape in a template");
                t.octal = true;
                try s.append(l.a, e);
            },
            else => {
                // Any other character stands for itself; a line or
                // paragraph separator continues the line.
                l.i -= 1;
                const cp, const n = l.cpAt(l.i);
                l.i += n;
                if (cp == 0x2028 or cp == 0x2029) {
                    l.line += 1;
                    return;
                }
                try ustr.appendCp(l.a, s, cp);
            },
        }
    }

    /// A template part (l.i after the backquote or the `}`).
    fn template(l: *Lexer, t: *Token, first: bool) Error!void {
        var s: std.ArrayList(u8) = .empty;
        var raw: std.ArrayList(u8) = .empty;
        var valid = true;
        while (true) {
            if (l.i >= l.src.len) return l.fail("unterminated template");
            const ch = l.src[l.i];
            if (ch == '`') {
                l.i += 1;
                t.tag = if (first) .template_full else .template_tail;
                break;
            }
            if (ch == '$' and l.at(1) == '{') {
                l.i += 2;
                t.tag = if (first) .template_head else .template_middle;
                break;
            }
            if (ch == '\\') {
                const es = l.i;
                l.i += 1;
                const saved_line = l.line;
                if (l.escape(&s, t, true)) |_| {} else |e| {
                    if (e == error.OutOfMemory) return e;
                    // An invalid escape: no cooked value; skip it.
                    valid = false;
                    l.line = saved_line;
                    l.i = es + 2;
                }
                try appendRaw(l.a, &raw, l.src[es..l.i]);
                continue;
            }
            if (ch == '\r') {
                l.i += 1;
                if (l.at(0) == '\n') l.i += 1;
                l.line += 1;
                try s.append(l.a, '\n');
                try raw.append(l.a, '\n');
                continue;
            }
            if (ch == '\n') l.line += 1;
            const cp, const n = l.cpAt(l.i);
            if (cp == 0x2028 or cp == 0x2029) l.line += 1;
            try ustr.appendCp(l.a, &s, cp);
            try ustr.appendCp(l.a, &raw, cp);
            l.i += n;
        }
        t.text = if (valid) try s.toOwnedSlice(l.a) else null;
        t.raw = try raw.toOwnedSlice(l.a);
    }

    fn appendRaw(a: Allocator, raw: *std.ArrayList(u8), text: []const u8) !void {
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == '\r') {
                try raw.append(a, '\n');
                i += 1;
                if (i < text.len and text[i] == '\n') i += 1;
                continue;
            }
            try raw.append(a, text[i]);
            i += 1;
        }
    }

    fn identifier(l: *Lexer, t: *Token) Error!void {
        t.tag = .ident;
        const start = l.i;
        var plain = true; // no escapes, no supplementary characters
        var first = true;
        while (l.i < l.src.len) {
            const c = l.src[l.i];
            if (c < 0x80 and c != '\\') {
                if (!(isIdStartAscii(c) or (!first and std.ascii.isDigit(c)))) break;
                l.i += 1;
            } else if (c == '\\') {
                if (l.at(1) != 'u') return l.fail("invalid escape in a name");
                l.i += 2;
                const cp = try l.unicodeEscape();
                if (!(if (first) isIdStart(cp) or cp == '$' or cp == '_' else isIdPart(cp))) return l.fail("invalid escape in a name");
                plain = false;
                t.escaped = true;
            } else {
                const cp, const n = l.cpAt(l.i);
                if (!(if (first) isIdStart(cp) else isIdPart(cp))) {
                    if (first) return l.fail("unexpected character");
                    break;
                }
                if (cp > 0xFFFF) plain = false;
                l.i += n;
            }
            first = false;
        }
        if (plain) {
            t.text = l.src[start..l.i];
            if (keyword(l.src[start..l.i])) |k| t.tag = k;
            return;
        }
        // Decode the escapes.
        var s: std.ArrayList(u8) = .empty;
        var j: usize = start;
        while (j < l.i) {
            if (l.src[j] == '\\') {
                const saved = l.i;
                l.i = @intCast(j + 2);
                const cp = try l.unicodeEscape();
                j = l.i;
                l.i = saved;
                try ustr.appendCp(l.a, &s, cp);
            } else {
                const cp, const n = l.cpAt(j);
                try ustr.appendCp(l.a, &s, cp);
                j += n;
            }
        }
        t.text = try s.toOwnedSlice(l.a);
    }

    /// Rescan the token at `start` (a `/` or `/=`) as a regular
    /// expression literal.
    pub fn regex(l: *Lexer, start: u32, line: u32) Error!Token {
        l.i = start + 1;
        l.line = line;
        var in_class = false;
        while (true) {
            if (l.i >= l.src.len) return l.fail("unterminated regular expression");
            const ch = l.src[l.i];
            if (ch == '\n' or ch == '\r') return l.fail("unterminated regular expression");
            if (ch == 0xE2 and l.at(1) == 0x80 and (l.at(2) == 0xA8 or l.at(2) == 0xA9)) return l.fail("unterminated regular expression");
            if (ch == '\\') {
                l.i += 1;
                if (l.i >= l.src.len) return l.fail("unterminated regular expression");
                const n = l.src[l.i];
                if (n == '\n' or n == '\r' or (n == 0xE2 and l.at(1) == 0x80 and (l.at(2) == 0xA8 or l.at(2) == 0xA9))) return l.fail("unterminated regular expression");
                _, const len = l.cpAt(l.i);
                l.i += len;
                continue;
            }
            if (ch == '[') in_class = true;
            if (ch == ']') in_class = false;
            if (ch == '/' and !in_class) break;
            _, const len = l.cpAt(l.i);
            l.i += len;
        }
        const body = l.src[start + 1 .. l.i];
        l.i += 1;
        const fs = l.i;
        while (l.i < l.src.len) {
            const c = l.src[l.i];
            if (c == '\\') return l.fail("invalid regular expression flags");
            if (c < 0x80) {
                if (!(isIdStartAscii(c) or std.ascii.isDigit(c))) break;
                l.i += 1;
            } else {
                const cp, const n = l.cpAt(l.i);
                if (!isIdPart(cp)) break;
                l.i += n;
            }
        }
        var t: Token = .{ .tag = .regex, .start = start, .end = l.i, .line = line };
        t.text = try ustr.fromUtf8(l.a, body);
        t.raw = l.src[fs..l.i];
        return t;
    }

    /// Rescan the token at `start` (a `}`) as the rest of a template.
    pub fn templateContinue(l: *Lexer, start: u32, line: u32) Error!Token {
        l.i = start + 1;
        l.line = line;
        var t: Token = .{ .tag = .template_tail, .start = start, .end = start, .line = line };
        try l.template(&t, false);
        t.end = l.i;
        return t;
    }
};

fn isIdStartAscii(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn inTable(table: []const [2]u21, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < table[mid][0]) {
            hi = mid;
        } else if (cp > table[mid][1]) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

pub fn isIdStart(cp: u21) bool {
    if (cp < 0x80) return cp < 0x80 and isIdStartAscii(@intCast(cp));
    return inTable(&unicode.id_start, cp);
}

pub fn isIdPart(cp: u21) bool {
    if (cp < 0x80) return isIdStartAscii(@intCast(cp)) or (cp >= '0' and cp <= '9');
    return cp == 0x200C or cp == 0x200D or inTable(&unicode.id_start, cp) or inTable(&unicode.id_continue, cp);
}

pub fn parseRadix(s: []const u8, radix: u8) f64 {
    var v: f64 = 0;
    // Exact for up to 53 bits; longer runs go through the digits as a
    // big integer for correct rounding.
    if (s.len > 13 and radix != 10) return parseRadixExact(s, radix);
    for (s) |c| {
        const dv = std.fmt.charToDigit(c, radix) catch return std.math.nan(f64);
        v = v * @as(f64, @floatFromInt(radix)) + @as(f64, @floatFromInt(dv));
    }
    return v;
}

/// Digits in a power-of-two radix (or any radix), rounded once.
fn parseRadixExact(s: []const u8, radix: u8) f64 {
    // Accumulate into a u128 while it fits, then count the dropped
    // digits as a binary exponent (radix 2, 4, 8, 16, 32) or a scale.
    var v: u128 = 0;
    var extra: f64 = 1;
    var sticky = false;
    for (s) |c| {
        const dv = std.fmt.charToDigit(c, radix) catch return std.math.nan(f64);
        if (v > (std.math.maxInt(u128) - @as(u128, dv)) / radix) {
            extra *= @floatFromInt(radix);
            if (dv != 0) sticky = true;
            continue;
        }
        v = v * radix + dv;
    }
    if (sticky) v |= 1;
    const f: f64 = @floatFromInt(v);
    return f * extra;
}

/// A decimal literal already checked by the lexer.
pub fn parseDecimal(s: []const u8) f64 {
    return std.fmt.parseFloat(f64, s) catch blk: {
        // Very long literals: parseFloat takes any length, but be safe.
        break :blk std.math.nan(f64);
    };
}
