//! A small JavaScript interpreter (an ECMAScript 5 subset) for the
//! scripts of forms: XFA calculate and validate scripts now, AcroForm
//! field scripts later. It runs against a sandbox.Host, which supplies
//! the form's objects; the interpreter itself has no I/O and no access
//! to anything else.
//!
//! The language: var, let and const (block scoped, without the temporal
//! dead zone), numbers, strings, booleans, null and undefined, arrays,
//! object literals, functions and closures (with `arguments`), if/else,
//! for, for-in, while, do-while, switch, labelled break and continue,
//! try/catch/finally and throw, the operators with JavaScript's
//! coercions, regular expression literals. Built in: Object, Function
//! (call, apply, bind), Array, String, Number, Boolean, Math, Date,
//! RegExp, the Error types, parseInt, parseFloat, isNaN, isFinite, the
//! URI functions, and Acrobat's util (printd, printx, printf, scand),
//! console.println and app.alert (recorded through the host as notes).
//!
//! Not supported, and reported as errors: eval and the Function
//! constructor (refused: scripts cannot turn text into code), `with`,
//! getters and setters, and ES2015 syntax (arrow functions, classes,
//! template literals, destructuring, spread).
//!
//! Every step counts against the budget, calls and native stack are
//! bounded, strings and arrays have length caps, and all memory comes
//! from the allocator given to `run` (an arena with a ceiling; there is
//! no garbage collection within a run).

const std = @import("std");
const Allocator = std.mem.Allocator;
const sandbox = @import("sandbox.zig");
const picture = @import("picture.zig");
const Host = sandbox.Host;
const Ref = sandbox.Ref;
const HValue = sandbox.Value;
const Diag = sandbox.Diag;

/// Longest script text parsed.
pub const max_source = 1 << 18;
/// Deepest nesting of the source.
const max_nesting = 200;

// Lexer

const Tag = enum {
    eof,
    ident,
    num,
    str,
    regex,
    lbrace,
    rbrace,
    lparen,
    rparen,
    lbracket,
    rbracket,
    dot,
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
    slash_eq,
    percent_eq,
    shl_eq,
    shr_eq,
    ushr_eq,
    amp_eq,
    pipe_eq,
    caret_eq,
    arrow,
    // Keywords.
    kw_break,
    kw_case,
    kw_catch,
    kw_continue,
    kw_debugger,
    kw_default,
    kw_delete,
    kw_do,
    kw_else,
    kw_finally,
    kw_for,
    kw_function,
    kw_if,
    kw_in,
    kw_instanceof,
    kw_new,
    kw_return,
    kw_switch,
    kw_this,
    kw_throw,
    kw_try,
    kw_typeof,
    kw_var,
    kw_void,
    kw_while,
    kw_with,
    kw_null,
    kw_true,
    kw_false,
    kw_let,
    kw_const,
    kw_reserved,
};

const keywords = [_]struct { []const u8, Tag }{
    .{ "break", .kw_break },       .{ "case", .kw_case },         .{ "catch", .kw_catch },
    .{ "continue", .kw_continue }, .{ "debugger", .kw_debugger }, .{ "default", .kw_default },
    .{ "delete", .kw_delete },     .{ "do", .kw_do },             .{ "else", .kw_else },
    .{ "finally", .kw_finally },   .{ "for", .kw_for },           .{ "function", .kw_function },
    .{ "if", .kw_if },             .{ "in", .kw_in },             .{ "instanceof", .kw_instanceof },
    .{ "new", .kw_new },           .{ "return", .kw_return },     .{ "switch", .kw_switch },
    .{ "this", .kw_this },         .{ "throw", .kw_throw },       .{ "try", .kw_try },
    .{ "typeof", .kw_typeof },     .{ "var", .kw_var },           .{ "void", .kw_void },
    .{ "while", .kw_while },       .{ "with", .kw_with },         .{ "null", .kw_null },
    .{ "true", .kw_true },         .{ "false", .kw_false },       .{ "let", .kw_let },
    .{ "const", .kw_const },       .{ "class", .kw_reserved },    .{ "enum", .kw_reserved },
    .{ "export", .kw_reserved },   .{ "extends", .kw_reserved },  .{ "import", .kw_reserved },
    .{ "super", .kw_reserved },
};

const Token = struct {
    tag: Tag,
    /// Identifier or keyword text; decoded string; regex body.
    text: []const u8 = "",
    /// Regex flags.
    flags: []const u8 = "",
    num: f64 = 0,
    line: u32,
    /// A line break comes before this token.
    nl: bool = false,
};

fn keyword(text: []const u8) ?Tag {
    for (keywords) |k| if (std.mem.eql(u8, text, k[0])) return k[1];
    return null;
}

fn isIdStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c >= 0x80;
}

fn isIdChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

fn syntax(d: *Diag, line: u32, msg: []const u8) error{ScriptError} {
    d.message = msg;
    d.line = line;
    return error.ScriptError;
}

/// Can a regular expression start after this token (else `/` divides)?
fn regexAllowed(prev: ?Tag) bool {
    const t = prev orelse return true;
    return switch (t) {
        .ident, .num, .str, .regex, .rparen, .rbracket, .rbrace, .kw_this, .kw_null, .kw_true, .kw_false => false,
        else => true,
    };
}

/// Append a code point as WTF-8 (lone surrogates allowed).
fn appendCodepoint(a: Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.wtf8Encode(cp, &buf) catch return;
    try out.appendSlice(a, buf[0..n]);
}

fn lex(a: Allocator, src: []const u8, d: *Diag) ![]Token {
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    var line: u32 = 1;
    var nl = false;
    var prev: ?Tag = null;
    while (true) {
        // Blanks and comments.
        while (i < src.len) {
            const c = src[i];
            if (c == '\n') {
                line += 1;
                nl = true;
                i += 1;
            } else if (c == ' ' or c == '\t' or c == '\r' or c == 0x0b or c == 0x0c) {
                i += 1;
            } else if (c == 0xC2 and i + 1 < src.len and src[i + 1] == 0xA0) {
                i += 2; // no-break space
            } else if (c == 0xEF and i + 2 < src.len and src[i + 1] == 0xBB and src[i + 2] == 0xBF) {
                i += 3; // byte order mark
            } else if (c == 0xE2 and i + 2 < src.len and src[i + 1] == 0x80 and (src[i + 2] == 0xA8 or src[i + 2] == 0xA9)) {
                line += 1; // line and paragraph separators
                nl = true;
                i += 3;
            } else if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
                while (i < src.len and src[i] != '\n') i += 1;
            } else if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
                const end = std.mem.indexOfPos(u8, src, i + 2, "*/") orelse return syntax(d, line, "unterminated comment");
                for (src[i..end]) |ch| if (ch == '\n') {
                    line += 1;
                    nl = true;
                };
                i = end + 2;
            } else break;
        }
        if (i >= src.len) {
            try out.append(a, .{ .tag = .eof, .line = line, .nl = true });
            return out.toOwnedSlice(a);
        }
        var t: Token = .{ .tag = .eof, .line = line, .nl = nl };
        nl = false;
        const c = src[i];
        const start = i;
        if (std.ascii.isDigit(c) or (c == '.' and i + 1 < src.len and std.ascii.isDigit(src[i + 1]))) {
            t.tag = .num;
            if (c == '0' and i + 1 < src.len and (src[i + 1] | 0x20) == 'x') {
                i += 2;
                const ds = i;
                while (i < src.len and std.ascii.isHex(src[i])) i += 1;
                if (i == ds) return syntax(d, line, "invalid number");
                t.num = parseRadix(src[ds..i], 16);
            } else if (c == '0' and i + 1 < src.len and ((src[i + 1] | 0x20) == 'o' or (src[i + 1] | 0x20) == 'b')) {
                const radix: u8 = if ((src[i + 1] | 0x20) == 'o') 8 else 2;
                i += 2;
                const ds = i;
                while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
                if (i == ds) return syntax(d, line, "invalid number");
                t.num = parseRadix(src[ds..i], radix);
            } else {
                while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
                const int_part = src[start..i];
                var legacy_octal = int_part.len > 1 and int_part[0] == '0';
                if (legacy_octal) for (int_part) |ch| if (ch > '7') {
                    legacy_octal = false;
                };
                if (legacy_octal) {
                    t.num = parseRadix(int_part, 8);
                } else {
                    if (i < src.len and src[i] == '.') {
                        i += 1;
                        while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
                    }
                    if (i < src.len and (src[i] | 0x20) == 'e') {
                        var j = i + 1;
                        if (j < src.len and (src[j] == '+' or src[j] == '-')) j += 1;
                        if (j < src.len and std.ascii.isDigit(src[j])) {
                            while (j < src.len and std.ascii.isDigit(src[j])) j += 1;
                            i = j;
                        } else return syntax(d, line, "invalid number");
                    }
                    t.num = parseDecimal(src[start..i]);
                }
            }
            if (i < src.len and isIdStart(src[i])) return syntax(d, line, "invalid number");
        } else if (c == '"' or c == '\'') {
            i += 1;
            var s: std.ArrayList(u8) = .empty;
            while (true) {
                if (i >= src.len or src[i] == '\n') return syntax(d, line, "unterminated string");
                const ch = src[i];
                if (ch == c) {
                    i += 1;
                    break;
                }
                if (ch != '\\') {
                    try s.append(a, ch);
                    i += 1;
                    continue;
                }
                i += 1;
                if (i >= src.len) return syntax(d, line, "unterminated string");
                const e = src[i];
                i += 1;
                switch (e) {
                    'n' => try s.append(a, '\n'),
                    't' => try s.append(a, '\t'),
                    'r' => try s.append(a, '\r'),
                    'b' => try s.append(a, 8),
                    'f' => try s.append(a, 12),
                    'v' => try s.append(a, 11),
                    '\r' => {
                        if (i < src.len and src[i] == '\n') i += 1;
                        line += 1;
                    },
                    '\n' => line += 1,
                    'x' => {
                        if (i + 2 > src.len) return syntax(d, line, "invalid escape");
                        const v = std.fmt.parseInt(u8, src[i .. i + 2], 16) catch return syntax(d, line, "invalid escape");
                        try appendCodepoint(a, &s, v);
                        i += 2;
                    },
                    'u' => {
                        var cp: u21 = 0;
                        if (i < src.len and src[i] == '{') {
                            const end = std.mem.indexOfScalarPos(u8, src, i, '}') orelse return syntax(d, line, "invalid escape");
                            cp = std.fmt.parseInt(u21, src[i + 1 .. end], 16) catch return syntax(d, line, "invalid escape");
                            if (cp > 0x10FFFF) return syntax(d, line, "invalid escape");
                            i = end + 1;
                        } else {
                            if (i + 4 > src.len) return syntax(d, line, "invalid escape");
                            cp = std.fmt.parseInt(u16, src[i .. i + 4], 16) catch return syntax(d, line, "invalid escape");
                            i += 4;
                            // A surrogate pair written as two escapes.
                            if (cp >= 0xD800 and cp < 0xDC00 and i + 6 <= src.len and src[i] == '\\' and src[i + 1] == 'u') {
                                if (std.fmt.parseInt(u16, src[i + 2 .. i + 6], 16)) |lo| {
                                    if (lo >= 0xDC00 and lo < 0xE000) {
                                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                                        i += 6;
                                    }
                                } else |_| {}
                            }
                        }
                        try appendCodepoint(a, &s, cp);
                    },
                    '0'...'7' => {
                        // Legacy octal escapes (\0 is NUL).
                        var v: u21 = e - '0';
                        var n: usize = 1;
                        while (n < 3 and i < src.len and src[i] >= '0' and src[i] <= '7' and v * 8 + (src[i] - '0') <= 255) : (n += 1) {
                            v = v * 8 + (src[i] - '0');
                            i += 1;
                        }
                        try appendCodepoint(a, &s, v);
                    },
                    else => {
                        // Any other character stands for itself.
                        i -= 1;
                        const n = std.unicode.utf8ByteSequenceLength(src[i]) catch 1;
                        try s.appendSlice(a, src[i..@min(src.len, i + n)]);
                        i += n;
                    },
                }
            }
            t.tag = .str;
            t.text = s.items;
        } else if (c == '`') {
            return syntax(d, line, "template literals are not supported");
        } else if (isIdStart(c) or c == '\\') {
            if (c == '\\') return syntax(d, line, "escapes in names are not supported");
            while (i < src.len and isIdChar(src[i])) i += 1;
            t.text = src[start..i];
            t.tag = keyword(t.text) orelse .ident;
        } else if (c == '/' and regexAllowed(prev)) {
            // /body/flags
            i += 1;
            var in_class = false;
            while (true) {
                if (i >= src.len or src[i] == '\n') return syntax(d, line, "unterminated regular expression");
                const ch = src[i];
                if (ch == '\\') {
                    i += 2;
                    continue;
                }
                if (ch == '[') in_class = true;
                if (ch == ']') in_class = false;
                if (ch == '/' and !in_class) break;
                i += 1;
            }
            t.text = src[start + 1 .. i];
            i += 1;
            const fs = i;
            while (i < src.len and isIdChar(src[i])) i += 1;
            t.flags = src[fs..i];
            t.tag = .regex;
        } else {
            const puncts = [_]struct { []const u8, Tag }{
                .{ ">>>=", .ushr_eq },  .{ "===", .eq3 },    .{ "!==", .ne2 },     .{ "<<=", .shl_eq },  .{ ">>=", .shr_eq },
                .{ ">>>", .ushr },      .{ "==", .eq2 },     .{ "!=", .ne },       .{ "<=", .le },       .{ ">=", .ge },
                .{ "&&", .and2 },       .{ "||", .or2 },     .{ "++", .inc },      .{ "--", .dec },      .{ "<<", .shl },
                .{ ">>", .shr },        .{ "+=", .plus_eq }, .{ "-=", .minus_eq }, .{ "*=", .star_eq },  .{ "/=", .slash_eq },
                .{ "%=", .percent_eq }, .{ "&=", .amp_eq },  .{ "|=", .pipe_eq },  .{ "^=", .caret_eq }, .{ "=>", .arrow },
                .{ "{", .lbrace },      .{ "}", .rbrace },   .{ "(", .lparen },    .{ ")", .rparen },    .{ "[", .lbracket },
                .{ "]", .rbracket },    .{ ".", .dot },      .{ ";", .semi },      .{ ",", .comma },     .{ "<", .lt },
                .{ ">", .gt },          .{ "+", .plus },     .{ "-", .minus },     .{ "*", .star },      .{ "/", .slash },
                .{ "%", .percent },     .{ "&", .amp },      .{ "|", .pipe },      .{ "^", .caret },     .{ "!", .bang },
                .{ "~", .tilde },       .{ "?", .question }, .{ ":", .colon },     .{ "=", .assign },
            };
            var matched = false;
            for (puncts) |p| if (std.mem.startsWith(u8, src[i..], p[0])) {
                t.tag = p[1];
                i += p[0].len;
                matched = true;
                break;
            };
            if (!matched) return syntax(d, line, "unexpected character");
        }
        prev = t.tag;
        try out.append(a, t);
    }
}

fn parseRadix(s: []const u8, radix: u8) f64 {
    var v: f64 = 0;
    for (s) |c| {
        const dv = std.fmt.charToDigit(c, radix) catch return std.math.nan(f64);
        v = v * @as(f64, @floatFromInt(radix)) + @as(f64, @floatFromInt(dv));
    }
    return v;
}

/// A decimal literal already checked by the lexer.
fn parseDecimal(s: []const u8) f64 {
    if (s.len > 400) {
        // Absurdly long literals: the value of the first digits.
        return std.fmt.parseFloat(f64, s[0..400]) catch std.math.nan(f64);
    }
    return std.fmt.parseFloat(f64, s) catch std.math.nan(f64);
}

// Syntax tree

pub const BinOp = enum { add, sub, mul, div, mod, shl, shr, ushr, lt, gt, le, ge, eq, ne, seq, sne, band, bor, bxor, in_, instanceof };
pub const UnOp = enum { neg, pos, not, bnot, typeof, void, delete };

const Expr = struct {
    line: u32,
    data: Data,

    const Data = union(enum) {
        num: f64,
        str: []const u8,
        regex: struct { pattern: []const u8, flags: []const u8 },
        ident: []const u8,
        this,
        null_,
        true_,
        false_,
        array: []?*Expr,
        object: []Property,
        func: *Func,
        member: struct { obj: *Expr, name: []const u8 },
        index: struct { obj: *Expr, key: *Expr },
        call: struct { callee: *Expr, args: []*Expr },
        new: struct { callee: *Expr, args: []*Expr },
        unary: struct { op: UnOp, x: *Expr },
        update: struct { inc: bool, prefix: bool, target: *Expr },
        binary: struct { op: BinOp, l: *Expr, r: *Expr },
        logical: struct { and_: bool, l: *Expr, r: *Expr },
        cond: struct { t: *Expr, y: *Expr, n: *Expr },
        assign: struct { op: ?BinOp, target: *Expr, value: *Expr },
        seq: []*Expr,
    };
};

const Property = struct { key: []const u8, value: *Expr };

const Decl = struct { name: []const u8, init: ?*Expr };

const Stmt = struct {
    line: u32,
    data: Data,

    const Data = union(enum) {
        empty,
        expr: *Expr,
        vars: struct { kind: DeclKind, decls: []Decl },
        func: *Func,
        block: []*Stmt,
        if_: struct { t: *Expr, y: *Stmt, n: ?*Stmt },
        for_: struct { init: ?*Stmt, t: ?*Expr, update: ?*Expr, body: *Stmt, labels: []const []const u8 },
        for_in: struct { decl: ?DeclKind, target: *Expr, obj: *Expr, body: *Stmt, labels: []const []const u8 },
        while_: struct { t: *Expr, body: *Stmt, labels: []const []const u8 },
        do_while: struct { body: *Stmt, t: *Expr, labels: []const []const u8 },
        break_: ?[]const u8,
        continue_: ?[]const u8,
        return_: ?*Expr,
        throw_: *Expr,
        try_: struct { body: []*Stmt, param: ?[]const u8, catch_: ?[]*Stmt, finally: ?[]*Stmt },
        switch_: struct { disc: *Expr, cases: []Case, labels: []const []const u8 },
        labeled: struct { label: []const u8, body: *Stmt },
    };
};

const DeclKind = enum { var_, let, const_ };

const Case = struct { t: ?*Expr, body: []*Stmt };

const Func = struct {
    name: ?[]const u8,
    params: []const []const u8,
    body: []*Stmt,
    /// `var` names and function declarations of the body (hoisted).
    vars: []const []const u8,
    funcs: []*Func,
    uses_arguments: bool,
    line: u32,
};

/// A parsed script: the top level as a function.
pub const Script = struct {
    top: *Func,
    /// All its functions, in the order they come in the source (a
    /// context's saved state names them by their place).
    funcs: []const *Func = &.{},
    /// The text it was parsed from.
    source: []const u8 = "",
};

const Parser = struct {
    a: Allocator,
    toks: []const Token,
    pos: usize = 0,
    depth: usize = 0,
    d: *Diag,
    /// The function being parsed: its hoisted names.
    scope: *FnScope,
    /// All functions parsed, in order.
    all: std.ArrayList(*Func) = .empty,

    const FnScope = struct {
        vars: std.ArrayList([]const u8) = .empty,
        funcs: std.ArrayList(*Func) = .empty,
        uses_arguments: bool = false,
    };

    fn peek(p: *Parser) Token {
        return p.toks[p.pos];
    }

    fn peekAt(p: *Parser, n: usize) Token {
        return p.toks[@min(p.pos + n, p.toks.len - 1)];
    }

    fn next(p: *Parser) Token {
        const t = p.toks[p.pos];
        if (t.tag != .eof) p.pos += 1;
        return t;
    }

    fn eat(p: *Parser, tag: Tag) bool {
        if (p.peek().tag != tag) return false;
        p.pos += 1;
        return true;
    }

    fn expect(p: *Parser, tag: Tag, what: []const u8) !Token {
        if (p.peek().tag != tag) return p.err(what);
        return p.next();
    }

    fn err(p: *Parser, what: []const u8) error{ ScriptError, OutOfMemory } {
        const t = p.peek();
        const found: []const u8 = switch (t.tag) {
            .eof => "end of script",
            .ident => t.text,
            else => if (t.text.len > 0) t.text else @tagName(t.tag),
        };
        const msg = std.fmt.allocPrint(p.a, "syntax error: expected {s}, found {s}", .{ what, found }) catch return error.OutOfMemory;
        return syntax(p.d, t.line, msg);
    }

    fn unsupported(p: *Parser, what: []const u8) error{ ScriptError, OutOfMemory } {
        const msg = std.fmt.allocPrint(p.a, "{s} not supported", .{what}) catch return error.OutOfMemory;
        return syntax(p.d, p.peek().line, msg);
    }

    fn enter(p: *Parser) !void {
        p.depth += 1;
        if (p.depth > max_nesting) return syntax(p.d, p.peek().line, "the script nests too deeply");
    }

    fn expr(p: *Parser, line: u32, data: Expr.Data) !*Expr {
        const e = try p.a.create(Expr);
        e.* = .{ .line = line, .data = data };
        return e;
    }

    fn stmt(p: *Parser, line: u32, data: Stmt.Data) !*Stmt {
        const s = try p.a.create(Stmt);
        s.* = .{ .line = line, .data = data };
        return s;
    }

    /// End of a statement: `;`, or a line break, `}` or the end.
    fn semicolon(p: *Parser) !void {
        if (p.eat(.semi)) return;
        const t = p.peek();
        if (t.tag == .rbrace or t.tag == .eof or t.nl) return;
        return p.err(";");
    }

    fn statements(p: *Parser, end: Tag) anyerror![]*Stmt {
        var out: std.ArrayList(*Stmt) = .empty;
        while (p.peek().tag != end and p.peek().tag != .eof) try out.append(p.a, try p.statement(&.{}));
        return out.toOwnedSlice(p.a);
    }

    fn statement(p: *Parser, labels: []const []const u8) anyerror!*Stmt {
        try p.enter();
        defer p.depth -= 1;
        const t = p.peek();
        switch (t.tag) {
            .lbrace => {
                _ = p.next();
                const body = try p.statements(.rbrace);
                _ = try p.expect(.rbrace, "}");
                return p.stmt(t.line, .{ .block = body });
            },
            .semi => {
                _ = p.next();
                return p.stmt(t.line, .empty);
            },
            .kw_var, .kw_let, .kw_const => {
                const s = try p.varDecl(false);
                try p.semicolon();
                return s;
            },
            .kw_function => {
                _ = p.next();
                const f = try p.function(true);
                try p.scope.funcs.append(p.a, f);
                return p.stmt(t.line, .{ .func = f });
            },
            .kw_if => {
                _ = p.next();
                _ = try p.expect(.lparen, "(");
                const cond = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                const yes = try p.statement(&.{});
                var no: ?*Stmt = null;
                if (p.eat(.kw_else)) no = try p.statement(&.{});
                return p.stmt(t.line, .{ .if_ = .{ .t = cond, .y = yes, .n = no } });
            },
            .kw_for => return p.forStatement(labels),
            .kw_while => {
                _ = p.next();
                _ = try p.expect(.lparen, "(");
                const cond = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                const body = try p.statement(&.{});
                return p.stmt(t.line, .{ .while_ = .{ .t = cond, .body = body, .labels = labels } });
            },
            .kw_do => {
                _ = p.next();
                const body = try p.statement(&.{});
                _ = try p.expect(.kw_while, "while");
                _ = try p.expect(.lparen, "(");
                const cond = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                _ = p.eat(.semi);
                return p.stmt(t.line, .{ .do_while = .{ .body = body, .t = cond, .labels = labels } });
            },
            .kw_break, .kw_continue => {
                _ = p.next();
                var label: ?[]const u8 = null;
                if (p.peek().tag == .ident and !p.peek().nl) label = p.next().text;
                try p.semicolon();
                return p.stmt(t.line, if (t.tag == .kw_break) .{ .break_ = label } else .{ .continue_ = label });
            },
            .kw_return => {
                _ = p.next();
                var v: ?*Expr = null;
                const n = p.peek();
                if (!n.nl and n.tag != .semi and n.tag != .rbrace and n.tag != .eof) v = try p.expression(false);
                try p.semicolon();
                return p.stmt(t.line, .{ .return_ = v });
            },
            .kw_throw => {
                _ = p.next();
                if (p.peek().nl) return p.err("an expression after throw");
                const v = try p.expression(false);
                try p.semicolon();
                return p.stmt(t.line, .{ .throw_ = v });
            },
            .kw_try => {
                _ = p.next();
                _ = try p.expect(.lbrace, "{");
                const body = try p.statements(.rbrace);
                _ = try p.expect(.rbrace, "}");
                var param: ?[]const u8 = null;
                var catch_: ?[]*Stmt = null;
                var finally: ?[]*Stmt = null;
                if (p.eat(.kw_catch)) {
                    _ = try p.expect(.lparen, "(");
                    param = (try p.expect(.ident, "a name")).text;
                    _ = try p.expect(.rparen, ")");
                    _ = try p.expect(.lbrace, "{");
                    catch_ = try p.statements(.rbrace);
                    _ = try p.expect(.rbrace, "}");
                }
                if (p.eat(.kw_finally)) {
                    _ = try p.expect(.lbrace, "{");
                    finally = try p.statements(.rbrace);
                    _ = try p.expect(.rbrace, "}");
                }
                if (catch_ == null and finally == null) return p.err("catch or finally");
                return p.stmt(t.line, .{ .try_ = .{ .body = body, .param = param, .catch_ = catch_, .finally = finally } });
            },
            .kw_switch => {
                _ = p.next();
                _ = try p.expect(.lparen, "(");
                const disc = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                _ = try p.expect(.lbrace, "{");
                var cases: std.ArrayList(Case) = .empty;
                var seen_default = false;
                while (!p.eat(.rbrace)) {
                    var test_: ?*Expr = null;
                    if (p.eat(.kw_case)) {
                        test_ = try p.expression(false);
                    } else if (p.eat(.kw_default)) {
                        if (seen_default) return p.err("one default");
                        seen_default = true;
                    } else return p.err("case or default");
                    _ = try p.expect(.colon, ":");
                    var body: std.ArrayList(*Stmt) = .empty;
                    while (true) {
                        const k = p.peek().tag;
                        if (k == .kw_case or k == .kw_default or k == .rbrace or k == .eof) break;
                        try body.append(p.a, try p.statement(&.{}));
                    }
                    try cases.append(p.a, .{ .t = test_, .body = try body.toOwnedSlice(p.a) });
                }
                return p.stmt(t.line, .{ .switch_ = .{ .disc = disc, .cases = try cases.toOwnedSlice(p.a), .labels = labels } });
            },
            .kw_with => return p.unsupported("the with statement is"),
            .kw_debugger => {
                _ = p.next();
                try p.semicolon();
                return p.stmt(t.line, .empty);
            },
            .kw_reserved => return p.unsupported("classes and modules are"),
            .ident => {
                if (p.peekAt(1).tag == .colon) {
                    // A label.
                    _ = p.next();
                    _ = p.next();
                    const more = try p.a.alloc([]const u8, labels.len + 1);
                    @memcpy(more[0..labels.len], labels);
                    more[labels.len] = t.text;
                    const body = try p.statement(more);
                    return p.stmt(t.line, .{ .labeled = .{ .label = t.text, .body = body } });
                }
                const e = try p.expression(false);
                try p.semicolon();
                return p.stmt(t.line, .{ .expr = e });
            },
            else => {
                const e = try p.expression(false);
                try p.semicolon();
                return p.stmt(t.line, .{ .expr = e });
            },
        }
    }

    fn varDecl(p: *Parser, no_in: bool) anyerror!*Stmt {
        const t = p.next();
        const kind: DeclKind = switch (t.tag) {
            .kw_var => .var_,
            .kw_let => .let,
            else => .const_,
        };
        var decls: std.ArrayList(Decl) = .empty;
        while (true) {
            const n = p.peek();
            if (n.tag == .lbrace or n.tag == .lbracket) return p.unsupported("destructuring is");
            const name = (try p.expect(.ident, "a variable name")).text;
            var init: ?*Expr = null;
            if (p.eat(.assign)) init = try p.assignment(no_in);
            if (kind == .const_ and init == null and !(no_in and p.peek().tag == .kw_in)) return p.err("= after const");
            if (kind == .var_) try p.scope.vars.append(p.a, name);
            try decls.append(p.a, .{ .name = name, .init = init });
            if (!p.eat(.comma)) break;
        }
        return p.stmt(t.line, .{ .vars = .{ .kind = kind, .decls = try decls.toOwnedSlice(p.a) } });
    }

    fn forStatement(p: *Parser, labels: []const []const u8) anyerror!*Stmt {
        const t = p.next();
        if (p.peek().tag == .ident and std.mem.eql(u8, p.peek().text, "each")) return p.unsupported("for each is");
        _ = try p.expect(.lparen, "(");
        var init: ?*Stmt = null;
        const k = p.peek().tag;
        if (k == .kw_var or k == .kw_let or k == .kw_const) {
            const decl = try p.varDecl(true);
            const decls = decl.data.vars.decls;
            if (p.eat(.kw_in)) {
                if (decls.len != 1) return p.err("one variable in for-in");
                const obj = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                const body = try p.statement(&.{});
                const target = try p.expr(t.line, .{ .ident = decls[0].name });
                return p.stmt(t.line, .{ .for_in = .{ .decl = decl.data.vars.kind, .target = target, .obj = obj, .body = body, .labels = labels } });
            }
            if (p.peek().tag == .ident and std.mem.eql(u8, p.peek().text, "of")) return p.unsupported("for-of is");
            init = decl;
        } else if (k != .semi) {
            const e = try p.expression(true);
            if (p.eat(.kw_in)) {
                if (!isTarget(e)) return p.err("a name before in");
                const obj = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                const body = try p.statement(&.{});
                return p.stmt(t.line, .{ .for_in = .{ .decl = null, .target = e, .obj = obj, .body = body, .labels = labels } });
            }
            init = try p.stmt(t.line, .{ .expr = e });
        }
        _ = try p.expect(.semi, ";");
        var cond: ?*Expr = null;
        if (p.peek().tag != .semi) cond = try p.expression(false);
        _ = try p.expect(.semi, ";");
        var update: ?*Expr = null;
        if (p.peek().tag != .rparen) update = try p.expression(false);
        _ = try p.expect(.rparen, ")");
        const body = try p.statement(&.{});
        return p.stmt(t.line, .{ .for_ = .{ .init = init, .t = cond, .update = update, .body = body, .labels = labels } });
    }

    fn function(p: *Parser, declaration: bool) anyerror!*Func {
        const line = p.peek().line;
        var name: ?[]const u8 = null;
        if (p.peek().tag == .ident) {
            name = p.next().text;
        } else if (declaration) return p.err("a function name");
        _ = try p.expect(.lparen, "(");
        var params: std.ArrayList([]const u8) = .empty;
        if (!p.eat(.rparen)) {
            while (true) {
                const n = p.peek();
                if (n.tag == .lbrace or n.tag == .lbracket) return p.unsupported("destructuring is");
                try params.append(p.a, (try p.expect(.ident, "a parameter name")).text);
                if (p.peek().tag == .assign) return p.unsupported("default parameters are");
                if (p.eat(.rparen)) break;
                _ = try p.expect(.comma, ", or )");
            }
        }
        _ = try p.expect(.lbrace, "{");
        var scope: FnScope = .{};
        const saved = p.scope;
        p.scope = &scope;
        const body = p.statements(.rbrace) catch |e| {
            p.scope = saved;
            return e;
        };
        p.scope = saved;
        _ = try p.expect(.rbrace, "}");
        const f = try p.a.create(Func);
        f.* = .{
            .name = name,
            .params = try params.toOwnedSlice(p.a),
            .body = body,
            .vars = try scope.vars.toOwnedSlice(p.a),
            .funcs = try scope.funcs.toOwnedSlice(p.a),
            .uses_arguments = scope.uses_arguments,
            .line = line,
        };
        try p.all.append(p.a, f);
        return f;
    }

    fn expression(p: *Parser, no_in: bool) anyerror!*Expr {
        const first = try p.assignment(no_in);
        if (p.peek().tag != .comma) return first;
        var list: std.ArrayList(*Expr) = .empty;
        try list.append(p.a, first);
        while (p.eat(.comma)) try list.append(p.a, try p.assignment(no_in));
        return p.expr(first.line, .{ .seq = try list.toOwnedSlice(p.a) });
    }

    fn isTarget(e: *const Expr) bool {
        return switch (e.data) {
            .ident, .member, .index => true,
            else => false,
        };
    }

    fn assignment(p: *Parser, no_in: bool) anyerror!*Expr {
        try p.enter();
        defer p.depth -= 1;
        const lhs = try p.conditional(no_in);
        const t = p.peek();
        const op: ?BinOp = switch (t.tag) {
            .assign => null,
            .plus_eq => .add,
            .minus_eq => .sub,
            .star_eq => .mul,
            .slash_eq => .div,
            .percent_eq => .mod,
            .shl_eq => .shl,
            .shr_eq => .shr,
            .ushr_eq => .ushr,
            .amp_eq => .band,
            .pipe_eq => .bor,
            .caret_eq => .bxor,
            .arrow => return p.unsupported("arrow functions are"),
            else => return lhs,
        };
        _ = p.next();
        if (!isTarget(lhs)) return syntax(p.d, t.line, "invalid assignment target");
        const rhs = try p.assignment(no_in);
        return p.expr(t.line, .{ .assign = .{ .op = op, .target = lhs, .value = rhs } });
    }

    fn conditional(p: *Parser, no_in: bool) anyerror!*Expr {
        const c = try p.binary(0, no_in);
        if (!p.eat(.question)) return c;
        const y = try p.assignment(false);
        _ = try p.expect(.colon, ":");
        const n = try p.assignment(no_in);
        return p.expr(c.line, .{ .cond = .{ .t = c, .y = y, .n = n } });
    }

    const Level = []const struct { Tag, Kind };
    const Kind = union(enum) { bin: BinOp, and_, or_ };
    const levels = [_]Level{
        &.{.{ .or2, .or_ }},
        &.{.{ .and2, .and_ }},
        &.{.{ .pipe, .{ .bin = .bor } }},
        &.{.{ .caret, .{ .bin = .bxor } }},
        &.{.{ .amp, .{ .bin = .band } }},
        &.{ .{ .eq2, .{ .bin = .eq } }, .{ .ne, .{ .bin = .ne } }, .{ .eq3, .{ .bin = .seq } }, .{ .ne2, .{ .bin = .sne } } },
        &.{ .{ .lt, .{ .bin = .lt } }, .{ .gt, .{ .bin = .gt } }, .{ .le, .{ .bin = .le } }, .{ .ge, .{ .bin = .ge } }, .{ .kw_instanceof, .{ .bin = .instanceof } }, .{ .kw_in, .{ .bin = .in_ } } },
        &.{ .{ .shl, .{ .bin = .shl } }, .{ .shr, .{ .bin = .shr } }, .{ .ushr, .{ .bin = .ushr } } },
        &.{ .{ .plus, .{ .bin = .add } }, .{ .minus, .{ .bin = .sub } } },
        &.{ .{ .star, .{ .bin = .mul } }, .{ .slash, .{ .bin = .div } }, .{ .percent, .{ .bin = .mod } } },
    };

    fn binary(p: *Parser, level: usize, no_in: bool) anyerror!*Expr {
        if (level == levels.len) return p.unary();
        var lhs = try p.binary(level + 1, no_in);
        outer: while (true) {
            const t = p.peek();
            if (no_in and t.tag == .kw_in) break;
            for (levels[level]) |entry| if (t.tag == entry[0]) {
                _ = p.next();
                try p.enter();
                defer p.depth -= 1;
                const rhs = try p.binary(level + 1, no_in);
                lhs = switch (entry[1]) {
                    .bin => |op| try p.expr(t.line, .{ .binary = .{ .op = op, .l = lhs, .r = rhs } }),
                    .and_ => try p.expr(t.line, .{ .logical = .{ .and_ = true, .l = lhs, .r = rhs } }),
                    .or_ => try p.expr(t.line, .{ .logical = .{ .and_ = false, .l = lhs, .r = rhs } }),
                };
                continue :outer;
            };
            break;
        }
        return lhs;
    }

    fn unary(p: *Parser) anyerror!*Expr {
        const t = p.peek();
        const op: ?UnOp = switch (t.tag) {
            .minus => .neg,
            .plus => .pos,
            .bang => .not,
            .tilde => .bnot,
            .kw_typeof => .typeof,
            .kw_void => .void,
            .kw_delete => .delete,
            else => null,
        };
        try p.enter();
        defer p.depth -= 1;
        if (op) |o| {
            _ = p.next();
            return p.expr(t.line, .{ .unary = .{ .op = o, .x = try p.unary() } });
        }
        if (t.tag == .inc or t.tag == .dec) {
            _ = p.next();
            const target = try p.unary();
            if (!isTarget(target)) return syntax(p.d, t.line, "invalid increment target");
            return p.expr(t.line, .{ .update = .{ .inc = t.tag == .inc, .prefix = true, .target = target } });
        }
        const e = try p.postfix();
        const n = p.peek();
        if ((n.tag == .inc or n.tag == .dec) and !n.nl) {
            _ = p.next();
            if (!isTarget(e)) return syntax(p.d, n.line, "invalid increment target");
            return p.expr(n.line, .{ .update = .{ .inc = n.tag == .inc, .prefix = false, .target = e } });
        }
        return e;
    }

    fn args(p: *Parser) anyerror![]*Expr {
        var out: std.ArrayList(*Expr) = .empty;
        if (p.eat(.rparen)) return out.toOwnedSlice(p.a);
        while (true) {
            try out.append(p.a, try p.assignment(false));
            if (p.eat(.rparen)) break;
            _ = try p.expect(.comma, ", or )");
            if (p.eat(.rparen)) break;
        }
        return out.toOwnedSlice(p.a);
    }

    fn postfix(p: *Parser) anyerror!*Expr {
        var e: *Expr = undefined;
        if (p.peek().tag == .kw_new) {
            const t = p.next();
            try p.enter();
            defer p.depth -= 1;
            // new Callee(args): the callee without calls.
            var callee = try p.primary();
            while (true) {
                if (p.eat(.dot)) {
                    const n = p.next();
                    if (n.tag != .ident and keyword(n.text) == null) return p.err("a property name");
                    callee = try p.expr(n.line, .{ .member = .{ .obj = callee, .name = n.text } });
                } else if (p.eat(.lbracket)) {
                    const k = try p.expression(false);
                    _ = try p.expect(.rbracket, "]");
                    callee = try p.expr(t.line, .{ .index = .{ .obj = callee, .key = k } });
                } else break;
            }
            const a: []*Expr = if (p.eat(.lparen)) try p.args() else &.{};
            e = try p.expr(t.line, .{ .new = .{ .callee = callee, .args = a } });
        } else e = try p.primary();
        while (true) {
            const t = p.peek();
            switch (t.tag) {
                .dot => {
                    _ = p.next();
                    const n = p.next();
                    if (n.tag != .ident and keyword(n.text) == null) return p.err("a property name");
                    e = try p.expr(n.line, .{ .member = .{ .obj = e, .name = n.text } });
                },
                .lbracket => {
                    _ = p.next();
                    const k = try p.expression(false);
                    _ = try p.expect(.rbracket, "]");
                    e = try p.expr(t.line, .{ .index = .{ .obj = e, .key = k } });
                },
                .lparen => {
                    _ = p.next();
                    try p.enter();
                    defer p.depth -= 1;
                    e = try p.expr(t.line, .{ .call = .{ .callee = e, .args = try p.args() } });
                },
                else => break,
            }
        }
        return e;
    }

    fn propertyKey(p: *Parser) ![]const u8 {
        const t = p.next();
        return switch (t.tag) {
            .ident, .str => t.text,
            .num => try numberToString(p.a, t.num),
            else => if (keyword(t.text) != null) t.text else {
                p.pos -= 1;
                return p.err("a property name");
            },
        };
    }

    fn primary(p: *Parser) anyerror!*Expr {
        const t = p.next();
        switch (t.tag) {
            .num => return p.expr(t.line, .{ .num = t.num }),
            .str => return p.expr(t.line, .{ .str = t.text }),
            .regex => return p.expr(t.line, .{ .regex = .{ .pattern = t.text, .flags = t.flags } }),
            .ident => {
                if (std.mem.eql(u8, t.text, "arguments")) p.scope.uses_arguments = true;
                if (p.peek().tag == .arrow) return p.unsupported("arrow functions are");
                return p.expr(t.line, .{ .ident = t.text });
            },
            .kw_this => return p.expr(t.line, .this),
            .kw_null => return p.expr(t.line, .null_),
            .kw_true => return p.expr(t.line, .true_),
            .kw_false => return p.expr(t.line, .false_),
            .kw_function => return p.expr(t.line, .{ .func = try p.function(false) }),
            .lparen => {
                if (p.peek().tag == .rparen) return p.unsupported("arrow functions are");
                const e = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                if (p.peek().tag == .arrow) return p.unsupported("arrow functions are");
                return e;
            },
            .lbracket => {
                var items: std.ArrayList(?*Expr) = .empty;
                while (true) {
                    if (p.eat(.rbracket)) break;
                    if (p.peek().tag == .comma) {
                        _ = p.next();
                        try items.append(p.a, null);
                        continue;
                    }
                    try items.append(p.a, try p.assignment(false));
                    if (p.eat(.rbracket)) break;
                    _ = try p.expect(.comma, ", or ]");
                }
                return p.expr(t.line, .{ .array = try items.toOwnedSlice(p.a) });
            },
            .lbrace => {
                var props: std.ArrayList(Property) = .empty;
                while (!p.eat(.rbrace)) {
                    const k = p.peek();
                    if (k.tag == .ident and (std.mem.eql(u8, k.text, "get") or std.mem.eql(u8, k.text, "set")) and p.peekAt(1).tag != .colon and p.peekAt(1).tag != .comma and p.peekAt(1).tag != .rbrace)
                        return p.unsupported("getters and setters are");
                    const key = try p.propertyKey();
                    if (p.peek().tag != .colon) return p.err(":");
                    _ = p.next();
                    try props.append(p.a, .{ .key = key, .value = try p.assignment(false) });
                    if (p.eat(.rbrace)) break;
                    _ = try p.expect(.comma, ", or }");
                }
                return p.expr(t.line, .{ .object = try props.toOwnedSlice(p.a) });
            },
            .kw_reserved => {
                p.pos -= 1;
                return p.unsupported("classes are");
            },
            else => {
                p.pos -= @intFromBool(t.tag != .eof);
                return p.err("an expression");
            },
        }
    }
};

/// Parse a script; error.ScriptError (described in `d`) when it is not
/// valid (or uses what is not supported).
pub fn parse(a: Allocator, src: []const u8, d: *Diag) (error{ ScriptError, OutOfMemory })!Script {
    if (src.len > max_source) return syntax(d, 0, "the script is too long");
    const toks = lex(a, src, d) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.ScriptError,
    };
    var scope: Parser.FnScope = .{};
    var p: Parser = .{ .a = a, .toks = toks, .d = d, .scope = &scope };
    const body = p.statements(.eof) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.ScriptError => error.ScriptError,
        else => syntax(d, p.peek().line, "syntax error"),
    };
    const top = try a.create(Func);
    top.* = .{
        .name = null,
        .params = &.{},
        .body = body,
        .vars = try scope.vars.toOwnedSlice(a),
        .funcs = try scope.funcs.toOwnedSlice(a),
        .uses_arguments = false,
        .line = 1,
    };
    return .{ .top = top, .funcs = p.all.items, .source = src };
}

// Values

/// Errors of a run: sandbox errors, and a JavaScript exception in flight
/// (`Interp.thrown`), which only `try` statements catch.
pub const Error = sandbox.Error;
const Err = sandbox.Error || error{Throw};

pub const Value = union(enum) {
    undefined,
    null,
    boolean: bool,
    number: f64,
    /// WTF-8 text.
    string: []const u8,
    object: *Object,

    fn num(x: f64) Value {
        return .{ .number = x };
    }
    fn str(s: []const u8) Value {
        return .{ .string = s };
    }
    fn boolean_(b: bool) Value {
        return .{ .boolean = b };
    }
};

pub const Class = enum { object, array, arguments, function, error_, boolean, number, string, date, regexp, host, list, math };

const Prop = struct {
    key: []const u8,
    value: Value,
    enumerable: bool = true,
};

const NativeFn = *const fn (it: *Interp, c: Call) Err!Value;

/// A built-in property, made when first used.
const Native = struct {
    name: []const u8,
    /// A method (`len` parameters) ...
    f: ?NativeFn = null,
    len: u8 = 0,
    /// ... or another value.
    make: ?*const fn (it: *Interp) Err!Value = null,
};

const Call = struct {
    this: Value,
    args: []const Value,
    callee: *Object,
    construct: bool = false,

    fn arg(c: Call, i: usize) Value {
        return if (i < c.args.len) c.args[i] else .undefined;
    }
};

const Fun = union(enum) {
    script: struct { f: *const Func, env: *Env },
    native: struct { f: NativeFn, len: u8 = 0, name: []const u8 = "", data: Value = .undefined },
    bound: struct { target: *Object, this: Value, args: []const Value },
    host: struct { obj: Ref, name: []const u8 },
};

pub const Object = struct {
    class: Class = .object,
    proto: ?*Object = null,
    props: std.ArrayList(Prop) = .empty,
    /// Key to position in `props`, once there are many.
    index: std.StringHashMapUnmanaged(u32) = .empty,
    natives: []const Native = &.{},
    /// Array elements.
    items: std.ArrayList(Value) = .empty,
    /// The primitive of a Boolean, Number or String object; a Date's
    /// time value.
    prim: Value = .undefined,
    fun: ?Fun = null,
    /// A host object, or host objects (`list`).
    ref: ?Ref = null,
    refs: []const Ref = &.{},
    re: ?*Regex = null,

    fn findProp(o: *Object, key: []const u8) ?*Prop {
        if (o.props.items.len > 8) {
            const i = o.index.get(key) orelse return null;
            return &o.props.items[i];
        }
        for (o.props.items) |*p| if (std.mem.eql(u8, p.key, key)) return p;
        return null;
    }

    fn addProp(o: *Object, a: Allocator, key: []const u8, v: Value, enumerable: bool) !void {
        try o.props.append(a, .{ .key = key, .value = v, .enumerable = enumerable });
        const n = o.props.items.len;
        if (n == 9) {
            for (o.props.items, 0..) |p, i| try o.index.put(a, p.key, @intCast(i));
        } else if (n > 9) try o.index.put(a, key, @intCast(n - 1));
    }

    fn removeProp(o: *Object, a: Allocator, key: []const u8) !bool {
        for (o.props.items, 0..) |p, i| if (std.mem.eql(u8, p.key, key)) {
            _ = o.props.orderedRemove(i);
            o.index.clearRetainingCapacity();
            if (o.props.items.len > 8) {
                for (o.props.items, 0..) |q, j| try o.index.put(a, q.key, @intCast(j));
            }
            return true;
        };
        return false;
    }

    fn callable(o: *const Object) bool {
        return o.fun != null;
    }
};

const Binding = struct {
    name: []const u8,
    value: Value,
    kind: DeclKind = .var_,
};

const Env = struct {
    parent: ?*Env,
    vars: std.ArrayList(Binding) = .empty,

    fn find(env: *Env, name: []const u8) ?*Binding {
        var e: ?*Env = env;
        while (e) |x| : (e = x.parent) {
            for (x.vars.items) |*b| if (std.mem.eql(u8, b.name, name)) return b;
        }
        return null;
    }

    fn own(env: *Env, name: []const u8) ?*Binding {
        for (env.vars.items) |*b| if (std.mem.eql(u8, b.name, name)) return b;
        return null;
    }
};

const Flow = enum { normal, break_, continue_, return_ };

const Proto = enum { object, function, array, string, number, boolean, date, regexp, error_, type_error, range_error, syntax_error, reference_error, eval_error, uri_error };

const ErrorKind = enum { error_, type_error, range_error, syntax_error, reference_error, eval_error, uri_error };

fn errorName(k: ErrorKind) []const u8 {
    return switch (k) {
        .error_ => "Error",
        .type_error => "TypeError",
        .range_error => "RangeError",
        .syntax_error => "SyntaxError",
        .reference_error => "ReferenceError",
        .eval_error => "EvalError",
        .uri_error => "URIError",
    };
}

fn errorProto(k: ErrorKind) Proto {
    return switch (k) {
        .error_ => .error_,
        .type_error => .type_error,
        .range_error => .range_error,
        .syntax_error => .syntax_error,
        .reference_error => .reference_error,
        .eval_error => .eval_error,
        .uri_error => .uri_error,
    };
}

pub const Interp = struct {
    a: Allocator,
    host: Host,
    budget: *sandbox.Budget,
    d: *Diag,
    global_env: *Env,
    global: *Object,
    protos: [@backingInt(Proto.uri_error) + 1]?*Object = @splat(null),
    this_val: Value = .undefined,
    flow: Flow = .normal,
    label: ?[]const u8 = null,
    ret: Value = .undefined,
    /// The exception in flight.
    thrown: Value = .undefined,
    line: u32 = 0,
    throw_line: u32 = 0,
    /// The completion value of the script (its last expression statement).
    last: Value = .undefined,
    calls: u32 = 0,
    wrappers: std.AutoHashMapUnmanaged(usize, *Object) = .empty,
    script_objects: std.AutoHashMapUnmanaged(usize, *Object) = .empty,
    seed: u64 = 0x2545F4914F6CDD1D,

    // Errors and exceptions

    /// Throw a new error object of `kind`.
    fn throwError(it: *Interp, kind: ErrorKind, comptime f: []const u8, args: anytype) Err {
        const msg = std.fmt.allocPrint(it.a, f, args) catch return error.OutOfMemory;
        const o = try it.makeError(kind, msg);
        return it.throwValue(.{ .object = o });
    }

    fn throwValue(it: *Interp, v: Value) Err {
        it.thrown = v;
        it.throw_line = it.line;
        return error.Throw;
    }

    fn makeError(it: *Interp, kind: ErrorKind, msg: []const u8) Err!*Object {
        const o = try it.newObject(errorProto(kind));
        o.class = .error_;
        try o.addProp(it.a, "message", .{ .string = msg }, false);
        return o;
    }

    /// A host failure (error.ScriptError, described in the diag) as an
    /// exception scripts can catch.
    fn hostError(it: *Interp, e: sandbox.Error) Err {
        if (e != error.ScriptError) return e;
        const msg = it.host.diag().message;
        return it.throwError(.error_, "{s}", .{if (msg.len > 0) msg else "the form refused the operation"});
    }

    fn checkLen(it: *Interp, n: usize) Err!void {
        if (n > it.budget.limits.max_string) return it.throwError(.range_error, "string too long", .{});
    }

    // Objects

    fn proto(it: *Interp, p: Proto) Err!*Object {
        const i = @backingInt(p);
        if (it.protos[i]) |o| return o;
        const o = try it.a.create(Object);
        o.* = .{};
        it.protos[i] = o;
        switch (p) {
            .object => o.natives = &object_proto,
            .function => {
                o.proto = try it.proto(.object);
                o.natives = &function_proto;
                o.class = .function;
                o.fun = .{ .native = .{ .f = nopFn } };
            },
            .array => {
                o.proto = try it.proto(.object);
                o.natives = &array_proto;
                o.class = .array;
            },
            .string => {
                o.proto = try it.proto(.object);
                o.natives = &string_proto;
                o.class = .string;
                o.prim = .{ .string = "" };
            },
            .number => {
                o.proto = try it.proto(.object);
                o.natives = &number_proto;
                o.class = .number;
                o.prim = .{ .number = 0 };
            },
            .boolean => {
                o.proto = try it.proto(.object);
                o.natives = &boolean_proto;
                o.class = .boolean;
                o.prim = .{ .boolean = false };
            },
            .date => {
                o.proto = try it.proto(.object);
                o.natives = &date_proto;
            },
            .regexp => {
                o.proto = try it.proto(.object);
                o.natives = &regexp_proto;
            },
            .error_ => {
                o.proto = try it.proto(.object);
                o.natives = &error_proto;
                try o.addProp(it.a, "name", .{ .string = "Error" }, false);
                try o.addProp(it.a, "message", .{ .string = "" }, false);
            },
            else => {
                o.proto = try it.proto(.error_);
                const kind: ErrorKind = switch (p) {
                    .type_error => .type_error,
                    .range_error => .range_error,
                    .syntax_error => .syntax_error,
                    .reference_error => .reference_error,
                    .eval_error => .eval_error,
                    else => .uri_error,
                };
                try o.addProp(it.a, "name", .{ .string = errorName(kind) }, false);
                try o.addProp(it.a, "message", .{ .string = "" }, false);
            },
        }
        return o;
    }

    fn newObject(it: *Interp, p: ?Proto) Err!*Object {
        const o = try it.a.create(Object);
        o.* = .{ .proto = if (p) |x| try it.proto(x) else null };
        return o;
    }

    fn newArray(it: *Interp, items: []const Value) Err!*Object {
        const o = try it.newObject(.array);
        o.class = .array;
        try o.items.appendSlice(it.a, items);
        return o;
    }

    fn newFunction(it: *Interp, f: NativeFn, len: u8, name: []const u8) Err!*Object {
        const o = try it.newObject(.function);
        o.class = .function;
        o.fun = .{ .native = .{ .f = f, .len = len, .name = name } };
        return o;
    }

    fn newClosure(it: *Interp, f: *const Func, env: *Env) Err!*Object {
        const o = try it.newObject(.function);
        o.class = .function;
        var scope = env;
        if (f.name) |name| {
            // A named function expression sees its own name.
            scope = try it.a.create(Env);
            scope.* = .{ .parent = env };
            try scope.vars.append(it.a, .{ .name = name, .value = .{ .object = o } });
        }
        o.fun = .{ .script = .{ .f = f, .env = scope } };
        return o;
    }

    /// The wrapper object of a host object (one per object, so identity
    /// holds).
    fn wrap(it: *Interp, r: Ref) Err!*Object {
        const key = @intFromPtr(r.ptr) ^ (@as(usize, r.kind) << 1);
        if (it.wrappers.get(key)) |o| if (o.ref.?.eql(r)) return o;
        const o = try it.newObject(.object);
        o.class = .host;
        o.ref = r;
        try it.wrappers.put(it.a, key, o);
        return o;
    }

    fn fromHost(it: *Interp, v: HValue) Err!Value {
        return switch (v) {
            .undefined => .undefined,
            .null => .null,
            .boolean => |b| .{ .boolean = b },
            .number => |x| .{ .number = x },
            .string => |s| .{ .string = s },
            .ref => |r| .{ .object = try it.wrap(r) },
            .list => |refs| blk: {
                const o = try it.newObject(.object);
                o.class = .list;
                o.refs = refs;
                o.natives = &list_natives;
                break :blk .{ .object = o };
            },
            .method => |m| blk: {
                const o = try it.newObject(.function);
                o.class = .function;
                o.fun = .{ .host = .{ .obj = m.obj, .name = m.name } };
                break :blk .{ .object = o };
            },
            .script => |so| .{ .object = try it.scriptObject(so.key, so.text, so.javascript) },
            .array => |items| blk: {
                try it.budget.step(items.len / 16);
                const o = try it.newArray(&.{});
                try o.items.ensureTotalCapacity(it.a, items.len);
                for (items) |x| o.items.appendAssumeCapacity(try it.fromHost(x));
                break :blk .{ .object = o };
            },
            .object => |members| blk: {
                try it.budget.step(members.len / 16);
                const o = try it.newObject(.object);
                for (members) |m| try it.put(o, m.key, try it.fromHost(m.value));
                break :blk .{ .object = o };
            },
        };
    }

    /// An array or plain object by value, for hosts that take them; nested
    /// ones down to a depth of 8 (deeper ones, and cycles, end as
    /// undefined).
    fn toHostStructured(it: *Interp, o: *Object, depth: usize) Err!HValue {
        if (depth >= 8) return .undefined;
        if (o.class == .array) {
            try it.budget.step(1 + o.items.items.len / 16);
            const out = try it.a.alloc(HValue, o.items.items.len);
            for (o.items.items, out) |x, *y| y.* = try it.elementToHost(x, depth + 1);
            return .{ .array = out };
        }
        try it.budget.step(1 + o.props.items.len / 16);
        var members: std.ArrayList(sandbox.Member) = .empty;
        for (o.props.items) |p| if (p.enumerable) {
            try members.append(it.a, .{ .key = p.key, .value = try it.elementToHost(p.value, depth + 1) });
        };
        return .{ .object = members.items };
    }

    fn elementToHost(it: *Interp, v: Value, depth: usize) Err!HValue {
        if (v == .object and (v.object.class == .array or v.object.class == .object) and v.object.fun == null)
            return it.toHostStructured(v.object, depth);
        return it.toHost(v);
    }

    /// A script object: its source run once (per run) in a scope of its
    /// own, as an object of its top-level variables and functions.
    fn scriptObject(it: *Interp, key: *const anyopaque, text: []const u8, javascript: bool) Err!*Object {
        if (it.script_objects.get(@intFromPtr(key))) |o| return o;
        if (!javascript) return it.throwError(.type_error, "script objects in FormCalc are not supported", .{});
        var d: Diag = .{};
        const script = parse(it.a, text, &d) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.ScriptError => it.throwError(.syntax_error, "in a script object, line {d}: {s}", .{ d.line, d.message }),
        };
        const o = try it.newObject(.object);
        try it.script_objects.put(it.a, @intFromPtr(key), o);
        const env = try it.a.create(Env);
        env.* = .{ .parent = null };
        const f = script.top;
        for (f.vars) |name| if (env.own(name) == null) try env.vars.append(it.a, .{ .name = name, .value = .undefined });
        for (f.funcs) |g| try it.declare(env, g.name.?, .{ .object = try it.newClosure(g, env) }, .var_);
        const saved_this = it.this_val;
        const saved_line = it.line;
        it.calls += 1;
        defer {
            it.calls -= 1;
            it.this_val = saved_this;
            it.line = saved_line;
        }
        for (f.body) |s| {
            try it.exec(env, s);
            if (it.flow != .normal) {
                it.flow = .normal;
                break;
            }
        }
        for (env.vars.items) |b| try it.put(o, b.name, b.value);
        return o;
    }

    fn toHost(it: *Interp, v: Value) Err!HValue {
        return switch (v) {
            .undefined => .undefined,
            .null => .null,
            .boolean => |b| .{ .boolean = b },
            .number => |x| .{ .number = x },
            .string => |s| .{ .string = s },
            .object => |o| switch (o.class) {
                .host => .{ .ref = o.ref.? },
                .list => .{ .list = o.refs },
                .array, .object => if (it.host.vt.structured and o.fun == null) try it.toHostStructured(o, 0) else .{ .string = try it.toString(v) },
                else => if (o.fun) |f| switch (f) {
                    .host => |m| .{ .method = .{ .obj = m.obj, .name = m.name } },
                    else => .{ .string = try it.toString(v) },
                } else .{ .string = try it.toString(v) },
            },
        };
    }

    // Conversions

    fn toBoolean(v: Value) bool {
        return switch (v) {
            .undefined, .null => false,
            .boolean => |b| b,
            .number => |x| !(x == 0 or std.math.isNan(x)),
            .string => |s| s.len > 0,
            .object => true,
        };
    }

    fn toPrimitive(it: *Interp, v: Value, hint_string: bool) Err!Value {
        const o = switch (v) {
            .object => |o| o,
            else => return v,
        };
        if (o.class == .host) {
            const name = (it.host.get(it.a, o.ref.?, "className") catch null) orelse HValue{ .string = "XFAObject" };
            const cls = switch (name) {
                .string => |s| s,
                else => "XFAObject",
            };
            return .{ .string = try std.fmt.allocPrint(it.a, "[object {s}]", .{cls}) };
        }
        if (o.class == .list) return .{ .string = "[object XFAObject]" };
        const first: []const u8 = if (hint_string or o.class == .date) "toString" else "valueOf";
        const second: []const u8 = if (hint_string or o.class == .date) "valueOf" else "toString";
        for ([_][]const u8{ first, second }) |name| {
            const f = try it.get(o, name);
            if (f == .object and f.object.callable()) {
                const r = try it.callFunction(f, v, &.{});
                if (r != .object) return r;
            }
        }
        return it.throwError(.type_error, "cannot convert object to primitive value", .{});
    }

    fn toNumber(it: *Interp, v: Value) Err!f64 {
        return switch (v) {
            .undefined => std.math.nan(f64),
            .null => 0,
            .boolean => |b| if (b) 1 else 0,
            .number => |x| x,
            .string => |s| stringToNumber(s),
            .object => it.toNumber(try it.toPrimitive(v, false)),
        };
    }

    fn toString(it: *Interp, v: Value) Err![]const u8 {
        return switch (v) {
            .undefined => "undefined",
            .null => "null",
            .boolean => |b| if (b) "true" else "false",
            .number => |x| try numberToString(it.a, x),
            .string => |s| s,
            .object => it.toString(try it.toPrimitive(v, true)),
        };
    }

    fn toObject(it: *Interp, v: Value) Err!*Object {
        switch (v) {
            .undefined, .null => return it.throwError(.type_error, "cannot convert {s} to object", .{if (v == .null) "null" else "undefined"}),
            .object => |o| return o,
            .boolean => {
                const o = try it.newObject(.boolean);
                o.class = .boolean;
                o.prim = v;
                return o;
            },
            .number => {
                const o = try it.newObject(.number);
                o.class = .number;
                o.prim = v;
                return o;
            },
            .string => {
                const o = try it.newObject(.string);
                o.class = .string;
                o.prim = v;
                return o;
            },
        }
    }

    fn toInteger(it: *Interp, v: Value) Err!f64 {
        const x = try it.toNumber(v);
        if (std.math.isNan(x)) return 0;
        if (std.math.isInf(x)) return x;
        return @trunc(x);
    }

    fn toInt32(it: *Interp, v: Value) Err!i32 {
        return int32(try it.toNumber(v));
    }

    fn toUint32(it: *Interp, v: Value) Err!u32 {
        return uint32(try it.toNumber(v));
    }

    fn typeOf(v: Value) []const u8 {
        return switch (v) {
            .undefined => "undefined",
            .null => "object",
            .boolean => "boolean",
            .number => "number",
            .string => "string",
            .object => |o| if (o.callable()) "function" else "object",
        };
    }

    // Properties

    fn getOwn(it: *Interp, o: *Object, key: []const u8) Err!?Value {
        switch (o.class) {
            .array, .arguments => {
                if (std.mem.eql(u8, key, "length")) return Value.num(@floatFromInt(o.items.items.len));
                if (arrayIndex(key)) |i| return if (i < o.items.items.len) o.items.items[i] else null;
            },
            .string => {
                const s = o.prim.string;
                if (std.mem.eql(u8, key, "length")) return Value.num(@floatFromInt(utf16Len(s)));
                if (arrayIndex(key)) |i| return try it.charAt(s, i);
            },
            .function => {
                if (std.mem.eql(u8, key, "length")) return Value.num(@floatFromInt(switch (o.fun.?) {
                    .script => |s| s.f.params.len,
                    .native => |n| n.len,
                    else => 0,
                }));
                if (std.mem.eql(u8, key, "prototype") and o.fun.? == .script and o.findProp(key) == null) {
                    const p = try it.newObject(.object);
                    try p.addProp(it.a, "constructor", .{ .object = o }, false);
                    try o.addProp(it.a, "prototype", .{ .object = p }, false);
                    return .{ .object = p };
                }
            },
            .regexp => {
                const re = o.re.?;
                if (std.mem.eql(u8, key, "source")) return Value.str(re.source);
                if (std.mem.eql(u8, key, "global")) return Value.boolean_(re.global);
                if (std.mem.eql(u8, key, "ignoreCase")) return Value.boolean_(re.ignore_case);
                if (std.mem.eql(u8, key, "multiline")) return Value.boolean_(re.multiline);
            },
            .list => {
                if (std.mem.eql(u8, key, "length")) return Value.num(@floatFromInt(o.refs.len));
                if (arrayIndex(key)) |i| return if (i < o.refs.len) Value{ .object = try it.wrap(o.refs[i]) } else null;
            },
            .host => {
                if (o.findProp(key)) |p| return p.value;
                const got = it.host.get(it.a, o.ref.?, key) catch |e| return it.hostError(e);
                if (got) |v| return try it.fromHost(v);
                return null;
            },
            else => {},
        }
        if (o.findProp(key)) |p| return p.value;
        for (o.natives) |n| if (std.mem.eql(u8, n.name, key)) {
            const v: Value = if (n.f) |f| .{ .object = try it.newFunction(f, n.len, n.name) } else try n.make.?(it);
            try o.addProp(it.a, n.name, v, false);
            return v;
        };
        return null;
    }

    fn get(it: *Interp, o0: *Object, key: []const u8) Err!Value {
        var o: ?*Object = o0;
        var n: usize = 0;
        while (o) |x| : (o = x.proto) {
            if (try it.getOwn(x, key)) |v| return v;
            n += 1;
            if (n > 10_000) break;
        }
        return .undefined;
    }

    fn has(it: *Interp, o0: *Object, key: []const u8) Err!bool {
        var o: ?*Object = o0;
        var n: usize = 0;
        while (o) |x| : (o = x.proto) {
            if (try it.getOwn(x, key) != null) return true;
            n += 1;
            if (n > 10_000) break;
        }
        return false;
    }

    /// `v[key]` for any value.
    fn getValue(it: *Interp, v: Value, key: []const u8) Err!Value {
        switch (v) {
            .undefined, .null => return it.throwError(.type_error, "cannot read property '{s}' of {s}", .{ key, if (v == .null) "null" else "undefined" }),
            .string => |s| {
                if (std.mem.eql(u8, key, "length")) return Value.num(@floatFromInt(utf16Len(s)));
                if (arrayIndex(key)) |i| return (try it.charAt(s, i)) orelse .undefined;
                return it.get(try it.proto(.string), key);
            },
            .number => return it.get(try it.proto(.number), key),
            .boolean => return it.get(try it.proto(.boolean), key),
            .object => |o| return it.get(o, key),
        }
    }

    /// `v[k]`, with fast paths for array indexes.
    fn getIndexed(it: *Interp, v: Value, k: Value) Err!Value {
        if (k == .number and v == .object) {
            const o = v.object;
            if (o.class == .array or o.class == .arguments) {
                if (numberIndex(k.number)) |i| return if (i < o.items.items.len) o.items.items[i] else .undefined;
            }
        }
        return it.getValue(v, try it.toPropertyKey(k));
    }

    fn toPropertyKey(it: *Interp, k: Value) Err![]const u8 {
        if (k == .number) {
            if (numberIndex(k.number)) |i| return std.fmt.allocPrint(it.a, "{d}", .{i}) catch error.OutOfMemory;
        }
        return it.toString(k);
    }

    fn put(it: *Interp, o: *Object, key: []const u8, v: Value) Err!void {
        switch (o.class) {
            .array, .arguments => {
                if (std.mem.eql(u8, key, "length")) {
                    const x = try it.toNumber(v);
                    const n = numberIndex(x) orelse return it.throwError(.range_error, "invalid array length", .{});
                    return it.setLength(o, n);
                }
                if (arrayIndex(key)) |i| return it.setItem(o, i, v);
            },
            .string => if (std.mem.eql(u8, key, "length") or arrayIndex(key) != null) return,
            .host => {
                if (o.findProp(key) == null) {
                    const hv = try it.toHost(v);
                    if (it.host.set(it.a, o.ref.?, key, hv) catch |e| return it.hostError(e)) return;
                }
            },
            .list => if (std.mem.eql(u8, key, "length") or arrayIndex(key) != null) return,
            .function => if (std.mem.eql(u8, key, "length")) return,
            .regexp => if (std.mem.eql(u8, key, "source") or std.mem.eql(u8, key, "global")) return,
            else => {},
        }
        if (o.findProp(key)) |p| {
            p.value = v;
            return;
        }
        // A built-in not yet made: make it first so it keeps its place.
        for (o.natives) |n| if (std.mem.eql(u8, n.name, key)) {
            try o.addProp(it.a, n.name, v, false);
            return;
        };
        try o.addProp(it.a, key, v, true);
    }

    fn setItem(it: *Interp, o: *Object, i: usize, v: Value) Err!void {
        if (i < o.items.items.len) {
            o.items.items[i] = v;
            return;
        }
        if (i >= it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
        try it.budget.step((i - o.items.items.len) / 64);
        try o.items.appendNTimes(it.a, .undefined, i - o.items.items.len);
        try o.items.append(it.a, v);
    }

    fn setLength(it: *Interp, o: *Object, n: usize) Err!void {
        if (n <= o.items.items.len) {
            o.items.shrinkRetainingCapacity(n);
            return;
        }
        if (n > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
        try it.budget.step((n - o.items.items.len) / 64);
        try o.items.appendNTimes(it.a, .undefined, n - o.items.items.len);
    }

    fn putValue(it: *Interp, target: Value, key: []const u8, v: Value) Err!void {
        switch (target) {
            .undefined, .null => return it.throwError(.type_error, "cannot set property '{s}' of {s}", .{ key, if (target == .null) "null" else "undefined" }),
            .object => |o| return it.put(o, key, v),
            else => {}, // primitives: ignored
        }
    }

    fn putIndexed(it: *Interp, target: Value, k: Value, v: Value) Err!void {
        if (k == .number and target == .object) {
            const o = target.object;
            if (o.class == .array or o.class == .arguments) {
                if (numberIndex(k.number)) |i| return it.setItem(o, i, v);
            }
        }
        return it.putValue(target, try it.toPropertyKey(k), v);
    }

    fn delete(it: *Interp, target: Value, key: []const u8) Err!bool {
        const o = switch (target) {
            .object => |o| o,
            .undefined, .null => return it.throwError(.type_error, "cannot delete property '{s}' of {s}", .{ key, if (target == .null) "null" else "undefined" }),
            else => return true,
        };
        if (o.class == .array or o.class == .arguments) {
            if (arrayIndex(key)) |i| {
                if (i < o.items.items.len) o.items.items[i] = .undefined;
                return true;
            }
            if (std.mem.eql(u8, key, "length")) return false;
        }
        if (o.class == .host or o.class == .list) return false;
        return o.removeProp(it.a, key);
    }

    /// Enumerable keys, own and inherited (for-in).
    fn keys(it: *Interp, o0: *Object, own_only: bool) Err![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var o: ?*Object = o0;
        var depth: usize = 0;
        while (o) |x| : (o = x.proto) {
            depth += 1;
            if (depth > 10_000) break;
            const n = switch (x.class) {
                .array, .arguments => x.items.items.len,
                .string => utf16Len(x.prim.string),
                .list => x.refs.len,
                else => 0,
            };
            try it.budget.step(n / 16);
            for (0..n) |i| {
                const k = try std.fmt.allocPrint(it.a, "{d}", .{i});
                if ((try seen.getOrPut(it.a, k)).found_existing) continue;
                try out.append(it.a, k);
            }
            for (x.props.items) |p| {
                if ((try seen.getOrPut(it.a, p.key)).found_existing) continue;
                if (p.enumerable) try out.append(it.a, p.key);
            }
            if (own_only) break;
        }
        return out.toOwnedSlice(it.a);
    }

    fn charAt(it: *Interp, s: []const u8, i: usize) Err!?Value {
        if (isAscii(s)) return if (i < s.len) Value.str(s[i .. i + 1]) else null;
        const units = try toUnits(it.a, s);
        if (i >= units.len) return null;
        return Value.str(try fromUnits(it.a, units[i .. i + 1]));
    }

    fn newRegExp(it: *Interp, source: []const u8, flags: []const u8) Err!*Object {
        return newRegExpImpl(it, source, flags);
    }

    fn runTop(it: *Interp, script: Script) Err!HValue {
        return runTopImpl(it, script);
    }

    fn describeThrown(it: *Interp) []const u8 {
        return describeThrownImpl(it);
    }

    // Variables

    fn lookup(it: *Interp, env: *Env, name: []const u8) Err!Value {
        if (env.find(name)) |b| return b.value;
        if (try it.getOwn(it.global, name)) |v| return v;
        if (it.host.lookup(it.a, name, .none) catch |e| return it.hostError(e)) |hv| return it.fromHost(hv);
        return it.throwError(.reference_error, "{s} is not defined", .{name});
    }

    fn defined(it: *Interp, env: *Env, name: []const u8) Err!?Value {
        if (env.find(name)) |b| return b.value;
        if (try it.getOwn(it.global, name)) |v| return v;
        if (it.host.lookup(it.a, name, .none) catch |e| return it.hostError(e)) |hv| return try it.fromHost(hv);
        return null;
    }

    fn assignVar(it: *Interp, env: *Env, name: []const u8, v: Value) Err!void {
        if (env.find(name)) |b| {
            if (b.kind == .const_) return it.throwError(.type_error, "assignment to constant variable {s}", .{name});
            b.value = v;
            return;
        }
        // Undeclared: a property of the global object.
        try it.put(it.global, name, v);
    }

    fn declare(it: *Interp, env: *Env, name: []const u8, v: Value, kind: DeclKind) Err!void {
        if (env.own(name)) |b| {
            b.value = v;
            b.kind = kind;
            return;
        }
        try env.vars.append(it.a, .{ .name = name, .value = v, .kind = kind });
    }

    // Statements

    fn exec(it: *Interp, env: *Env, s: *const Stmt) Err!void {
        try it.budget.step(1);
        try it.budget.checkStack();
        it.line = s.line;
        switch (s.data) {
            .empty, .func => {},
            .expr => |e| {
                const v = try it.eval(env, e);
                if (it.calls == 0) it.last = v;
            },
            .vars => |v| for (v.decls) |d| {
                if (d.init) |init| {
                    const x = try it.eval(env, init);
                    if (v.kind == .var_) {
                        if (env.find(d.name)) |b| {
                            b.value = x;
                        } else try it.put(it.global, d.name, x);
                    } else try it.declare(env, d.name, x, v.kind);
                } else if (v.kind != .var_) try it.declare(env, d.name, .undefined, v.kind);
            },
            .block => |list| try it.block(env, list),
            .if_ => |x| {
                if (toBoolean(try it.eval(env, x.t))) {
                    try it.exec(env, x.y);
                } else if (x.n) |n| try it.exec(env, n);
            },
            .while_ => |x| while (toBoolean(try it.eval(env, x.t))) {
                try it.exec(env, x.body);
                if (it.loopDone(x.labels)) break;
            },
            .do_while => |x| while (true) {
                try it.exec(env, x.body);
                if (it.loopDone(x.labels)) break;
                if (!toBoolean(try it.eval(env, x.t))) break;
            },
            .for_ => |x| try it.forLoop(env, x.init, x.t, x.update, x.body, x.labels),
            .for_in => |x| try it.forIn(env, x.decl, x.target, x.obj, x.body, x.labels),
            .break_ => |l| {
                it.flow = .break_;
                it.label = l;
            },
            .continue_ => |l| {
                it.flow = .continue_;
                it.label = l;
            },
            .return_ => |e| {
                if (it.calls == 0) return it.throwError(.syntax_error, "return outside a function", .{});
                it.ret = if (e) |x| try it.eval(env, x) else .undefined;
                it.flow = .return_;
            },
            .throw_ => |e| return it.throwValue(try it.eval(env, e)),
            .try_ => |x| try it.tryStmt(env, x.body, x.param, x.catch_, x.finally),
            .switch_ => |x| try it.switchStmt(env, x.disc, x.cases, x.labels),
            .labeled => |x| {
                try it.exec(env, x.body);
                if (it.flow == .break_ and it.label != null and std.mem.eql(u8, it.label.?, x.label)) {
                    it.flow = .normal;
                    it.label = null;
                }
            },
        }
    }

    fn needsScope(list: []const *Stmt) bool {
        for (list) |s| if (s.data == .vars and s.data.vars.kind != .var_) return true;
        return false;
    }

    fn block(it: *Interp, env: *Env, list: []const *Stmt) Err!void {
        var scope = env;
        if (needsScope(list)) {
            scope = try it.a.create(Env);
            scope.* = .{ .parent = env };
        }
        for (list) |s| {
            try it.exec(scope, s);
            if (it.flow != .normal) return;
        }
    }

    /// After a loop body: whether the loop ends (break, return, or a
    /// break or continue for an outer statement).
    fn loopDone(it: *Interp, labels: []const []const u8) bool {
        switch (it.flow) {
            .normal => return false,
            .return_ => return true,
            .break_, .continue_ => {
                if (it.label) |l| {
                    var mine = false;
                    for (labels) |x| if (std.mem.eql(u8, x, l)) {
                        mine = true;
                    };
                    if (!mine) return true;
                }
                const brk = it.flow == .break_;
                it.flow = .normal;
                it.label = null;
                return brk;
            },
        }
    }

    fn forLoop(it: *Interp, env: *Env, init: ?*Stmt, t: ?*Expr, update: ?*Expr, body: *Stmt, labels: []const []const u8) Err!void {
        var scope = env;
        var lexical: []const Decl = &.{};
        if (init) |s| {
            if (s.data == .vars and s.data.vars.kind != .var_) {
                scope = try it.a.create(Env);
                scope.* = .{ .parent = env };
                lexical = s.data.vars.decls;
            }
            try it.exec(scope, s);
        }
        if (lexical.len > 0) scope = try it.iterationEnv(env, scope);
        while (true) {
            if (t) |c| if (!toBoolean(try it.eval(scope, c))) break;
            try it.exec(scope, body);
            if (it.loopDone(labels)) break;
            // A fresh binding per iteration, so closures keep theirs.
            if (lexical.len > 0) scope = try it.iterationEnv(env, scope);
            if (update) |u| _ = try it.eval(scope, u);
            try it.budget.step(1);
        }
    }

    fn iterationEnv(it: *Interp, env: *Env, from: *Env) Err!*Env {
        const next = try it.a.create(Env);
        next.* = .{ .parent = env };
        try next.vars.appendSlice(it.a, from.vars.items);
        return next;
    }

    fn forIn(it: *Interp, env: *Env, decl: ?DeclKind, target: *Expr, obj: *Expr, body: *Stmt, labels: []const []const u8) Err!void {
        const ov = try it.eval(env, obj);
        if (ov == .undefined or ov == .null) return;
        const o = try it.toObject(ov);
        const ks = try it.keys(o, false);
        for (ks) |k| {
            // Keys deleted during the loop are skipped.
            if (!try it.has(o, k)) continue;
            var scope = env;
            if (decl != null and decl.? != .var_) {
                scope = try it.a.create(Env);
                scope.* = .{ .parent = env };
                try scope.vars.append(it.a, .{ .name = target.data.ident, .value = .{ .string = k }, .kind = decl.? });
            } else try it.assignTo(env, target, .{ .string = k });
            try it.exec(scope, body);
            if (it.loopDone(labels)) break;
        }
    }

    fn switchStmt(it: *Interp, env: *Env, disc: *Expr, cases: []const Case, labels: []const []const u8) Err!void {
        const v = try it.eval(env, disc);
        var scope = env;
        scope = try it.a.create(Env);
        scope.* = .{ .parent = env };
        var start: ?usize = null;
        for (cases, 0..) |c, i| {
            if (c.t) |t| if (strictEquals(v, try it.eval(scope, t))) {
                start = i;
                break;
            };
        }
        if (start == null) for (cases, 0..) |c, i| if (c.t == null) {
            start = i;
        };
        const from = start orelse return;
        for (cases[from..]) |c| {
            for (c.body) |s| {
                try it.exec(scope, s);
                if (it.flow != .normal) break;
            }
            if (it.flow != .normal) break;
        }
        if (it.flow == .break_) {
            if (it.label) |l| {
                for (labels) |x| if (std.mem.eql(u8, x, l)) {
                    it.flow = .normal;
                    it.label = null;
                };
            } else it.flow = .normal;
        }
    }

    fn tryStmt(it: *Interp, env: *Env, body: []const *Stmt, param: ?[]const u8, catch_: ?[]*Stmt, finally: ?[]*Stmt) Err!void {
        var pending: ?Err = null;
        it.block(env, body) catch |e| switch (e) {
            error.Throw => {
                if (catch_) |handler| {
                    const scope = try it.a.create(Env);
                    scope.* = .{ .parent = env };
                    try scope.vars.append(it.a, .{ .name = param.?, .value = it.thrown, .kind = .let });
                    it.flow = .normal;
                    it.block(scope, handler) catch |e2| switch (e2) {
                        error.Throw => pending = e2,
                        else => return e2,
                    };
                } else pending = e;
            },
            else => return e,
        };
        if (finally) |fin| {
            const saved = .{ it.flow, it.label, it.ret, it.thrown, it.throw_line };
            it.flow = .normal;
            try it.block(env, fin);
            if (it.flow != .normal) return; // the finally block's jump wins
            it.flow = saved[0];
            it.label = saved[1];
            it.ret = saved[2];
            it.thrown = saved[3];
            it.throw_line = saved[4];
        }
        if (pending) |e| return e;
    }

    // Expressions

    fn eval(it: *Interp, env: *Env, e: *const Expr) Err!Value {
        try it.budget.step(1);
        try it.budget.checkStack();
        switch (e.data) {
            .num => |x| return .{ .number = x },
            .str => |s| return .{ .string = s },
            .this => return it.this_val,
            .null_ => return .null,
            .true_ => return .{ .boolean = true },
            .false_ => return .{ .boolean = false },
            .ident => |name| return it.lookup(env, name),
            .regex => |r| return .{ .object = try it.newRegExp(r.pattern, r.flags) },
            .array => |items| {
                const o = try it.newArray(&.{});
                try o.items.ensureTotalCapacity(it.a, items.len);
                for (items) |x| o.items.appendAssumeCapacity(if (x) |y| try it.eval(env, y) else .undefined);
                return .{ .object = o };
            },
            .object => |props| {
                const o = try it.newObject(.object);
                for (props) |p| {
                    const v = try it.eval(env, p.value);
                    if (o.findProp(p.key)) |q| {
                        q.value = v;
                    } else try o.addProp(it.a, p.key, v, true);
                }
                return .{ .object = o };
            },
            .func => |f| return .{ .object = try it.newClosure(f, env) },
            .member => |m| return it.getValue(try it.eval(env, m.obj), m.name),
            .index => |x| {
                const o = try it.eval(env, x.obj);
                const k = try it.eval(env, x.key);
                return it.getIndexed(o, k);
            },
            .call => |c| return it.evalCall(env, c.callee, c.args),
            .new => |c| {
                const f = try it.eval(env, c.callee);
                const args = try it.evalArgs(env, c.args);
                return it.construct(f, args);
            },
            .unary => |u| return it.evalUnary(env, u.op, u.x),
            .update => |u| {
                const old = try it.toNumber(try it.evalRef(env, u.target));
                const new = if (u.inc) old + 1 else old - 1;
                try it.assignTo(env, u.target, .{ .number = new });
                return .{ .number = if (u.prefix) new else old };
            },
            .binary => |b| {
                const l = try it.eval(env, b.l);
                const r = try it.eval(env, b.r);
                return it.binary(b.op, l, r);
            },
            .logical => |l| {
                const x = try it.eval(env, l.l);
                if (toBoolean(x) == l.and_) return it.eval(env, l.r);
                return x;
            },
            .cond => |c| return if (toBoolean(try it.eval(env, c.t))) it.eval(env, c.y) else it.eval(env, c.n),
            .assign => |as| {
                if (as.op) |op| {
                    // Compound: evaluate the target's object once.
                    switch (as.target.data) {
                        .member => |m| {
                            const o = try it.eval(env, m.obj);
                            const old = try it.getValue(o, m.name);
                            const v = try it.binary(op, old, try it.eval(env, as.value));
                            try it.putValue(o, m.name, v);
                            return v;
                        },
                        .index => |x| {
                            const o = try it.eval(env, x.obj);
                            const k = try it.eval(env, x.key);
                            const old = try it.getIndexed(o, k);
                            const v = try it.binary(op, old, try it.eval(env, as.value));
                            try it.putIndexed(o, k, v);
                            return v;
                        },
                        else => {
                            const old = try it.eval(env, as.target);
                            const v = try it.binary(op, old, try it.eval(env, as.value));
                            try it.assignTo(env, as.target, v);
                            return v;
                        },
                    }
                }
                switch (as.target.data) {
                    .member => |m| {
                        const o = try it.eval(env, m.obj);
                        const v = try it.eval(env, as.value);
                        try it.putValue(o, m.name, v);
                        return v;
                    },
                    .index => |x| {
                        const o = try it.eval(env, x.obj);
                        const k = try it.eval(env, x.key);
                        const v = try it.eval(env, as.value);
                        try it.putIndexed(o, k, v);
                        return v;
                    },
                    else => {
                        const v = try it.eval(env, as.value);
                        try it.assignTo(env, as.target, v);
                        return v;
                    },
                }
            },
            .seq => |list| {
                var v: Value = .undefined;
                for (list) |x| v = try it.eval(env, x);
                return v;
            },
        }
    }

    /// The value of an assignment target.
    fn evalRef(it: *Interp, env: *Env, target: *const Expr) Err!Value {
        return it.eval(env, target);
    }

    fn assignTo(it: *Interp, env: *Env, target: *const Expr, v: Value) Err!void {
        switch (target.data) {
            .ident => |name| try it.assignVar(env, name, v),
            .member => |m| try it.putValue(try it.eval(env, m.obj), m.name, v),
            .index => |x| {
                const o = try it.eval(env, x.obj);
                try it.putIndexed(o, try it.eval(env, x.key), v);
            },
            else => return it.throwError(.syntax_error, "invalid assignment target", .{}),
        }
    }

    fn evalArgs(it: *Interp, env: *Env, args: []const *Expr) Err![]Value {
        const out = try it.a.alloc(Value, args.len);
        for (args, 0..) |x, i| out[i] = try it.eval(env, x);
        return out;
    }

    fn evalCall(it: *Interp, env: *Env, callee: *const Expr, arg_exprs: []const *Expr) Err!Value {
        var this: Value = .undefined;
        var f: Value = undefined;
        var name: []const u8 = "expression";
        switch (callee.data) {
            .member => |m| {
                this = try it.eval(env, m.obj);
                f = try it.getValue(this, m.name);
                name = m.name;
            },
            .index => |x| {
                this = try it.eval(env, x.obj);
                f = try it.getIndexed(this, try it.eval(env, x.key));
            },
            .ident => |n| {
                name = n;
                if (std.mem.eql(u8, n, "eval") and env.find(n) == null)
                    return it.throwError(.eval_error, "eval is not supported: scripts cannot run text as code", .{});
                f = try it.lookup(env, n);
            },
            else => f = try it.eval(env, callee),
        }
        const args = try it.evalArgs(env, arg_exprs);
        if (f != .object or !f.object.callable()) return it.throwError(.type_error, "{s} is not a function", .{name});
        return it.callFunction(f, this, args);
    }

    fn evalUnary(it: *Interp, env: *Env, op: UnOp, x: *const Expr) Err!Value {
        switch (op) {
            .typeof => {
                if (x.data == .ident) {
                    const v = (try it.defined(env, x.data.ident)) orelse return Value.str("undefined");
                    return Value.str(typeOf(v));
                }
                return Value.str(typeOf(try it.eval(env, x)));
            },
            .delete => return Value.boolean_(switch (x.data) {
                .member => |m| try it.delete(try it.eval(env, m.obj), m.name),
                .index => |ix| blk: {
                    const o = try it.eval(env, ix.obj);
                    break :blk try it.delete(o, try it.toPropertyKey(try it.eval(env, ix.key)));
                },
                .ident => |n| blk: {
                    if (env.find(n) != null) break :blk false;
                    break :blk try it.global.removeProp(it.a, n);
                },
                else => blk: {
                    _ = try it.eval(env, x);
                    break :blk true;
                },
            }),
            .void => {
                _ = try it.eval(env, x);
                return .undefined;
            },
            .neg => return Value.num(-(try it.toNumber(try it.eval(env, x)))),
            .pos => return Value.num(try it.toNumber(try it.eval(env, x))),
            .not => return Value.boolean_(!toBoolean(try it.eval(env, x))),
            .bnot => return Value.num(@floatFromInt(~(try it.toInt32(try it.eval(env, x))))),
        }
    }

    fn binary(it: *Interp, op: BinOp, l: Value, r: Value) Err!Value {
        switch (op) {
            .add => {
                if (l == .number and r == .number) return Value.num(l.number + r.number);
                const lp = try it.toPrimitive(l, false);
                const rp = try it.toPrimitive(r, false);
                if (lp == .string or rp == .string) {
                    const ls = try it.toString(lp);
                    const rs = try it.toString(rp);
                    try it.checkLen(ls.len + rs.len);
                    return Value.str(try std.mem.concat(it.a, u8, &.{ ls, rs }));
                }
                return Value.num(try it.toNumber(lp) + try it.toNumber(rp));
            },
            .sub => return Value.num(try it.toNumber(l) - try it.toNumber(r)),
            .mul => return Value.num(try it.toNumber(l) * try it.toNumber(r)),
            .div => return Value.num(try it.toNumber(l) / try it.toNumber(r)),
            .mod => return Value.num(jsMod(try it.toNumber(l), try it.toNumber(r))),
            .shl => return Value.num(@floatFromInt(try it.toInt32(l) << @intCast(try it.toUint32(r) & 31))),
            .shr => return Value.num(@floatFromInt(try it.toInt32(l) >> @intCast(try it.toUint32(r) & 31))),
            .ushr => return Value.num(@floatFromInt(try it.toUint32(l) >> @intCast(try it.toUint32(r) & 31))),
            .band => return Value.num(@floatFromInt(try it.toInt32(l) & try it.toInt32(r))),
            .bor => return Value.num(@floatFromInt(try it.toInt32(l) | try it.toInt32(r))),
            .bxor => return Value.num(@floatFromInt(try it.toInt32(l) ^ try it.toInt32(r))),
            .lt => return Value.boolean_((try it.compare(l, r, true)) orelse false),
            .gt => return Value.boolean_((try it.compare(r, l, false)) orelse false),
            .le => return Value.boolean_(!((try it.compare(r, l, false)) orelse true)),
            .ge => return Value.boolean_(!((try it.compare(l, r, true)) orelse true)),
            .eq => return Value.boolean_(try it.looseEquals(l, r)),
            .ne => return Value.boolean_(!try it.looseEquals(l, r)),
            .seq => return Value.boolean_(strictEquals(l, r)),
            .sne => return Value.boolean_(!strictEquals(l, r)),
            .in_ => {
                if (r != .object) return it.throwError(.type_error, "cannot use 'in' on a non-object", .{});
                return Value.boolean_(try it.has(r.object, try it.toPropertyKey(l)));
            },
            .instanceof => {
                if (r != .object or !r.object.callable()) return it.throwError(.type_error, "right side of instanceof is not callable", .{});
                if (l != .object) return Value.boolean_(false);
                var target = r.object;
                while (target.fun.? == .bound) target = target.fun.?.bound.target;
                const p = try it.get(target, "prototype");
                if (p != .object) return it.throwError(.type_error, "function has no prototype object", .{});
                var o = l.object.proto;
                var n: usize = 0;
                while (o) |x| : (o = x.proto) {
                    if (x == p.object) return Value.boolean_(true);
                    n += 1;
                    if (n > 10_000) break;
                }
                return Value.boolean_(false);
            },
        }
    }

    /// x < y; null when undefined (NaN involved).
    fn compare(it: *Interp, x: Value, y: Value, left_first: bool) Err!?bool {
        var px: Value = undefined;
        var py: Value = undefined;
        if (left_first) {
            px = try it.toPrimitive(x, false);
            py = try it.toPrimitive(y, false);
        } else {
            py = try it.toPrimitive(y, false);
            px = try it.toPrimitive(x, false);
        }
        if (px == .string and py == .string) return compareUnits(px.string, py.string) == .lt;
        const nx = try it.toNumber(px);
        const ny = try it.toNumber(py);
        if (std.math.isNan(nx) or std.math.isNan(ny)) return null;
        return nx < ny;
    }

    fn looseEquals(it: *Interp, x: Value, y: Value) Err!bool {
        const tx = std.meta.activeTag(x);
        const ty = std.meta.activeTag(y);
        if (tx == ty) return strictEquals(x, y);
        if ((tx == .null and ty == .undefined) or (tx == .undefined and ty == .null)) return true;
        if (tx == .number and ty == .string) return x.number == stringToNumber(y.string);
        if (tx == .string and ty == .number) return stringToNumber(x.string) == y.number;
        if (tx == .boolean) return it.looseEquals(Value.num(if (x.boolean) 1 else 0), y);
        if (ty == .boolean) return it.looseEquals(x, Value.num(if (y.boolean) 1 else 0));
        if ((tx == .number or tx == .string) and ty == .object) return it.looseEquals(x, try it.toPrimitive(y, false));
        if (tx == .object and (ty == .number or ty == .string)) return it.looseEquals(try it.toPrimitive(x, false), y);
        return false;
    }

    // Calls

    fn callFunction(it: *Interp, fv: Value, this: Value, args: []const Value) Err!Value {
        if (fv != .object or !fv.object.callable()) return it.throwError(.type_error, "not a function", .{});
        const fo = fv.object;
        try it.budget.step(1);
        try it.budget.enterCall();
        defer it.budget.leaveCall();
        switch (fo.fun.?) {
            .native => |n| return n.f(it, .{ .this = this, .args = args, .callee = fo }),
            .bound => |b| {
                const all = try std.mem.concat(it.a, Value, &.{ b.args, args });
                return it.callFunction(.{ .object = b.target }, b.this, all);
            },
            .host => |m| {
                const hargs = try it.a.alloc(HValue, args.len);
                for (args, 0..) |x, i| hargs[i] = try it.toHost(x);
                const r = it.host.call(it.a, m.obj, m.name, hargs) catch |e| return it.hostError(e);
                const v = r orelse return it.throwError(.type_error, "{s} is not a function", .{m.name});
                return it.fromHost(v);
            },
            .script => |s| return it.callScript(fo, s.f, s.env, this, args, null),
        }
    }

    fn callScript(it: *Interp, fo: *Object, f: *const Func, parent: *Env, this: Value, args: []const Value, new_obj: ?*Object) Err!Value {
        _ = fo;
        const env = try it.a.create(Env);
        env.* = .{ .parent = parent };
        try env.vars.ensureTotalCapacity(it.a, f.params.len + f.vars.len + f.funcs.len + 1);
        for (f.params, 0..) |p, i| try it.declare(env, p, if (i < args.len) args[i] else .undefined, .var_);
        if (f.uses_arguments) {
            const ao = try it.newArray(args);
            ao.class = .arguments;
            try it.declare(env, "arguments", .{ .object = ao }, .var_);
        }
        for (f.vars) |name| if (env.own(name) == null) try env.vars.append(it.a, .{ .name = name, .value = .undefined });
        for (f.funcs) |g| try it.declare(env, g.name.?, .{ .object = try it.newClosure(g, env) }, .var_);
        const saved_this = it.this_val;
        const saved_line = it.line;
        it.this_val = if (new_obj) |o| .{ .object = o } else switch (this) {
            .undefined, .null => .{ .object = it.global },
            else => this,
        };
        it.calls += 1;
        defer {
            it.calls -= 1;
            it.this_val = saved_this;
            it.line = saved_line;
        }
        for (f.body) |s| {
            try it.exec(env, s);
            if (it.flow != .normal) break;
        }
        const r: Value = if (it.flow == .return_) it.ret else .undefined;
        it.flow = .normal;
        it.label = null;
        it.ret = .undefined;
        return r;
    }

    fn construct(it: *Interp, fv: Value, args: []const Value) Err!Value {
        if (fv != .object or !fv.object.callable()) return it.throwError(.type_error, "not a constructor", .{});
        var fo = fv.object;
        var all = args;
        while (fo.fun.? == .bound) {
            all = try std.mem.concat(it.a, Value, &.{ fo.fun.?.bound.args, all });
            fo = fo.fun.?.bound.target;
        }
        try it.budget.enterCall();
        defer it.budget.leaveCall();
        switch (fo.fun.?) {
            .native => |n| return n.f(it, .{ .this = .undefined, .args = all, .callee = fo, .construct = true }),
            .script => |s| {
                const p = try it.get(fo, "prototype");
                const o = try it.newObject(null);
                o.proto = if (p == .object) p.object else try it.proto(.object);
                const r = try it.callScript(fo, s.f, s.env, .{ .object = o }, all, o);
                return if (r == .object) r else .{ .object = o };
            },
            else => return it.throwError(.type_error, "not a constructor", .{}),
        }
    }
};

fn nopFn(_: *Interp, _: Call) Err!Value {
    return .undefined;
}

// Helpers

fn strictEquals(x: Value, y: Value) bool {
    return switch (x) {
        .undefined => y == .undefined,
        .null => y == .null,
        .boolean => |b| y == .boolean and y.boolean == b,
        .number => |n| y == .number and y.number == n,
        .string => |s| y == .string and std.mem.eql(u8, s, y.string),
        .object => |o| y == .object and y.object == o,
    };
}

/// Same value, NaN equal to itself (indexOf of NaN still fails, as in
/// JavaScript; this is for internal use).
fn jsMod(x: f64, y: f64) f64 {
    if (std.math.isNan(x) or std.math.isNan(y) or std.math.isInf(x) or y == 0) return std.math.nan(f64);
    if (std.math.isInf(y)) return x;
    if (x == 0) return x;
    return @rem(x, y);
}

fn int32(x: f64) i32 {
    return @bitCast(uint32(x));
}

fn uint32(x: f64) u32 {
    if (std.math.isNan(x) or std.math.isInf(x)) return 0;
    const t = @trunc(x);
    const m = @mod(t, 4294967296.0);
    return @intFromFloat(m);
}

/// An array index key ("0", "17"; not "01").
fn arrayIndex(key: []const u8) ?usize {
    if (key.len == 0 or key.len > 10) return null;
    if (key.len > 1 and key[0] == '0') return null;
    var v: u64 = 0;
    for (key) |c| {
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
    }
    if (v >= 4294967295) return null;
    return @intCast(v);
}

fn numberIndex(x: f64) ?usize {
    if (!(x >= 0 and x < 4294967295.0)) return null;
    if (@trunc(x) != x) return null;
    return @intFromFloat(x);
}

fn isJsSpace(cp: u21) bool {
    return switch (cp) {
        9, 10, 11, 12, 13, 32, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

/// Trim JavaScript white space from both ends.
fn trimJs(s: []const u8, front: bool, back: bool) []const u8 {
    var i: usize = 0;
    var j: usize = s.len;
    if (front) while (i < j) {
        var k = i;
        const cp = nextCp(s, &k);
        if (!isJsSpace(cp)) break;
        i = k;
    };
    if (back) while (j > i) {
        var start = j - 1;
        while (start > i and (s[start] & 0xC0) == 0x80) start -= 1;
        var k = start;
        const cp = nextCp(s, &k);
        if (!isJsSpace(cp) or k != j) break;
        j = start;
    };
    return s[i..j];
}

/// ToNumber of a string.
pub fn stringToNumber(s0: []const u8) f64 {
    const s = trimJs(s0, true, true);
    if (s.len == 0) return 0;
    if (s.len > 2 and s[0] == '0' and (s[1] | 0x20) == 'x') {
        for (s[2..]) |c| if (!std.ascii.isHex(c)) return std.math.nan(f64);
        return parseRadix(s[2..], 16);
    }
    if (s.len > 2 and s[0] == '0' and ((s[1] | 0x20) == 'o' or (s[1] | 0x20) == 'b')) {
        const radix: u8 = if ((s[1] | 0x20) == 'o') 8 else 2;
        return parseRadix(s[2..], radix);
    }
    const n = decimalPrefix(s);
    if (n != s.len) return std.math.nan(f64);
    return parseDecimalText(s);
}

/// The length of the longest StrDecimalLiteral at the start of `s`
/// (0 when none).
fn decimalPrefix(s: []const u8) usize {
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    if (std.mem.startsWith(u8, s[i..], "Infinity")) return i + 8;
    const ds = i;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    }
    if (digits == 0) return 0;
    if (i < s.len and (s[i] | 0x20) == 'e') {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        if (j < s.len and std.ascii.isDigit(s[j])) {
            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
            i = j;
        }
    }
    _ = ds;
    return i;
}

fn parseDecimalText(s: []const u8) f64 {
    var t = s;
    var neg = false;
    if (t.len > 0 and (t[0] == '+' or t[0] == '-')) {
        neg = t[0] == '-';
        t = t[1..];
    }
    const v: f64 = if (std.mem.eql(u8, t, "Infinity")) std.math.inf(f64) else parseDecimal(t);
    return if (neg) -v else v;
}

/// Number::toString(10).
pub fn numberToString(a: Allocator, x: f64) ![]const u8 {
    if (std.math.isNan(x)) return "NaN";
    if (x == 0) return "0";
    if (std.math.isInf(x)) return if (x > 0) "Infinity" else "-Infinity";
    if (x < 0) {
        const pos = try numberToString(a, -x);
        return std.mem.concat(a, u8, &.{ "-", pos });
    }
    if (x < 1e15 and @trunc(x) == x) return std.fmt.allocPrint(a, "{d}", .{@as(u64, @intFromFloat(x))});
    var digits: [32]u8 = undefined;
    var k: usize = 0;
    var e: i32 = 0;
    shortest(x, &digits, &k, &e);
    const n: i32 = e + 1;
    const ki: i32 = @intCast(k);
    var out: std.ArrayList(u8) = .empty;
    if (ki <= n and n <= 21) {
        try out.appendSlice(a, digits[0..k]);
        try out.appendNTimes(a, '0', @intCast(n - ki));
    } else if (0 < n and n <= 21) {
        try out.appendSlice(a, digits[0..@intCast(n)]);
        try out.append(a, '.');
        try out.appendSlice(a, digits[@intCast(n)..k]);
    } else if (-6 < n and n <= 0) {
        try out.appendSlice(a, "0.");
        try out.appendNTimes(a, '0', @intCast(-n));
        try out.appendSlice(a, digits[0..k]);
    } else {
        try out.append(a, digits[0]);
        if (k > 1) {
            try out.append(a, '.');
            try out.appendSlice(a, digits[1..k]);
        }
        try out.print(a, "e{s}{d}", .{ if (n - 1 >= 0) "+" else "-", @abs(n - 1) });
    }
    return out.toOwnedSlice(a);
}

/// The shortest digits that read back as `x` (> 0), and the decimal
/// exponent of the first.
fn shortest(x: f64, digits: *[32]u8, k: *usize, e: *i32) void {
    var buf: [64]u8 = undefined;
    const s = std.fmt.float.render(&buf, x, .{ .mode = .scientific }) catch unreachable;
    // d[.ddd]e[-]x
    const epos = std.mem.indexOfScalar(u8, s, 'e') orelse s.len;
    var n: usize = 0;
    for (s[0..epos]) |c| if (std.ascii.isDigit(c)) {
        digits[n] = c;
        n += 1;
    };
    while (n > 1 and digits[n - 1] == '0') n -= 1;
    k.* = n;
    e.* = if (epos < s.len) std.fmt.parseInt(i32, s[epos + 1 ..], 10) catch 0 else 0;
}

// Strings are WTF-8; JavaScript counts UTF-16 code units.

fn isAscii(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

/// Decode one code point leniently (a stray byte stands for itself).
fn nextCp(s: []const u8, i: *usize) u21 {
    const c = s[i.*];
    if (c < 0x80) {
        i.* += 1;
        return c;
    }
    const n = std.unicode.utf8ByteSequenceLength(c) catch {
        i.* += 1;
        return c;
    };
    if (i.* + n > s.len) {
        i.* += 1;
        return c;
    }
    const cp: ?u21 = switch (n) {
        2 => std.unicode.utf8Decode2(s[i.*..][0..2].*) catch null,
        3 => decode3(s[i.*..][0..3].*),
        4 => std.unicode.utf8Decode4(s[i.*..][0..4].*) catch null,
        else => null,
    };
    if (cp) |x| {
        i.* += n;
        return x;
    }
    i.* += 1;
    return c;
}

/// A three-byte sequence, surrogates allowed (WTF-8).
fn decode3(b: [3]u8) ?u21 {
    if ((b[1] & 0xC0) != 0x80 or (b[2] & 0xC0) != 0x80) return null;
    const cp = (@as(u21, b[0] & 0x0F) << 12) | (@as(u21, b[1] & 0x3F) << 6) | (b[2] & 0x3F);
    return if (cp < 0x800) null else cp;
}

fn utf16Len(s: []const u8) usize {
    if (isAscii(s)) return s.len;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) n += if (nextCp(s, &i) >= 0x10000) 2 else 1;
    return n;
}

fn toUnits(a: Allocator, s: []const u8) ![]u16 {
    var out: std.ArrayList(u16) = .empty;
    try out.ensureTotalCapacity(a, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const cp = nextCp(s, &i);
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            out.appendAssumeCapacity(@intCast(0xD800 + (v >> 10)));
            try out.append(a, @intCast(0xDC00 + (v & 0x3FF)));
        } else try out.append(a, @intCast(cp));
    }
    return out.toOwnedSlice(a);
}

fn fromUnits(a: Allocator, units: []const u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, units.len);
    var i: usize = 0;
    while (i < units.len) : (i += 1) {
        var cp: u21 = units[i];
        if (cp >= 0xD800 and cp < 0xDC00 and i + 1 < units.len and units[i + 1] >= 0xDC00 and units[i + 1] < 0xE000) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (units[i + 1] - 0xDC00);
            i += 1;
        }
        try appendCodepoint(a, &out, cp);
    }
    return out.toOwnedSlice(a);
}

/// Compare as JavaScript does (by UTF-16 code units).
fn compareUnits(x: []const u8, y: []const u8) std.math.Order {
    if (isAscii(x) and isAscii(y)) return std.mem.order(u8, x, y);
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len and j < y.len) {
        const a = nextCp(x, &i);
        const b = nextCp(y, &j);
        if (a == b) continue;
        // Supplementary characters sort as their lead surrogates.
        const ka: u32 = if (a >= 0x10000) 0xD800 + ((a - 0x10000) >> 10) else a;
        const kb: u32 = if (b >= 0x10000) 0xD800 + ((b - 0x10000) >> 10) else b;
        if (ka != kb) return std.math.order(ka, kb);
        return std.math.order(a, b);
    }
    return std.math.order(x.len - i, y.len - j);
}

// Built-ins

fn ctorRef(comptime name: []const u8) Native {
    return .{ .name = "constructor", .make = struct {
        fn f(it: *Interp) Err!Value {
            return it.get(it.global, name);
        }
    }.f };
}

fn constant(comptime name: []const u8, comptime x: f64) Native {
    return .{ .name = name, .make = struct {
        fn f(_: *Interp) Err!Value {
            return Value.num(x);
        }
    }.f };
}

fn makeCtor(it: *Interp, f: NativeFn, len: u8, name: []const u8, p: Proto, statics: []const Native) Err!Value {
    const o = try it.newFunction(f, len, name);
    o.natives = statics;
    try o.addProp(it.a, "prototype", .{ .object = try it.proto(p) }, false);
    return .{ .object = o };
}

fn ctor(comptime f: NativeFn, comptime len: u8, comptime name: []const u8, comptime p: Proto, comptime statics: []const Native) *const fn (*Interp) Err!Value {
    return struct {
        fn make(it: *Interp) Err!Value {
            return makeCtor(it, f, len, name, p, statics);
        }
    }.make;
}

fn objectOf(it: *Interp, comptime natives: []const Native, class: Class) Err!Value {
    const o = try it.newObject(.object);
    o.natives = natives;
    o.class = class;
    return .{ .object = o };
}

const globals = [_]Native{
    .{ .name = "undefined", .make = struct {
        fn f(_: *Interp) Err!Value {
            return .undefined;
        }
    }.f },
    constant("NaN", std.math.nan(f64)),
    constant("Infinity", std.math.inf(f64)),
    .{ .name = "Object", .make = ctor(ctorObject, 1, "Object", .object, &object_statics) },
    .{ .name = "Function", .make = ctor(ctorFunction, 1, "Function", .function, &.{}) },
    .{ .name = "Array", .make = ctor(ctorArray, 1, "Array", .array, &array_statics) },
    .{ .name = "String", .make = ctor(ctorString, 1, "String", .string, &string_statics) },
    .{ .name = "Number", .make = ctor(ctorNumber, 1, "Number", .number, &number_statics) },
    .{ .name = "Boolean", .make = ctor(ctorBoolean, 1, "Boolean", .boolean, &.{}) },
    .{ .name = "Date", .make = ctor(ctorDate, 7, "Date", .date, &date_statics) },
    .{ .name = "RegExp", .make = ctor(ctorRegExp, 2, "RegExp", .regexp, &.{}) },
    .{ .name = "Error", .make = ctor(errorCtor(.error_), 1, "Error", .error_, &.{}) },
    .{ .name = "TypeError", .make = ctor(errorCtor(.type_error), 1, "TypeError", .type_error, &.{}) },
    .{ .name = "RangeError", .make = ctor(errorCtor(.range_error), 1, "RangeError", .range_error, &.{}) },
    .{ .name = "SyntaxError", .make = ctor(errorCtor(.syntax_error), 1, "SyntaxError", .syntax_error, &.{}) },
    .{ .name = "ReferenceError", .make = ctor(errorCtor(.reference_error), 1, "ReferenceError", .reference_error, &.{}) },
    .{ .name = "EvalError", .make = ctor(errorCtor(.eval_error), 1, "EvalError", .eval_error, &.{}) },
    .{ .name = "URIError", .make = ctor(errorCtor(.uri_error), 1, "URIError", .uri_error, &.{}) },
    .{ .name = "Math", .make = struct {
        fn f(it: *Interp) Err!Value {
            return objectOf(it, &math_natives, .math);
        }
    }.f },
    .{ .name = "util", .make = struct {
        fn f(it: *Interp) Err!Value {
            return objectOf(it, &util_natives, .object);
        }
    }.f },
    .{ .name = "console", .make = struct {
        fn f(it: *Interp) Err!Value {
            return objectOf(it, &console_natives, .object);
        }
    }.f },
    .{ .name = "app", .make = struct {
        fn f(it: *Interp) Err!Value {
            return objectOf(it, &app_natives, .object);
        }
    }.f },
    .{ .name = "parseInt", .f = gParseInt, .len = 2 },
    .{ .name = "parseFloat", .f = gParseFloat, .len = 1 },
    .{ .name = "isNaN", .f = gIsNaN, .len = 1 },
    .{ .name = "isFinite", .f = gIsFinite, .len = 1 },
    .{ .name = "encodeURIComponent", .f = gEncodeURIComponent, .len = 1 },
    .{ .name = "encodeURI", .f = gEncodeURI, .len = 1 },
    .{ .name = "decodeURIComponent", .f = gDecodeURIComponent, .len = 1 },
    .{ .name = "decodeURI", .f = gDecodeURI, .len = 1 },
};

fn arg0Number(it: *Interp, c: Call) Err!f64 {
    return it.toNumber(c.arg(0));
}

fn gParseInt(it: *Interp, c: Call) Err!Value {
    const s0 = trimJs(try it.toString(c.arg(0)), true, false);
    var s = s0;
    var neg = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        neg = s[0] == '-';
        s = s[1..];
    }
    var radix: i32 = try it.toInt32(c.arg(1));
    var strip = true;
    if (radix != 0) {
        if (radix < 2 or radix > 36) return Value.num(std.math.nan(f64));
        if (radix != 16) strip = false;
    } else radix = 10;
    if (strip and s.len >= 2 and s[0] == '0' and (s[1] | 0x20) == 'x') {
        s = s[2..];
        radix = 16;
    }
    var v: f64 = 0;
    var n: usize = 0;
    for (s) |ch| {
        const dv = std.fmt.charToDigit(ch, 36) catch break;
        if (dv >= radix) break;
        v = v * @as(f64, @floatFromInt(radix)) + @as(f64, @floatFromInt(dv));
        n += 1;
    }
    if (n == 0) return Value.num(std.math.nan(f64));
    if (radix == 10 and n > 15) v = parseDecimal(s[0..n]);
    return Value.num(if (neg) -v else v);
}

fn gParseFloat(it: *Interp, c: Call) Err!Value {
    const s = trimJs(try it.toString(c.arg(0)), true, false);
    const n = decimalPrefix(s);
    if (n == 0) return Value.num(std.math.nan(f64));
    return Value.num(parseDecimalText(s[0..n]));
}

fn gIsNaN(it: *Interp, c: Call) Err!Value {
    return Value.boolean_(std.math.isNan(try arg0Number(it, c)));
}

fn gIsFinite(it: *Interp, c: Call) Err!Value {
    const x = try arg0Number(it, c);
    return Value.boolean_(!std.math.isNan(x) and !std.math.isInf(x));
}

fn uriEncode(it: *Interp, c: Call, keep: []const u8) Err!Value {
    const s = try it.toString(c.arg(0));
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-_.!~*'()", ch) != null or std.mem.indexOfScalar(u8, keep, ch) != null) {
            try out.append(it.a, ch);
            i += 1;
            continue;
        }
        const start = i;
        const cp = nextCp(s, &i);
        if (cp >= 0xD800 and cp < 0xE000) return it.throwError(.uri_error, "URI malformed", .{});
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch {
            _ = start;
            return it.throwError(.uri_error, "URI malformed", .{});
        };
        for (buf[0..n]) |b| try out.print(it.a, "%{X:0>2}", .{b});
    }
    try it.checkLen(out.items.len);
    return Value.str(out.items);
}

fn gEncodeURIComponent(it: *Interp, c: Call) Err!Value {
    return uriEncode(it, c, "");
}

fn gEncodeURI(it: *Interp, c: Call) Err!Value {
    return uriEncode(it, c, ";/?:@&=+$,#");
}

fn uriDecode(it: *Interp, c: Call, reserved: []const u8) Err!Value {
    const s = try it.toString(c.arg(0));
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '%') {
            try out.append(it.a, s[i]);
            i += 1;
            continue;
        }
        if (i + 3 > s.len) return it.throwError(.uri_error, "URI malformed", .{});
        const b = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return it.throwError(.uri_error, "URI malformed", .{});
        if (b < 0x80) {
            if (std.mem.indexOfScalar(u8, reserved, b) != null) {
                try out.appendSlice(it.a, s[i .. i + 3]);
            } else try out.append(it.a, b);
            i += 3;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch return it.throwError(.uri_error, "URI malformed", .{});
        var buf: [4]u8 = undefined;
        buf[0] = b;
        var j: usize = 1;
        i += 3;
        while (j < n) : (j += 1) {
            if (i + 3 > s.len or s[i] != '%') return it.throwError(.uri_error, "URI malformed", .{});
            buf[j] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return it.throwError(.uri_error, "URI malformed", .{});
            i += 3;
        }
        _ = std.unicode.utf8Decode(buf[0..n]) catch return it.throwError(.uri_error, "URI malformed", .{});
        try out.appendSlice(it.a, buf[0..n]);
    }
    return Value.str(out.items);
}

fn gDecodeURIComponent(it: *Interp, c: Call) Err!Value {
    return uriDecode(it, c, "");
}

fn gDecodeURI(it: *Interp, c: Call) Err!Value {
    return uriDecode(it, c, ";/?:@&=+$,#");
}

// Object

const object_statics = [_]Native{
    .{ .name = "keys", .f = objKeys, .len = 1 },
    .{ .name = "getOwnPropertyNames", .f = objKeys, .len = 1 },
    .{ .name = "create", .f = objCreate, .len = 2 },
    .{ .name = "getPrototypeOf", .f = objGetPrototypeOf, .len = 1 },
    .{ .name = "defineProperty", .f = objDefineProperty, .len = 3 },
    .{ .name = "freeze", .f = objIdentity, .len = 1 },
    .{ .name = "seal", .f = objIdentity, .len = 1 },
    .{ .name = "preventExtensions", .f = objIdentity, .len = 1 },
    .{ .name = "isFrozen", .f = retFalse, .len = 1 },
    .{ .name = "isSealed", .f = retFalse, .len = 1 },
    .{ .name = "isExtensible", .f = retTrue, .len = 1 },
};

const object_proto = [_]Native{
    ctorRef("Object"),
    .{ .name = "toString", .f = objToString },
    .{ .name = "toLocaleString", .f = objToLocaleString },
    .{ .name = "valueOf", .f = objValueOf },
    .{ .name = "hasOwnProperty", .f = objHasOwnProperty, .len = 1 },
    .{ .name = "isPrototypeOf", .f = objIsPrototypeOf, .len = 1 },
    .{ .name = "propertyIsEnumerable", .f = objPropertyIsEnumerable, .len = 1 },
};

fn retFalse(_: *Interp, _: Call) Err!Value {
    return Value.boolean_(false);
}

fn retTrue(_: *Interp, _: Call) Err!Value {
    return Value.boolean_(true);
}

fn objIdentity(_: *Interp, c: Call) Err!Value {
    return c.arg(0);
}

fn ctorObject(it: *Interp, c: Call) Err!Value {
    const v = c.arg(0);
    if (v == .undefined or v == .null) return .{ .object = try it.newObject(.object) };
    return .{ .object = try it.toObject(v) };
}

fn objKeys(it: *Interp, c: Call) Err!Value {
    if (c.arg(0) != .object) return it.throwError(.type_error, "Object.keys called on a non-object", .{});
    const ks = try it.keys(c.arg(0).object, true);
    const out = try it.a.alloc(Value, ks.len);
    for (ks, 0..) |k, i| out[i] = Value.str(k);
    return .{ .object = try it.newArray(out) };
}

fn objCreate(it: *Interp, c: Call) Err!Value {
    const p = c.arg(0);
    if (p != .object and p != .null) return it.throwError(.type_error, "object prototype may only be an object or null", .{});
    const o = try it.newObject(null);
    o.proto = if (p == .object) p.object else null;
    if (c.arg(1) == .object) {
        const props = c.arg(1).object;
        for (try it.keys(props, true)) |k| {
            const desc = try it.get(props, k);
            if (desc == .object) try it.put(o, k, try it.get(desc.object, "value"));
        }
    }
    return .{ .object = o };
}

fn objGetPrototypeOf(it: *Interp, c: Call) Err!Value {
    const o = try it.toObject(c.arg(0));
    return if (o.proto) |p| .{ .object = p } else .null;
}

fn objDefineProperty(it: *Interp, c: Call) Err!Value {
    if (c.arg(0) != .object) return it.throwError(.type_error, "Object.defineProperty called on a non-object", .{});
    const key = try it.toPropertyKey(c.arg(1));
    const desc = c.arg(2);
    if (desc != .object) return it.throwError(.type_error, "property description must be an object", .{});
    if (try it.has(desc.object, "get") or try it.has(desc.object, "set")) return it.throwError(.type_error, "getters and setters are not supported", .{});
    try it.put(c.arg(0).object, key, try it.get(desc.object, "value"));
    if (c.arg(0).object.findProp(key)) |p| p.enumerable = Interp.toBoolean(try it.get(desc.object, "enumerable"));
    return c.arg(0);
}

fn className(o: *const Object) []const u8 {
    return switch (o.class) {
        .object, .host, .list => "Object",
        .array => "Array",
        .arguments => "Arguments",
        .function => "Function",
        .error_ => "Error",
        .boolean => "Boolean",
        .number => "Number",
        .string => "String",
        .date => "Date",
        .regexp => "RegExp",
        .math => "Math",
    };
}

fn objToString(it: *Interp, c: Call) Err!Value {
    return switch (c.this) {
        .undefined => Value.str("[object Undefined]"),
        .null => Value.str("[object Null]"),
        else => Value.str(try std.fmt.allocPrint(it.a, "[object {s}]", .{className(try it.toObject(c.this))})),
    };
}

fn objToLocaleString(it: *Interp, c: Call) Err!Value {
    return Value.str(try it.toString(c.this));
}

fn objValueOf(it: *Interp, c: Call) Err!Value {
    return .{ .object = try it.toObject(c.this) };
}

fn objHasOwnProperty(it: *Interp, c: Call) Err!Value {
    const key = try it.toPropertyKey(c.arg(0));
    const o = try it.toObject(c.this);
    return Value.boolean_(try it.getOwn(o, key) != null);
}

fn objIsPrototypeOf(_: *Interp, c: Call) Err!Value {
    if (c.this != .object or c.arg(0) != .object) return Value.boolean_(false);
    var o = c.arg(0).object.proto;
    var n: usize = 0;
    while (o) |x| : (o = x.proto) {
        if (x == c.this.object) return Value.boolean_(true);
        n += 1;
        if (n > 10_000) break;
    }
    return Value.boolean_(false);
}

fn objPropertyIsEnumerable(it: *Interp, c: Call) Err!Value {
    const key = try it.toPropertyKey(c.arg(0));
    const o = try it.toObject(c.this);
    if (o.findProp(key)) |p| return Value.boolean_(p.enumerable);
    if ((o.class == .array or o.class == .arguments) and arrayIndex(key) != null) return Value.boolean_(arrayIndex(key).? < o.items.items.len);
    return Value.boolean_(false);
}

// Function

const function_proto = [_]Native{
    ctorRef("Function"),
    .{ .name = "call", .f = fnCall, .len = 1 },
    .{ .name = "apply", .f = fnApply, .len = 2 },
    .{ .name = "bind", .f = fnBind, .len = 1 },
    .{ .name = "toString", .f = fnToString },
};

fn ctorFunction(it: *Interp, _: Call) Err!Value {
    return it.throwError(.eval_error, "the Function constructor is not supported: scripts cannot run text as code", .{});
}

fn fnCall(it: *Interp, c: Call) Err!Value {
    const rest = if (c.args.len > 1) c.args[1..] else &.{};
    return it.callFunction(c.this, c.arg(0), rest);
}

fn fnApply(it: *Interp, c: Call) Err!Value {
    const list = c.arg(1);
    const args: []const Value = switch (list) {
        .undefined, .null => &.{},
        .object => try arrayLike(it, list),
        else => return it.throwError(.type_error, "arguments list must be an object", .{}),
    };
    return it.callFunction(c.this, c.arg(0), args);
}

fn fnBind(it: *Interp, c: Call) Err!Value {
    if (c.this != .object or !c.this.object.callable()) return it.throwError(.type_error, "bind called on a non-function", .{});
    const o = try it.newObject(.function);
    o.class = .function;
    const rest = if (c.args.len > 1) try it.a.dupe(Value, c.args[1..]) else &.{};
    o.fun = .{ .bound = .{ .target = c.this.object, .this = c.arg(0), .args = rest } };
    return .{ .object = o };
}

fn fnToString(it: *Interp, c: Call) Err!Value {
    if (c.this != .object or !c.this.object.callable()) return it.throwError(.type_error, "not a function", .{});
    const name: []const u8 = switch (c.this.object.fun.?) {
        .script => |s| s.f.name orelse "",
        .native => |n| n.name,
        .host => |h| h.name,
        .bound => "bound",
    };
    return Value.str(try std.fmt.allocPrint(it.a, "function {s}() {{ [native code] }}", .{name}));
}

/// The elements of an array or array-like value.
fn arrayLike(it: *Interp, v: Value) Err![]const Value {
    switch (v) {
        .object => |o| switch (o.class) {
            .array, .arguments => return o.items.items,
            .list => {
                const out = try it.a.alloc(Value, o.refs.len);
                for (o.refs, 0..) |r, i| out[i] = .{ .object = try it.wrap(r) };
                return out;
            },
            .string => return arrayLike(it, o.prim),
            else => {
                const n = numberIndex(try it.toInteger(try it.get(o, "length"))) orelse 0;
                if (n > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
                try it.budget.step(n / 16);
                const out = try it.a.alloc(Value, n);
                for (out, 0..) |*x, i| x.* = try it.get(o, try std.fmt.allocPrint(it.a, "{d}", .{i}));
                return out;
            },
        },
        .string => |s| {
            const units = try toUnits(it.a, s);
            const out = try it.a.alloc(Value, units.len);
            for (units, 0..) |_, i| out[i] = Value.str(try fromUnits(it.a, units[i .. i + 1]));
            return out;
        },
        else => return &.{},
    }
}

// Array

const array_statics = [_]Native{
    .{ .name = "isArray", .f = arrIsArray, .len = 1 },
};

const array_proto = [_]Native{
    ctorRef("Array"),
    .{ .name = "push", .f = arrPush, .len = 1 },
    .{ .name = "pop", .f = arrPop },
    .{ .name = "shift", .f = arrShift },
    .{ .name = "unshift", .f = arrUnshift, .len = 1 },
    .{ .name = "slice", .f = arrSlice, .len = 2 },
    .{ .name = "splice", .f = arrSplice, .len = 2 },
    .{ .name = "concat", .f = arrConcat, .len = 1 },
    .{ .name = "join", .f = arrJoin, .len = 1 },
    .{ .name = "reverse", .f = arrReverse },
    .{ .name = "indexOf", .f = arrIndexOf, .len = 1 },
    .{ .name = "lastIndexOf", .f = arrLastIndexOf, .len = 1 },
    .{ .name = "sort", .f = arrSort, .len = 1 },
    .{ .name = "forEach", .f = arrForEach, .len = 1 },
    .{ .name = "map", .f = arrMap, .len = 1 },
    .{ .name = "filter", .f = arrFilter, .len = 1 },
    .{ .name = "some", .f = arrSome, .len = 1 },
    .{ .name = "every", .f = arrEvery, .len = 1 },
    .{ .name = "reduce", .f = arrReduce, .len = 1 },
    .{ .name = "reduceRight", .f = arrReduceRight, .len = 1 },
    .{ .name = "toString", .f = arrToString },
    .{ .name = "toLocaleString", .f = arrToString },
};

fn ctorArray(it: *Interp, c: Call) Err!Value {
    if (c.args.len == 1 and c.args[0] == .number) {
        const n = numberIndex(c.args[0].number) orelse return it.throwError(.range_error, "invalid array length", .{});
        const o = try it.newArray(&.{});
        try it.setLength(o, n);
        return .{ .object = o };
    }
    return .{ .object = try it.newArray(c.args) };
}

fn arrIsArray(_: *Interp, c: Call) Err!Value {
    return Value.boolean_(c.arg(0) == .object and c.arg(0).object.class == .array);
}

/// `this` as a real array, for the methods that change it.
fn thisArray(it: *Interp, c: Call) Err!*Object {
    if (c.this == .object and (c.this.object.class == .array or c.this.object.class == .arguments)) return c.this.object;
    return it.throwError(.type_error, "not an array", .{});
}

fn relIndex(it: *Interp, v: Value, len: usize, default: usize) Err!usize {
    if (v == .undefined) return default;
    const x = try it.toInteger(v);
    const l: f64 = @floatFromInt(len);
    const r = if (x < 0) @max(l + x, 0) else @min(x, l);
    return @intFromFloat(r);
}

fn arrPush(it: *Interp, c: Call) Err!Value {
    const o = try thisArray(it, c);
    if (o.items.items.len + c.args.len > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
    try o.items.appendSlice(it.a, c.args);
    return Value.num(@floatFromInt(o.items.items.len));
}

fn arrPop(it: *Interp, c: Call) Err!Value {
    const o = try thisArray(it, c);
    return o.items.pop() orelse .undefined;
}

fn arrShift(it: *Interp, c: Call) Err!Value {
    const o = try thisArray(it, c);
    if (o.items.items.len == 0) return .undefined;
    try it.budget.step(o.items.items.len / 16);
    return o.items.orderedRemove(0);
}

fn arrUnshift(it: *Interp, c: Call) Err!Value {
    const o = try thisArray(it, c);
    if (o.items.items.len + c.args.len > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
    try it.budget.step(o.items.items.len / 16);
    try o.items.insertSlice(it.a, 0, c.args);
    return Value.num(@floatFromInt(o.items.items.len));
}

fn arrSlice(it: *Interp, c: Call) Err!Value {
    const items = try arrayLike(it, c.this);
    const from = try relIndex(it, c.arg(0), items.len, 0);
    const to = try relIndex(it, c.arg(1), items.len, items.len);
    try it.budget.step(items.len / 16);
    return .{ .object = try it.newArray(if (from < to) items[from..to] else &.{}) };
}

fn arrSplice(it: *Interp, c: Call) Err!Value {
    const o = try thisArray(it, c);
    const len = o.items.items.len;
    const start = try relIndex(it, c.arg(0), len, 0);
    var count: usize = len - start;
    if (c.args.len >= 2) {
        const x = try it.toInteger(c.args[1]);
        count = @intFromFloat(std.math.clamp(x, 0, @as(f64, @floatFromInt(len - start))));
    } else if (c.args.len == 0) count = 0;
    const removed = try it.newArray(o.items.items[start .. start + count]);
    const insert = if (c.args.len > 2) c.args[2..] else &.{};
    if (len - count + insert.len > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
    try it.budget.step(len / 16);
    try o.items.replaceRange(it.a, start, count, insert);
    return .{ .object = removed };
}

fn arrConcat(it: *Interp, c: Call) Err!Value {
    const out = try it.newArray(try arrayLike(it, c.this));
    for (c.args) |x| {
        if (x == .object and x.object.class == .array) {
            try out.items.appendSlice(it.a, x.object.items.items);
        } else try out.items.append(it.a, x);
        if (out.items.items.len > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
    }
    try it.budget.step(out.items.items.len / 16);
    return .{ .object = out };
}

fn joinItems(it: *Interp, items: []const Value, sep: []const u8) Err![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |x, i| {
        try it.budget.step(1);
        if (i > 0) try out.appendSlice(it.a, sep);
        if (x != .undefined and x != .null) {
            if (x == .object and x.object.class == .array) {
                // Cycles: an array inside itself joins as empty.
                if (x.object.items.items.ptr == items.ptr) continue;
            }
            try out.appendSlice(it.a, try it.toString(x));
        }
        try it.checkLen(out.items.len);
    }
    return out.items;
}

fn arrJoin(it: *Interp, c: Call) Err!Value {
    const sep = if (c.arg(0) == .undefined) "," else try it.toString(c.arg(0));
    return Value.str(try joinItems(it, try arrayLike(it, c.this), sep));
}

fn arrToString(it: *Interp, c: Call) Err!Value {
    if (c.this != .object or (c.this.object.class != .array and c.this.object.class != .arguments)) return objToString(it, c);
    return Value.str(try joinItems(it, c.this.object.items.items, ","));
}

fn arrReverse(it: *Interp, c: Call) Err!Value {
    const o = try thisArray(it, c);
    std.mem.reverse(Value, o.items.items);
    return c.this;
}

fn arrIndexOf(it: *Interp, c: Call) Err!Value {
    const items = try arrayLike(it, c.this);
    var i = try relIndex(it, c.arg(1), items.len, 0);
    while (i < items.len) : (i += 1) {
        try it.budget.step(1);
        if (strictEquals(items[i], c.arg(0))) return Value.num(@floatFromInt(i));
    }
    return Value.num(-1);
}

fn arrLastIndexOf(it: *Interp, c: Call) Err!Value {
    const items = try arrayLike(it, c.this);
    if (items.len == 0) return Value.num(-1);
    var i: usize = items.len;
    if (c.args.len > 1) {
        const x = try it.toInteger(c.args[1]);
        const l: f64 = @floatFromInt(items.len);
        const from = if (x < 0) l + x else @min(x, l - 1);
        if (from < 0) return Value.num(-1);
        i = @as(usize, @intFromFloat(from)) + 1;
    }
    while (i > 0) {
        i -= 1;
        try it.budget.step(1);
        if (strictEquals(items[i], c.arg(0))) return Value.num(@floatFromInt(i));
    }
    return Value.num(-1);
}

fn sortLess(it: *Interp, cmp: Value, x: Value, y: Value) Err!bool {
    try it.budget.step(1);
    // undefined sorts last.
    if (x == .undefined) return false;
    if (y == .undefined) return true;
    if (cmp != .undefined) {
        const r = try it.toNumber(try it.callFunction(cmp, .undefined, &.{ x, y }));
        return r < 0;
    }
    return compareUnits(try it.toString(x), try it.toString(y)) == .lt;
}

fn arrSort(it: *Interp, c: Call) Err!Value {
    const o = try thisArray(it, c);
    const cmp = c.arg(0);
    if (cmp != .undefined and (cmp != .object or !cmp.object.callable())) return it.throwError(.type_error, "the comparison function must be a function", .{});
    // A stable merge sort; the comparison may throw.
    const items = o.items.items;
    const tmp = try it.a.alloc(Value, items.len);
    var width: usize = 1;
    while (width < items.len) : (width *= 2) {
        var lo: usize = 0;
        while (lo < items.len) : (lo += 2 * width) {
            const mid = @min(lo + width, items.len);
            const hi = @min(lo + 2 * width, items.len);
            var i = lo;
            var j = mid;
            var k = lo;
            while (i < mid and j < hi) : (k += 1) {
                if (try sortLess(it, cmp, items[j], items[i])) {
                    tmp[k] = items[j];
                    j += 1;
                } else {
                    tmp[k] = items[i];
                    i += 1;
                }
            }
            while (i < mid) : ({
                i += 1;
                k += 1;
            }) tmp[k] = items[i];
            while (j < hi) : ({
                j += 1;
                k += 1;
            }) tmp[k] = items[j];
        }
        if (o.items.items.len != tmp.len) return it.throwError(.type_error, "the array changed while sorting", .{});
        @memcpy(o.items.items, tmp);
    }
    return c.this;
}

fn callback(it: *Interp, c: Call) Err!Value {
    const f = c.arg(0);
    if (f != .object or !f.object.callable()) return it.throwError(.type_error, "callback is not a function", .{});
    return f;
}

fn arrForEach(it: *Interp, c: Call) Err!Value {
    const f = try callback(it, c);
    const items = try arrayLike(it, c.this);
    for (0..items.len) |i| _ = try it.callFunction(f, c.arg(1), &.{ items[i], Value.num(@floatFromInt(i)), c.this });
    return .undefined;
}

fn arrMap(it: *Interp, c: Call) Err!Value {
    const f = try callback(it, c);
    const items = try arrayLike(it, c.this);
    const out = try it.a.alloc(Value, items.len);
    for (0..items.len) |i| out[i] = try it.callFunction(f, c.arg(1), &.{ items[i], Value.num(@floatFromInt(i)), c.this });
    const o = try it.newObject(.array);
    o.class = .array;
    o.items = .fromOwnedSlice(out);
    return .{ .object = o };
}

fn arrFilter(it: *Interp, c: Call) Err!Value {
    const f = try callback(it, c);
    const items = try arrayLike(it, c.this);
    const out = try it.newArray(&.{});
    for (0..items.len) |i| {
        const x = items[i];
        if (Interp.toBoolean(try it.callFunction(f, c.arg(1), &.{ x, Value.num(@floatFromInt(i)), c.this }))) try out.items.append(it.a, x);
    }
    return .{ .object = out };
}

fn arrSome(it: *Interp, c: Call) Err!Value {
    const f = try callback(it, c);
    const items = try arrayLike(it, c.this);
    for (0..items.len) |i| {
        if (Interp.toBoolean(try it.callFunction(f, c.arg(1), &.{ items[i], Value.num(@floatFromInt(i)), c.this }))) return Value.boolean_(true);
    }
    return Value.boolean_(false);
}

fn arrEvery(it: *Interp, c: Call) Err!Value {
    const f = try callback(it, c);
    const items = try arrayLike(it, c.this);
    for (0..items.len) |i| {
        if (!Interp.toBoolean(try it.callFunction(f, c.arg(1), &.{ items[i], Value.num(@floatFromInt(i)), c.this }))) return Value.boolean_(false);
    }
    return Value.boolean_(true);
}

fn arrReduce(it: *Interp, c: Call) Err!Value {
    const f = try callback(it, c);
    const items = try arrayLike(it, c.this);
    var i: usize = 0;
    var acc: Value = undefined;
    if (c.args.len >= 2) {
        acc = c.args[1];
    } else {
        if (items.len == 0) return it.throwError(.type_error, "reduce of empty array with no initial value", .{});
        acc = items[0];
        i = 1;
    }
    while (i < items.len) : (i += 1) acc = try it.callFunction(f, .undefined, &.{ acc, items[i], Value.num(@floatFromInt(i)), c.this });
    return acc;
}

fn arrReduceRight(it: *Interp, c: Call) Err!Value {
    const f = try callback(it, c);
    const items = try arrayLike(it, c.this);
    var i: usize = items.len;
    var acc: Value = undefined;
    if (c.args.len >= 2) {
        acc = c.args[1];
    } else {
        if (items.len == 0) return it.throwError(.type_error, "reduce of empty array with no initial value", .{});
        i -= 1;
        acc = items[i];
    }
    while (i > 0) {
        i -= 1;
        acc = try it.callFunction(f, .undefined, &.{ acc, items[i], Value.num(@floatFromInt(i)), c.this });
    }
    return acc;
}

// Host object lists (`resolveNodes`, `nodes`)

const list_natives = [_]Native{
    .{ .name = "item", .f = listItem, .len = 1 },
};

fn listItem(it: *Interp, c: Call) Err!Value {
    if (c.this != .object or c.this.object.class != .list) return it.throwError(.type_error, "item called on a non-list", .{});
    const refs = c.this.object.refs;
    const i = numberIndex(try it.toInteger(c.arg(0))) orelse return .null;
    if (i >= refs.len) return .null;
    return .{ .object = try it.wrap(refs[i]) };
}

// String

const string_statics = [_]Native{
    .{ .name = "fromCharCode", .f = strFromCharCode, .len = 1 },
};

const string_proto = [_]Native{
    ctorRef("String"),
    .{ .name = "toString", .f = strValueOf },
    .{ .name = "valueOf", .f = strValueOf },
    .{ .name = "charAt", .f = strCharAt, .len = 1 },
    .{ .name = "charCodeAt", .f = strCharCodeAt, .len = 1 },
    .{ .name = "indexOf", .f = strIndexOf, .len = 1 },
    .{ .name = "lastIndexOf", .f = strLastIndexOf, .len = 1 },
    .{ .name = "substring", .f = strSubstring, .len = 2 },
    .{ .name = "substr", .f = strSubstr, .len = 2 },
    .{ .name = "slice", .f = strSlice, .len = 2 },
    .{ .name = "toUpperCase", .f = strToUpperCase },
    .{ .name = "toLowerCase", .f = strToLowerCase },
    .{ .name = "toLocaleUpperCase", .f = strToUpperCase },
    .{ .name = "toLocaleLowerCase", .f = strToLowerCase },
    .{ .name = "trim", .f = strTrim },
    .{ .name = "trimLeft", .f = strTrimLeft },
    .{ .name = "trimRight", .f = strTrimRight },
    .{ .name = "split", .f = strSplit, .len = 2 },
    .{ .name = "replace", .f = strReplace, .len = 2 },
    .{ .name = "match", .f = strMatch, .len = 1 },
    .{ .name = "search", .f = strSearch, .len = 1 },
    .{ .name = "concat", .f = strConcat, .len = 1 },
    .{ .name = "localeCompare", .f = strLocaleCompare, .len = 1 },
};

fn ctorString(it: *Interp, c: Call) Err!Value {
    const s: []const u8 = if (c.args.len == 0) "" else try it.toString(c.args[0]);
    if (!c.construct) return Value.str(s);
    return .{ .object = try it.toObject(Value.str(s)) };
}

fn strFromCharCode(it: *Interp, c: Call) Err!Value {
    const units = try it.a.alloc(u16, c.args.len);
    for (c.args, 0..) |x, i| units[i] = @truncate(try it.toUint32(x));
    return Value.str(try fromUnits(it.a, units));
}

/// `this` as a string.
fn thisString(it: *Interp, c: Call) Err![]const u8 {
    return switch (c.this) {
        .string => |s| s,
        .object => |o| if (o.class == .string) o.prim.string else it.toString(c.this),
        .undefined, .null => it.throwError(.type_error, "string method called on null or undefined", .{}),
        else => it.toString(c.this),
    };
}

fn strValueOf(it: *Interp, c: Call) Err!Value {
    return switch (c.this) {
        .string => c.this,
        .object => |o| if (o.class == .string) o.prim else it.throwError(.type_error, "not a string", .{}),
        else => it.throwError(.type_error, "not a string", .{}),
    };
}

/// A string as UTF-16 code units (without copying ASCII).
const Units = struct {
    ascii: []const u8 = "",
    wide: []const u16 = &.{},
    is_ascii: bool,

    fn of(a: Allocator, s: []const u8) !Units {
        if (isAscii(s)) return .{ .ascii = s, .is_ascii = true };
        return .{ .wide = try toUnits(a, s), .is_ascii = false };
    }

    fn len(u: Units) usize {
        return if (u.is_ascii) u.ascii.len else u.wide.len;
    }

    fn at(u: Units, i: usize) u16 {
        return if (u.is_ascii) u.ascii[i] else u.wide[i];
    }

    fn slice(u: Units, a: Allocator, from: usize, to: usize) ![]const u8 {
        if (from >= to) return "";
        return if (u.is_ascii) u.ascii[from..to] else fromUnits(a, u.wide[from..to]);
    }

    fn indexOf(u: Units, a: Allocator, needle: []const u8, from: usize) !?usize {
        if (from > u.len()) return if (needle.len == 0) u.len() else null;
        if (u.is_ascii and isAscii(needle)) return std.mem.indexOfPos(u8, u.ascii, from, needle);
        const w = if (u.is_ascii) try toUnits(a, u.ascii) else u.wide;
        return std.mem.indexOfPos(u16, w, from, try toUnits(a, needle));
    }

    fn lastIndexOf(u: Units, a: Allocator, needle: []const u8, before: usize) !?usize {
        if (u.is_ascii and isAscii(needle)) {
            const end = @min(u.ascii.len, before + needle.len);
            return std.mem.lastIndexOf(u8, u.ascii[0..end], needle);
        }
        const w = if (u.is_ascii) try toUnits(a, u.ascii) else u.wide;
        const n = try toUnits(a, needle);
        const end = @min(w.len, before + n.len);
        return std.mem.lastIndexOf(u16, w[0..end], n);
    }
};

fn strCharAt(it: *Interp, c: Call) Err!Value {
    const s = try thisString(it, c);
    const x = try it.toInteger(c.arg(0));
    const i = numberIndex(x) orelse return Value.str("");
    return (try it.charAt(s, i)) orelse Value.str("");
}

fn strCharCodeAt(it: *Interp, c: Call) Err!Value {
    const u = try Units.of(it.a, try thisString(it, c));
    const i = numberIndex(try it.toInteger(c.arg(0))) orelse return Value.num(std.math.nan(f64));
    if (i >= u.len()) return Value.num(std.math.nan(f64));
    return Value.num(@floatFromInt(u.at(i)));
}

fn strIndexOf(it: *Interp, c: Call) Err!Value {
    const u = try Units.of(it.a, try thisString(it, c));
    const needle = try it.toString(c.arg(0));
    const from = try relClamp(it, c.arg(1), u.len(), 0);
    try it.budget.step(u.len() / 64);
    const r = try u.indexOf(it.a, needle, from);
    return Value.num(if (r) |x| @floatFromInt(x) else -1);
}

fn strLastIndexOf(it: *Interp, c: Call) Err!Value {
    const u = try Units.of(it.a, try thisString(it, c));
    const needle = try it.toString(c.arg(0));
    var before = u.len();
    const x = try it.toNumber(c.arg(1));
    if (!std.math.isNan(x)) before = @intFromFloat(std.math.clamp(@trunc(x), 0, @as(f64, @floatFromInt(u.len()))));
    try it.budget.step(u.len() / 64);
    const r = try u.lastIndexOf(it.a, needle, before);
    return Value.num(if (r) |v| @floatFromInt(v) else -1);
}

/// An index clamped to 0..len (negative counts as 0).
fn relClamp(it: *Interp, v: Value, len: usize, default: usize) Err!usize {
    if (v == .undefined) return default;
    const x = try it.toInteger(v);
    return @intFromFloat(std.math.clamp(x, 0, @as(f64, @floatFromInt(len))));
}

fn strSubstring(it: *Interp, c: Call) Err!Value {
    const u = try Units.of(it.a, try thisString(it, c));
    var from = try relClamp(it, c.arg(0), u.len(), 0);
    var to = try relClamp(it, c.arg(1), u.len(), u.len());
    if (from > to) std.mem.swap(usize, &from, &to);
    return Value.str(try u.slice(it.a, from, to));
}

fn strSubstr(it: *Interp, c: Call) Err!Value {
    const u = try Units.of(it.a, try thisString(it, c));
    const from = try relIndex(it, c.arg(0), u.len(), 0);
    var n = u.len() - from;
    if (c.arg(1) != .undefined) n = @intFromFloat(std.math.clamp(try it.toInteger(c.arg(1)), 0, @as(f64, @floatFromInt(n))));
    return Value.str(try u.slice(it.a, from, from + n));
}

fn strSlice(it: *Interp, c: Call) Err!Value {
    const u = try Units.of(it.a, try thisString(it, c));
    const from = try relIndex(it, c.arg(0), u.len(), 0);
    const to = try relIndex(it, c.arg(1), u.len(), u.len());
    return Value.str(try u.slice(it.a, from, to));
}

fn caseMap(cp: u21, upper: bool) u21 {
    if (upper) {
        return switch (cp) {
            'a'...'z' => cp - 32,
            0xE0...0xF6, 0xF8...0xFE => cp - 32,
            0xFF => 0x178,
            0x3B1...0x3C1, 0x3C3...0x3C9 => cp - 32,
            0x3C2 => 0x3A3,
            0x430...0x44F => cp - 32,
            0x450...0x45F => cp - 80,
            else => cp,
        };
    }
    return switch (cp) {
        'A'...'Z' => cp + 32,
        0xC0...0xD6, 0xD8...0xDE => cp + 32,
        0x178 => 0xFF,
        0x391...0x3A1, 0x3A3...0x3A9 => cp + 32,
        0x410...0x42F => cp + 32,
        0x400...0x40F => cp + 80,
        else => cp,
    };
}

fn mapCase(it: *Interp, s: []const u8, upper: bool) Err![]const u8 {
    const out = try it.a.alloc(u8, s.len);
    if (isAscii(s)) {
        for (s, 0..) |ch, i| out[i] = if (upper) std.ascii.toUpper(ch) else std.ascii.toLower(ch);
        return out;
    }
    var list: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) try appendCodepoint(it.a, &list, caseMap(nextCp(s, &i), upper));
    return list.items;
}

fn strToUpperCase(it: *Interp, c: Call) Err!Value {
    return Value.str(try mapCase(it, try thisString(it, c), true));
}

fn strToLowerCase(it: *Interp, c: Call) Err!Value {
    return Value.str(try mapCase(it, try thisString(it, c), false));
}

fn strTrim(it: *Interp, c: Call) Err!Value {
    return Value.str(trimJs(try thisString(it, c), true, true));
}

fn strTrimLeft(it: *Interp, c: Call) Err!Value {
    return Value.str(trimJs(try thisString(it, c), true, false));
}

fn strTrimRight(it: *Interp, c: Call) Err!Value {
    return Value.str(trimJs(try thisString(it, c), false, true));
}

fn strConcat(it: *Interp, c: Call) Err!Value {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(it.a, try thisString(it, c));
    for (c.args) |x| {
        try out.appendSlice(it.a, try it.toString(x));
        try it.checkLen(out.items.len);
    }
    return Value.str(out.items);
}

fn strLocaleCompare(it: *Interp, c: Call) Err!Value {
    const s = try thisString(it, c);
    const t = try it.toString(c.arg(0));
    return Value.num(switch (compareUnits(s, t)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    });
}

fn isRegExp(v: Value) bool {
    return v == .object and v.object.class == .regexp;
}

fn strSplit(it: *Interp, c: Call) Err!Value {
    const s = try thisString(it, c);
    const out = try it.newArray(&.{});
    const limit: usize = if (c.arg(1) == .undefined) std.math.maxInt(u32) else try it.toUint32(c.arg(1));
    if (limit == 0) return .{ .object = out };
    if (c.arg(0) == .undefined) {
        try out.items.append(it.a, Value.str(s));
        return .{ .object = out };
    }
    if (isRegExp(c.arg(0))) {
        const re = c.arg(0).object.re.?;
        if (s.len == 0) {
            if ((try re.matchHere(it, s, 0)) == null) try out.items.append(it.a, Value.str(s));
            return .{ .object = out };
        }
        var p: usize = 0;
        var q: usize = 0;
        while (q < s.len) {
            const m = (try re.matchHere(it, s, q)) orelse {
                q = nextBoundary(s, q);
                continue;
            };
            const e = m.caps[1];
            if (e == p or e == q and m.caps[0] == e and e == p) {
                q = nextBoundary(s, q);
                continue;
            }
            if (e == q and m.caps[0] == q and q == p) {
                q = nextBoundary(s, q);
                continue;
            }
            try out.items.append(it.a, Value.str(s[p..q]));
            if (out.items.items.len >= limit) return .{ .object = out };
            var g: usize = 1;
            while (g < re.ngroups) : (g += 1) {
                const a = m.caps[2 * g];
                const b = m.caps[2 * g + 1];
                try out.items.append(it.a, if (a < 0 or b < 0) .undefined else Value.str(s[@intCast(a)..@intCast(b)]));
                if (out.items.items.len >= limit) return .{ .object = out };
            }
            p = @intCast(e);
            q = if (e == m.caps[0]) nextBoundary(s, p) else p;
        }
        try out.items.append(it.a, Value.str(s[p..]));
        return .{ .object = out };
    }
    const sep = try it.toString(c.arg(0));
    if (sep.len == 0) {
        const items = try arrayLike(it, Value.str(s));
        try out.items.appendSlice(it.a, items[0..@min(items.len, limit)]);
        return .{ .object = out };
    }
    var rest = s;
    while (std.mem.indexOf(u8, rest, sep)) |i| {
        try it.budget.step(1);
        try out.items.append(it.a, Value.str(rest[0..i]));
        if (out.items.items.len >= limit) return .{ .object = out };
        rest = rest[i + sep.len ..];
    }
    try out.items.append(it.a, Value.str(rest));
    return .{ .object = out };
}

fn nextBoundary(s: []const u8, i: usize) usize {
    if (i >= s.len) return i + 1;
    var j = i;
    _ = nextCp(s, &j);
    return j;
}

/// Expand `$` patterns of a replacement string.
fn expandReplacement(it: *Interp, out: *std.ArrayList(u8), repl: []const u8, s: []const u8, caps: []const isize, ngroups: usize) Err!void {
    var i: usize = 0;
    while (i < repl.len) : (i += 1) {
        const ch = repl[i];
        if (ch != '$' or i + 1 >= repl.len) {
            try out.append(it.a, ch);
            continue;
        }
        const n = repl[i + 1];
        switch (n) {
            '$' => {
                try out.append(it.a, '$');
                i += 1;
            },
            '&' => {
                try out.appendSlice(it.a, s[@intCast(caps[0])..@intCast(caps[1])]);
                i += 1;
            },
            '`' => {
                try out.appendSlice(it.a, s[0..@intCast(caps[0])]);
                i += 1;
            },
            '\'' => {
                try out.appendSlice(it.a, s[@intCast(caps[1])..]);
                i += 1;
            },
            '0'...'9' => {
                var g: usize = n - '0';
                var used: usize = 1;
                if (i + 2 < repl.len and std.ascii.isDigit(repl[i + 2])) {
                    const g2 = g * 10 + (repl[i + 2] - '0');
                    if (g2 >= 1 and g2 < ngroups) {
                        g = g2;
                        used = 2;
                    }
                }
                if (g >= 1 and g < ngroups) {
                    const a = caps[2 * g];
                    const b = caps[2 * g + 1];
                    if (a >= 0 and b >= 0) try out.appendSlice(it.a, s[@intCast(a)..@intCast(b)]);
                    i += used;
                } else try out.append(it.a, '$');
            },
            else => try out.append(it.a, '$'),
        }
        try it.checkLen(out.items.len);
    }
}

fn replaceOne(it: *Interp, out: *std.ArrayList(u8), repl: Value, s: []const u8, caps: []const isize, ngroups: usize) Err!void {
    if (repl == .object and repl.object.callable()) {
        var args: std.ArrayList(Value) = .empty;
        for (0..ngroups) |g| {
            const a = caps[2 * g];
            const b = caps[2 * g + 1];
            try args.append(it.a, if (a < 0 or b < 0) .undefined else Value.str(s[@intCast(a)..@intCast(b)]));
        }
        try args.append(it.a, Value.num(@floatFromInt(utf16Len(s[0..@intCast(caps[0])]))));
        try args.append(it.a, Value.str(s));
        const r = try it.callFunction(repl, .undefined, args.items);
        try out.appendSlice(it.a, try it.toString(r));
    } else try expandReplacement(it, out, try it.toString(repl), s, caps, ngroups);
    try it.checkLen(out.items.len);
}

fn strReplace(it: *Interp, c: Call) Err!Value {
    const s = try thisString(it, c);
    const repl = c.arg(1);
    const repl_v: Value = if (repl == .object and repl.object.callable()) repl else Value.str(try it.toString(repl));
    var out: std.ArrayList(u8) = .empty;
    if (isRegExp(c.arg(0))) {
        const ro = c.arg(0).object;
        const re = ro.re.?;
        var p: usize = 0;
        var q: usize = 0;
        while (q <= s.len) {
            const m = (try re.matchFrom(it, s, q)) orelse break;
            const st: usize = @intCast(m.caps[0]);
            const en: usize = @intCast(m.caps[1]);
            try out.appendSlice(it.a, s[p..st]);
            try replaceOne(it, &out, repl_v, s, m.caps, re.ngroups);
            p = en;
            if (!re.global) break;
            q = if (en == st) nextBoundary(s, en) else en;
            if (en == st and en < s.len) {
                // An empty match: keep the character it stood before.
            }
        }
        if (re.global) try it.put(ro, "lastIndex", Value.num(0));
        if (p <= s.len) try out.appendSlice(it.a, s[p..]);
        return Value.str(out.items);
    }
    const pat = try it.toString(c.arg(0));
    const i = std.mem.indexOf(u8, s, pat) orelse return Value.str(s);
    try out.appendSlice(it.a, s[0..i]);
    const caps = [_]isize{ @intCast(i), @intCast(i + pat.len) };
    try replaceOne(it, &out, repl_v, s, &caps, 1);
    try out.appendSlice(it.a, s[i + pat.len ..]);
    return Value.str(out.items);
}

fn toRegExp(it: *Interp, v: Value) Err!*Object {
    if (isRegExp(v)) return v.object;
    const src = if (v == .undefined) "" else try it.toString(v);
    return it.newRegExp(src, "");
}

fn strMatch(it: *Interp, c: Call) Err!Value {
    const s = try thisString(it, c);
    const ro = try toRegExp(it, c.arg(0));
    const re = ro.re.?;
    if (!re.global) return regexpExecOn(it, ro, s);
    const out = try it.newArray(&.{});
    var q: usize = 0;
    while (q <= s.len) {
        const m = (try re.matchFrom(it, s, q)) orelse break;
        const st: usize = @intCast(m.caps[0]);
        const en: usize = @intCast(m.caps[1]);
        try out.items.append(it.a, Value.str(s[st..en]));
        q = if (en == st) nextBoundary(s, en) else en;
    }
    try it.put(ro, "lastIndex", Value.num(0));
    if (out.items.items.len == 0) return .null;
    return .{ .object = out };
}

fn strSearch(it: *Interp, c: Call) Err!Value {
    const s = try thisString(it, c);
    const ro = try toRegExp(it, c.arg(0));
    const m = (try ro.re.?.matchFrom(it, s, 0)) orelse return Value.num(-1);
    return Value.num(@floatFromInt(utf16Len(s[0..@intCast(m.caps[0])])));
}

// Number and Boolean

const number_statics = [_]Native{
    constant("MAX_VALUE", std.math.floatMax(f64)),
    constant("MIN_VALUE", 5e-324),
    constant("NaN", std.math.nan(f64)),
    constant("POSITIVE_INFINITY", std.math.inf(f64)),
    constant("NEGATIVE_INFINITY", -std.math.inf(f64)),
    constant("MAX_SAFE_INTEGER", 9007199254740991),
    constant("MIN_SAFE_INTEGER", -9007199254740991),
    constant("EPSILON", std.math.floatEps(f64)),
    .{ .name = "isNaN", .f = numIsNaN, .len = 1 },
    .{ .name = "isFinite", .f = numIsFinite, .len = 1 },
    .{ .name = "isInteger", .f = numIsInteger, .len = 1 },
    .{ .name = "parseFloat", .f = gParseFloat, .len = 1 },
    .{ .name = "parseInt", .f = gParseInt, .len = 2 },
};

const number_proto = [_]Native{
    ctorRef("Number"),
    .{ .name = "toString", .f = numToString, .len = 1 },
    .{ .name = "toLocaleString", .f = numToLocaleString },
    .{ .name = "valueOf", .f = numValueOf },
    .{ .name = "toFixed", .f = numToFixed, .len = 1 },
    .{ .name = "toPrecision", .f = numToPrecision, .len = 1 },
    .{ .name = "toExponential", .f = numToExponential, .len = 1 },
};

const boolean_proto = [_]Native{
    ctorRef("Boolean"),
    .{ .name = "toString", .f = boolToString },
    .{ .name = "valueOf", .f = boolValueOf },
};

fn ctorNumber(it: *Interp, c: Call) Err!Value {
    const x: f64 = if (c.args.len == 0) 0 else try it.toNumber(c.args[0]);
    if (!c.construct) return Value.num(x);
    return .{ .object = try it.toObject(Value.num(x)) };
}

fn ctorBoolean(it: *Interp, c: Call) Err!Value {
    const b = Interp.toBoolean(c.arg(0));
    if (!c.construct) return Value.boolean_(b);
    return .{ .object = try it.toObject(Value.boolean_(b)) };
}

fn numIsNaN(_: *Interp, c: Call) Err!Value {
    return Value.boolean_(c.arg(0) == .number and std.math.isNan(c.arg(0).number));
}

fn numIsFinite(_: *Interp, c: Call) Err!Value {
    return Value.boolean_(c.arg(0) == .number and std.math.isFinite(c.arg(0).number));
}

fn numIsInteger(_: *Interp, c: Call) Err!Value {
    return Value.boolean_(c.arg(0) == .number and std.math.isFinite(c.arg(0).number) and @trunc(c.arg(0).number) == c.arg(0).number);
}

fn thisNumber(it: *Interp, c: Call) Err!f64 {
    return switch (c.this) {
        .number => |x| x,
        .object => |o| if (o.class == .number) o.prim.number else it.throwError(.type_error, "not a number", .{}),
        else => it.throwError(.type_error, "not a number", .{}),
    };
}

fn numValueOf(it: *Interp, c: Call) Err!Value {
    return Value.num(try thisNumber(it, c));
}

fn numToString(it: *Interp, c: Call) Err!Value {
    const x = try thisNumber(it, c);
    const radix: f64 = if (c.arg(0) == .undefined) 10 else try it.toInteger(c.arg(0));
    if (radix < 2 or radix > 36) return it.throwError(.range_error, "toString() radix must be between 2 and 36", .{});
    if (radix == 10 or std.math.isNan(x) or std.math.isInf(x)) return Value.str(try numberToString(it.a, x));
    var out: std.ArrayList(u8) = .empty;
    var v = @abs(x);
    var int = @floor(v);
    var frac = v - int;
    var digits: std.ArrayList(u8) = .empty;
    if (int == 0) try digits.append(it.a, '0');
    var guard: usize = 0;
    while (int > 0 and guard < 1100) : (guard += 1) {
        const d = @mod(int, radix);
        try digits.append(it.a, std.fmt.digitToChar(@intFromFloat(d), .lower));
        int = @floor(int / radix);
    }
    if (x < 0) try out.append(it.a, '-');
    std.mem.reverse(u8, digits.items);
    try out.appendSlice(it.a, digits.items);
    if (frac > 0) {
        try out.append(it.a, '.');
        var n: usize = 0;
        while (frac > 0 and n < 52) : (n += 1) {
            frac *= radix;
            const d = @floor(frac);
            try out.append(it.a, std.fmt.digitToChar(@intFromFloat(d), .lower));
            frac -= d;
        }
    }
    v = 0;
    return Value.str(out.items);
}

fn numToLocaleString(it: *Interp, c: Call) Err!Value {
    const x = try thisNumber(it, c);
    if (!std.math.isFinite(x)) return Value.str(try numberToString(it.a, x));
    // en-US: grouped thousands, at most three decimals.
    const fixed = try toFixedExact(it.a, x, 3);
    var t = fixed;
    while (t[t.len - 1] == '0') t = t[0 .. t.len - 1];
    if (t[t.len - 1] == '.') t = t[0 .. t.len - 1];
    return Value.str(try groupThousands(it.a, t, ',', '.'));
}

fn groupThousands(a: Allocator, s: []const u8, sep: u8, point: u8) ![]const u8 {
    var neg = false;
    var t = s;
    if (t.len > 0 and t[0] == '-') {
        neg = true;
        t = t[1..];
    }
    const dot = std.mem.indexOfScalar(u8, t, '.') orelse t.len;
    var out: std.ArrayList(u8) = .empty;
    if (neg) try out.append(a, '-');
    for (t[0..dot], 0..) |ch, i| {
        if (i > 0 and (dot - i) % 3 == 0 and sep != 0) try out.append(a, sep);
        try out.append(a, ch);
    }
    if (dot < t.len) {
        try out.append(a, point);
        try out.appendSlice(a, t[dot + 1 ..]);
    }
    return out.items;
}

/// Number.prototype.toFixed: the exact value of `x`, rounded half up.
pub fn toFixedExact(a: Allocator, x: f64, f: u5) ![]const u8 {
    if (std.math.isNan(x)) return "NaN";
    if (@abs(x) >= 1e21 or std.math.isInf(x)) return numberToString(a, x);
    const neg = x < 0;
    const v = @abs(x);
    const bits: u64 = @bitCast(v);
    const exp_bits: i32 = @intCast((bits >> 52) & 0x7FF);
    const frac_bits = bits & ((@as(u64, 1) << 52) - 1);
    var m: u256 = undefined;
    var e: i32 = undefined;
    if (exp_bits == 0) {
        m = frac_bits;
        e = -1074;
    } else {
        m = frac_bits | (@as(u64, 1) << 52);
        e = exp_bits - 1075;
    }
    var p10: u256 = 1;
    for (0..f) |_| p10 *= 10;
    var n: u256 = 0;
    if (e >= 0) {
        n = (m << @intCast(e)) * p10;
    } else {
        const num = m * p10;
        const sh: u32 = @intCast(-e);
        if (sh < 200) {
            n = num >> @intCast(sh);
            const rem = num - (n << @intCast(sh));
            if (rem >= (@as(u256, 1) << @intCast(sh - 1))) n += 1;
        }
    }
    var digits = try std.fmt.allocPrint(a, "{d}", .{n});
    if (digits.len <= f) {
        const padded = try a.alloc(u8, f + 1);
        @memset(padded[0 .. f + 1 - digits.len], '0');
        @memcpy(padded[f + 1 - digits.len ..], digits);
        digits = padded;
    }
    var out: std.ArrayList(u8) = .empty;
    if (neg) try out.append(a, '-');
    try out.appendSlice(a, digits[0 .. digits.len - f]);
    if (f > 0) {
        try out.append(a, '.');
        try out.appendSlice(a, digits[digits.len - f ..]);
    }
    return out.items;
}

fn numToFixed(it: *Interp, c: Call) Err!Value {
    const x = try thisNumber(it, c);
    const f = try it.toInteger(c.arg(0));
    if (f < 0 or f > 20) return it.throwError(.range_error, "toFixed() digits argument must be between 0 and 20", .{});
    return Value.str(try toFixedExact(it.a, x, @intFromFloat(f)));
}

/// Digits of `x` (> 0) rounded to `p` significant digits, and the
/// exponent of the first.
fn roundedDigits(x: f64, p: usize, digits: *[32]u8, e: *i32) void {
    var buf: [64]u8 = undefined;
    const s = std.fmt.float.render(&buf, x, .{ .mode = .scientific, .precision = p - 1 }) catch unreachable;
    const epos = std.mem.indexOfScalar(u8, s, 'e') orelse s.len;
    var n: usize = 0;
    for (s[0..epos]) |ch| if (std.ascii.isDigit(ch) and n < 32) {
        digits[n] = ch;
        n += 1;
    };
    while (n < p) : (n += 1) digits[n] = '0';
    e.* = if (epos < s.len) std.fmt.parseInt(i32, s[epos + 1 ..], 10) catch 0 else 0;
}

fn numToPrecision(it: *Interp, c: Call) Err!Value {
    const x = try thisNumber(it, c);
    if (c.arg(0) == .undefined) return Value.str(try numberToString(it.a, x));
    const pf = try it.toInteger(c.arg(0));
    if (std.math.isNan(x) or std.math.isInf(x)) return Value.str(try numberToString(it.a, x));
    if (pf < 1 or pf > 21) return it.throwError(.range_error, "toPrecision() argument must be between 1 and 21", .{});
    const p: usize = @intFromFloat(pf);
    var out: std.ArrayList(u8) = .empty;
    if (x < 0) try out.append(it.a, '-');
    var digits: [32]u8 = undefined;
    var e: i32 = 0;
    if (x == 0) {
        @memset(digits[0..p], '0');
    } else roundedDigits(@abs(x), p, &digits, &e);
    const pi: i32 = @intCast(p);
    if (e < -6 or e >= pi) {
        try out.append(it.a, digits[0]);
        if (p > 1) {
            try out.append(it.a, '.');
            try out.appendSlice(it.a, digits[1..p]);
        }
        try out.print(it.a, "e{s}{d}", .{ if (e >= 0) "+" else "-", @abs(e) });
    } else if (e == pi - 1) {
        try out.appendSlice(it.a, digits[0..p]);
    } else if (e >= 0) {
        const k: usize = @intCast(e + 1);
        try out.appendSlice(it.a, digits[0..k]);
        try out.append(it.a, '.');
        try out.appendSlice(it.a, digits[k..p]);
    } else {
        try out.appendSlice(it.a, "0.");
        try out.appendNTimes(it.a, '0', @intCast(-(e + 1)));
        try out.appendSlice(it.a, digits[0..p]);
    }
    return Value.str(out.items);
}

fn numToExponential(it: *Interp, c: Call) Err!Value {
    const x = try thisNumber(it, c);
    if (std.math.isNan(x) or std.math.isInf(x)) return Value.str(try numberToString(it.a, x));
    var digits: [32]u8 = undefined;
    var e: i32 = 0;
    var p: usize = undefined;
    if (c.arg(0) == .undefined) {
        if (x == 0) {
            digits[0] = '0';
            p = 1;
        } else shortest(@abs(x), &digits, &p, &e);
    } else {
        const f = try it.toInteger(c.arg(0));
        if (f < 0 or f > 20) return it.throwError(.range_error, "toExponential() argument must be between 0 and 20", .{});
        p = @as(usize, @intFromFloat(f)) + 1;
        if (x == 0) {
            @memset(digits[0..p], '0');
        } else roundedDigits(@abs(x), p, &digits, &e);
    }
    var out: std.ArrayList(u8) = .empty;
    if (x < 0) try out.append(it.a, '-');
    try out.append(it.a, digits[0]);
    if (p > 1) {
        try out.append(it.a, '.');
        try out.appendSlice(it.a, digits[1..p]);
    }
    try out.print(it.a, "e{s}{d}", .{ if (e >= 0) "+" else "-", @abs(e) });
    return Value.str(out.items);
}

fn thisBool(it: *Interp, c: Call) Err!bool {
    return switch (c.this) {
        .boolean => |b| b,
        .object => |o| if (o.class == .boolean) o.prim.boolean else it.throwError(.type_error, "not a boolean", .{}),
        else => it.throwError(.type_error, "not a boolean", .{}),
    };
}

fn boolToString(it: *Interp, c: Call) Err!Value {
    return Value.str(if (try thisBool(it, c)) "true" else "false");
}

fn boolValueOf(it: *Interp, c: Call) Err!Value {
    return Value.boolean_(try thisBool(it, c));
}

// Math

const math_natives = [_]Native{
    constant("PI", std.math.pi),
    constant("E", std.math.e),
    constant("LN2", std.math.ln2),
    constant("LN10", std.math.ln10),
    constant("LOG2E", std.math.log2e),
    constant("LOG10E", std.math.log10e),
    constant("SQRT2", std.math.sqrt2),
    constant("SQRT1_2", 1.0 / std.math.sqrt2),
    .{ .name = "abs", .f = math1(mAbs), .len = 1 },
    .{ .name = "acos", .f = math1(mAcos), .len = 1 },
    .{ .name = "asin", .f = math1(mAsin), .len = 1 },
    .{ .name = "atan", .f = math1(mAtan), .len = 1 },
    .{ .name = "atan2", .f = mAtan2, .len = 2 },
    .{ .name = "ceil", .f = math1(mCeil), .len = 1 },
    .{ .name = "cos", .f = math1(mCos), .len = 1 },
    .{ .name = "exp", .f = math1(mExp), .len = 1 },
    .{ .name = "floor", .f = math1(mFloor), .len = 1 },
    .{ .name = "log", .f = math1(mLog), .len = 1 },
    .{ .name = "log10", .f = math1(mLog10), .len = 1 },
    .{ .name = "max", .f = mMax, .len = 2 },
    .{ .name = "min", .f = mMin, .len = 2 },
    .{ .name = "pow", .f = mPow, .len = 2 },
    .{ .name = "random", .f = mRandom },
    .{ .name = "round", .f = math1(mRound), .len = 1 },
    .{ .name = "sin", .f = math1(mSin), .len = 1 },
    .{ .name = "sqrt", .f = math1(mSqrt), .len = 1 },
    .{ .name = "tan", .f = math1(mTan), .len = 1 },
    .{ .name = "trunc", .f = math1(mTrunc), .len = 1 },
    .{ .name = "sign", .f = math1(mSign), .len = 1 },
};

fn math1(comptime f: fn (f64) f64) NativeFn {
    return struct {
        fn call(it: *Interp, c: Call) Err!Value {
            return Value.num(f(try it.toNumber(c.arg(0))));
        }
    }.call;
}

fn mAcos(x: f64) f64 {
    return std.math.acos(x);
}
fn mAsin(x: f64) f64 {
    return std.math.asin(x);
}
fn mAtan(x: f64) f64 {
    return std.math.atan(x);
}
fn mAbs(x: f64) f64 {
    return @abs(x);
}
fn mCeil(x: f64) f64 {
    return @ceil(x);
}
fn mFloor(x: f64) f64 {
    return @floor(x);
}
fn mCos(x: f64) f64 {
    return @cos(x);
}
fn mSin(x: f64) f64 {
    return @sin(x);
}
fn mTan(x: f64) f64 {
    return @tan(x);
}
fn mExp(x: f64) f64 {
    return @exp(x);
}
fn mLog(x: f64) f64 {
    return @log(x);
}
fn mLog10(x: f64) f64 {
    return @log10(x);
}
fn mSqrt(x: f64) f64 {
    return @sqrt(x);
}
fn mTrunc(x: f64) f64 {
    return @trunc(x);
}
fn mSign(x: f64) f64 {
    if (std.math.isNan(x) or x == 0) return x;
    return if (x > 0) 1 else -1;
}

fn mRound(x: f64) f64 {
    if (std.math.isNan(x) or std.math.isInf(x)) return x;
    const r = @floor(x);
    return if (x - r >= 0.5) r + 1 else r;
}

fn mAtan2(it: *Interp, c: Call) Err!Value {
    return Value.num(std.math.atan2(try it.toNumber(c.arg(0)), try it.toNumber(c.arg(1))));
}

fn mPow(it: *Interp, c: Call) Err!Value {
    const x = try it.toNumber(c.arg(0));
    const y = try it.toNumber(c.arg(1));
    if (std.math.isNan(y)) return Value.num(std.math.nan(f64));
    if (@abs(x) == 1 and std.math.isInf(y)) return Value.num(std.math.nan(f64));
    return Value.num(std.math.pow(f64, x, y));
}

fn mMax(it: *Interp, c: Call) Err!Value {
    var r = -std.math.inf(f64);
    for (c.args) |a| {
        const x = try it.toNumber(a);
        if (std.math.isNan(x)) return Value.num(x);
        if (x > r) r = x;
    }
    return Value.num(r);
}

fn mMin(it: *Interp, c: Call) Err!Value {
    var r = std.math.inf(f64);
    for (c.args) |a| {
        const x = try it.toNumber(a);
        if (std.math.isNan(x)) return Value.num(x);
        if (x < r) r = x;
    }
    return Value.num(r);
}

/// Deterministic (xorshift), so filling a form twice gives the same
/// result.
fn mRandom(it: *Interp, _: Call) Err!Value {
    var x = it.seed;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    it.seed = x;
    return Value.num(@as(f64, @floatFromInt(x >> 11)) / 9007199254740992.0);
}

// Errors

const error_proto = [_]Native{
    ctorRef("Error"),
    .{ .name = "toString", .f = errToString },
};

fn errorCtor(comptime kind: ErrorKind) NativeFn {
    return struct {
        fn f(it: *Interp, c: Call) Err!Value {
            const msg: []const u8 = if (c.arg(0) == .undefined) "" else try it.toString(c.arg(0));
            const o = try it.newObject(errorProto(kind));
            o.class = .error_;
            if (c.arg(0) != .undefined) try o.addProp(it.a, "message", Value.str(msg), false);
            try o.addProp(it.a, "lineNumber", Value.num(@floatFromInt(it.line)), false);
            return .{ .object = o };
        }
    }.f;
}

fn errToString(it: *Interp, c: Call) Err!Value {
    if (c.this != .object) return it.throwError(.type_error, "Error.prototype.toString called on a non-object", .{});
    const name_v = try it.get(c.this.object, "name");
    const msg_v = try it.get(c.this.object, "message");
    const name = if (name_v == .undefined) "Error" else try it.toString(name_v);
    const msg = if (msg_v == .undefined) "" else try it.toString(msg_v);
    if (msg.len == 0) return Value.str(name);
    if (name.len == 0) return Value.str(msg);
    return Value.str(try std.fmt.allocPrint(it.a, "{s}: {s}", .{ name, msg }));
}

// Console and util (Acrobat)

const console_natives = [_]Native{
    .{ .name = "println", .f = consolePrintln, .len = 1 },
    .{ .name = "log", .f = consolePrintln, .len = 1 },
    .{ .name = "show", .f = nopFn },
    .{ .name = "hide", .f = nopFn },
    .{ .name = "clear", .f = nopFn },
};

fn consolePrintln(it: *Interp, c: Call) Err!Value {
    var out: std.ArrayList(u8) = .empty;
    for (c.args, 0..) |x, i| {
        if (i > 0) try out.append(it.a, ' ');
        try out.appendSlice(it.a, try it.toString(x));
    }
    it.host.note(out.items);
    return .undefined;
}

const app_natives = [_]Native{
    .{ .name = "alert", .f = appAlert, .len = 1 },
    .{ .name = "beep", .f = nopFn },
    .{ .name = "viewerType", .make = struct {
        fn f(_: *Interp) Err!Value {
            return Value.str("Exchange-Pro");
        }
    }.f },
    .{ .name = "viewerVersion", .make = struct {
        fn f(_: *Interp) Err!Value {
            return Value.num(11);
        }
    }.f },
};

/// app.alert(cMsg) or app.alert({cMsg: ...}): a note; returns 1 (OK).
fn appAlert(it: *Interp, c: Call) Err!Value {
    var v = c.arg(0);
    if (v == .object and v.object.class == .object) v = try it.get(v.object, "cMsg");
    it.host.note(if (v == .undefined) "" else try it.toString(v));
    return Value.num(1);
}

const util_natives = [_]Native{
    .{ .name = "printd", .f = utilPrintd, .len = 2 },
    .{ .name = "printx", .f = utilPrintx, .len = 2 },
    .{ .name = "printf", .f = utilPrintf, .len = 1 },
    .{ .name = "scand", .f = utilScand, .len = 2 },
};

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

/// util.printd: format a date with an Acrobat date format (or an XFA
/// picture clause when the third argument is true).
fn utilPrintd(it: *Interp, c: Call) Err!Value {
    const dv = c.arg(1);
    if (dv != .object or dv.object.class != .date) return it.throwError(.type_error, "util.printd needs a Date", .{});
    const t = dv.object.prim.number;
    if (std.math.isNan(t)) return Value.str("Invalid Date");
    const f = dateFields(t);
    if (c.arg(0) == .number) {
        const fmt: []const u8 = switch (@as(i64, @intFromFloat(std.math.clamp(@trunc(c.arg(0).number), 0, 3)))) {
            0 => "D:yyyymmddHHMMss",
            1 => "yyyy.mm.dd HH:MM:ss",
            else => "yyyy/mm/dd HH:MM:ss",
        };
        return Value.str(try printDate(it.a, fmt, f));
    }
    const fmt = try it.toString(c.arg(0));
    if (Interp.toBoolean(c.arg(2))) {
        const iso = try std.fmt.allocPrint(it.a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{ @as(u32, @intCast(std.math.clamp(f.year, 0, 9999))), f.month + 1, f.day, f.hour, f.minute, f.second });
        const r = try picture.format(it.a, fmt, .{ .text = iso }, picture.locale(null));
        return Value.str(r orelse "");
    }
    return Value.str(try printDate(it.a, fmt, f));
}

const date_tokens = [_][]const u8{ "mmmm", "mmm", "mm", "m", "dddd", "ddd", "dd", "d", "yyyy", "yy", "HH", "H", "hh", "h", "MM", "M", "ss", "s", "tt", "t" };

fn printDate(a: Allocator, fmt: []const u8, f: DateFields) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < fmt.len) {
        if (fmt[i] == '\\' and i + 1 < fmt.len) {
            try out.append(a, fmt[i + 1]);
            i += 2;
            continue;
        }
        for (date_tokens) |tok| if (std.mem.startsWith(u8, fmt[i..], tok)) {
            const h12 = if (f.hour % 12 == 0) 12 else f.hour % 12;
            const year: i64 = f.year;
            if (std.mem.eql(u8, tok, "mmmm")) {
                try out.appendSlice(a, month_names[f.month]);
            } else if (std.mem.eql(u8, tok, "mmm")) {
                try out.appendSlice(a, month_names[f.month][0..3]);
            } else if (std.mem.eql(u8, tok, "mm")) {
                try out.print(a, "{d:0>2}", .{f.month + 1});
            } else if (std.mem.eql(u8, tok, "m")) {
                try out.print(a, "{d}", .{f.month + 1});
            } else if (std.mem.eql(u8, tok, "dddd")) {
                try out.appendSlice(a, day_names[f.weekday]);
            } else if (std.mem.eql(u8, tok, "ddd")) {
                try out.appendSlice(a, day_names[f.weekday][0..3]);
            } else if (std.mem.eql(u8, tok, "dd")) {
                try out.print(a, "{d:0>2}", .{f.day});
            } else if (std.mem.eql(u8, tok, "d")) {
                try out.print(a, "{d}", .{f.day});
            } else if (std.mem.eql(u8, tok, "yyyy")) {
                try out.print(a, "{d:0>4}", .{@as(u64, @intCast(@max(year, 0)))});
            } else if (std.mem.eql(u8, tok, "yy")) {
                try out.print(a, "{d:0>2}", .{@as(u64, @intCast(@mod(year, 100)))});
            } else if (std.mem.eql(u8, tok, "HH")) {
                try out.print(a, "{d:0>2}", .{f.hour});
            } else if (std.mem.eql(u8, tok, "H")) {
                try out.print(a, "{d}", .{f.hour});
            } else if (std.mem.eql(u8, tok, "hh")) {
                try out.print(a, "{d:0>2}", .{h12});
            } else if (std.mem.eql(u8, tok, "h")) {
                try out.print(a, "{d}", .{h12});
            } else if (std.mem.eql(u8, tok, "MM")) {
                try out.print(a, "{d:0>2}", .{f.minute});
            } else if (std.mem.eql(u8, tok, "M")) {
                try out.print(a, "{d}", .{f.minute});
            } else if (std.mem.eql(u8, tok, "ss")) {
                try out.print(a, "{d:0>2}", .{f.second});
            } else if (std.mem.eql(u8, tok, "s")) {
                try out.print(a, "{d}", .{f.second});
            } else if (std.mem.eql(u8, tok, "tt")) {
                try out.appendSlice(a, if (f.hour < 12) "am" else "pm");
            } else if (std.mem.eql(u8, tok, "t")) {
                try out.appendSlice(a, if (f.hour < 12) "a" else "p");
            }
            i += tok.len;
            continue :outer;
        };
        try out.append(a, fmt[i]);
        i += 1;
    }
    return out.items;
}

/// util.scand: read a date written in an Acrobat date format; null when
/// it does not fit.
fn utilScand(it: *Interp, c: Call) Err!Value {
    const fmt = try it.toString(c.arg(0));
    const s = try it.toString(c.arg(1));
    const now = dateFields(@floatFromInt(it.host.now()));
    var year: i64 = now.year;
    var month: i64 = now.month;
    var day: i64 = now.day;
    var hour: i64 = 0;
    var minute: i64 = 0;
    var second: i64 = 0;
    var pm: ?bool = null;
    var i: usize = 0;
    var j: usize = 0;
    outer: while (i < fmt.len) {
        if (fmt[i] == '\\' and i + 1 < fmt.len) {
            if (j >= s.len or s[j] != fmt[i + 1]) return .null;
            i += 2;
            j += 1;
            continue;
        }
        for (date_tokens) |tok| if (std.mem.startsWith(u8, fmt[i..], tok)) {
            i += tok.len;
            if (std.mem.eql(u8, tok, "mmmm") or std.mem.eql(u8, tok, "mmm")) {
                const m = monthName(s[j..]) orelse return .null;
                month = @intCast(m[0]);
                j += m[1];
            } else if (std.mem.eql(u8, tok, "dddd") or std.mem.eql(u8, tok, "ddd")) {
                while (j < s.len and std.ascii.isAlphabetic(s[j])) j += 1;
            } else if (std.mem.eql(u8, tok, "tt") or std.mem.eql(u8, tok, "t")) {
                if (j >= s.len) return .null;
                pm = (s[j] | 0x20) == 'p';
                j += 1;
                if (j < s.len and (s[j] | 0x20) == 'm') j += 1;
            } else {
                const max: usize = if (std.mem.eql(u8, tok, "yyyy")) 4 else 2;
                const start = j;
                while (j < s.len and j - start < max and std.ascii.isDigit(s[j])) j += 1;
                if (j == start) return .null;
                const v = std.fmt.parseInt(i64, s[start..j], 10) catch return .null;
                switch (tok[0]) {
                    'm' => month = v - 1,
                    'd' => day = v,
                    'y' => year = if (tok.len == 2) (if (v < 50) 2000 + v else 1900 + v) else v,
                    'H', 'h' => hour = v,
                    'M' => minute = v,
                    's' => second = v,
                    else => {},
                }
            }
            continue :outer;
        };
        if (j >= s.len or s[j] != fmt[i]) return .null;
        i += 1;
        j += 1;
    }
    if (pm) |p| {
        if (p and hour < 12) hour += 12;
        if (!p and hour == 12) hour = 0;
    }
    if (month < 0 or month > 11 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59) return .null;
    const t = makeDate(makeDay(@floatFromInt(year), @floatFromInt(month), @floatFromInt(day)), makeTime(@floatFromInt(hour), @floatFromInt(minute), @floatFromInt(second), 0));
    return .{ .object = try newDate(it, timeClip(t)) };
}

fn monthName(s: []const u8) ?struct { usize, usize } {
    for (month_names, 0..) |m, i| {
        if (s.len >= m.len and std.ascii.eqlIgnoreCase(s[0..m.len], m)) return .{ i, m.len };
    }
    for (month_names, 0..) |m, i| {
        if (s.len >= 3 and std.ascii.eqlIgnoreCase(s[0..3], m[0..3])) return .{ i, 3 };
    }
    return null;
}

/// util.printx: format text with a mask (`9` digit, `A` letter, `X`
/// letter or digit, `?` any character, `*` the rest, `<`/`>`/`=` case).
fn utilPrintx(it: *Interp, c: Call) Err!Value {
    const fmt = try it.toString(c.arg(0));
    const src = try it.toString(c.arg(1));
    var out: std.ArrayList(u8) = .empty;
    var j: usize = 0;
    var case: enum { keep, lower, upper } = .keep;
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        const ch = fmt[i];
        switch (ch) {
            '\\' => {
                i += 1;
                if (i < fmt.len) try out.append(it.a, fmt[i]);
            },
            '<' => case = .lower,
            '>' => case = .upper,
            '=' => case = .keep,
            '?', 'X', 'A', '9' => {
                while (j < src.len) {
                    const s = src[j];
                    const ok = switch (ch) {
                        '?' => true,
                        'X' => std.ascii.isAlphanumeric(s),
                        'A' => std.ascii.isAlphabetic(s),
                        else => std.ascii.isDigit(s),
                    };
                    j += 1;
                    if (ok) {
                        try out.append(it.a, switch (case) {
                            .keep => s,
                            .lower => std.ascii.toLower(s),
                            .upper => std.ascii.toUpper(s),
                        });
                        break;
                    }
                }
            },
            '*' => {
                for (src[@min(j, src.len)..]) |s| try out.append(it.a, switch (case) {
                    .keep => s,
                    .lower => std.ascii.toLower(s),
                    .upper => std.ascii.toUpper(s),
                });
                j = src.len;
            },
            else => try out.append(it.a, ch),
        }
    }
    return Value.str(out.items);
}

/// util.printf: `%[,sep][flags][width][.precision](d|f|s|x)`.
fn utilPrintf(it: *Interp, c: Call) Err!Value {
    const fmt = try it.toString(c.arg(0));
    var out: std.ArrayList(u8) = .empty;
    var argi: usize = 1;
    var i: usize = 0;
    while (i < fmt.len) {
        const ch = fmt[i];
        if (ch != '%') {
            try out.append(it.a, ch);
            i += 1;
            continue;
        }
        i += 1;
        if (i < fmt.len and fmt[i] == '%') {
            try out.append(it.a, '%');
            i += 1;
            continue;
        }
        var sep: u8 = 1;
        if (i + 1 < fmt.len and fmt[i] == ',' and fmt[i + 1] >= '0' and fmt[i + 1] <= '4') {
            sep = fmt[i + 1] - '0';
            i += 2;
        }
        var plus = false;
        var space = false;
        var zero = false;
        var left = false;
        var alt = false;
        while (i < fmt.len) : (i += 1) switch (fmt[i]) {
            '+' => plus = true,
            ' ' => space = true,
            '0' => zero = true,
            '-' => left = true,
            '#' => alt = true,
            else => break,
        };
        var width: usize = 0;
        while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) width = @min(width * 10 + (fmt[i] - '0'), 1000);
        var prec: ?usize = null;
        if (i < fmt.len and fmt[i] == '.') {
            i += 1;
            var p: usize = 0;
            while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) p = @min(p * 10 + (fmt[i] - '0'), 20);
            prec = p;
        }
        if (i >= fmt.len) break;
        const conv = fmt[i];
        i += 1;
        const v = if (argi < c.args.len) c.args[argi] else Value.undefined;
        argi += 1;
        var body: []const u8 = "";
        var numeric = true;
        switch (conv) {
            'd', 'f' => {
                var x = try it.toNumber(v);
                if (std.math.isNan(x)) x = 0;
                const digits: u5 = if (conv == 'd') 0 else @intCast(prec orelse 6);
                if (conv == 'd') x = @trunc(x);
                var s = try toFixedExact(it.a, @abs(x), digits);
                if (alt and digits == 0 and conv == 'f') s = try std.mem.concat(it.a, u8, &.{ s, "." });
                const seps = [_][2]u8{ .{ ',', '.' }, .{ 0, '.' }, .{ '.', ',' }, .{ 0, ',' }, .{ '\'', '.' } };
                s = try groupThousands(it.a, s, seps[sep][0], seps[sep][1]);
                const sign: []const u8 = if (x < 0) "-" else if (plus) "+" else if (space) " " else "";
                body = try std.mem.concat(it.a, u8, &.{ sign, s });
            },
            'x' => {
                const x = try it.toNumber(v);
                body = try std.fmt.allocPrint(it.a, "{x}", .{uint32(x)});
            },
            's' => {
                numeric = false;
                body = try it.toString(v);
                if (prec) |p| body = body[0..@min(body.len, p)];
            },
            else => {
                numeric = false;
                body = fmt[i - 1 .. i];
            },
        }
        if (body.len < width) {
            const pad = width - body.len;
            if (left) {
                try out.appendSlice(it.a, body);
                try out.appendNTimes(it.a, ' ', pad);
            } else if (zero and numeric) {
                var b = body;
                if (b.len > 0 and (b[0] == '-' or b[0] == '+' or b[0] == ' ')) {
                    try out.append(it.a, b[0]);
                    b = b[1..];
                }
                try out.appendNTimes(it.a, '0', pad);
                try out.appendSlice(it.a, b);
            } else {
                try out.appendNTimes(it.a, ' ', pad);
                try out.appendSlice(it.a, body);
            }
        } else try out.appendSlice(it.a, body);
        try it.checkLen(out.items.len);
    }
    return Value.str(out.items);
}

// Date (local time is UTC: scripts see no time zone)

const ms_per_day: f64 = 86_400_000;

const DateFields = struct {
    year: i32,
    /// 0 to 11.
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    ms: u16,
    /// 0 (Sunday) to 6.
    weekday: u8,
};

fn dateFields(t: f64) DateFields {
    const days = @floor(t / ms_per_day);
    const tod: i64 = @intFromFloat(t - days * ms_per_day);
    const di: i64 = @intFromFloat(days);
    const d = picture.civilFromDays(di);
    return .{
        .year = d.year,
        .month = d.month - 1,
        .day = d.day,
        .hour = @intCast(@divFloor(tod, 3_600_000)),
        .minute = @intCast(@mod(@divFloor(tod, 60_000), 60)),
        .second = @intCast(@mod(@divFloor(tod, 1000), 60)),
        .ms = @intCast(@mod(tod, 1000)),
        .weekday = @intCast(@mod(di + 4, 7)),
    };
}

fn makeTime(h: f64, m: f64, s: f64, ms: f64) f64 {
    for ([_]f64{ h, m, s, ms }) |x| if (!std.math.isFinite(x)) return std.math.nan(f64);
    return @trunc(h) * 3_600_000 + @trunc(m) * 60_000 + @trunc(s) * 1000 + @trunc(ms);
}

fn makeDay(y: f64, m: f64, d: f64) f64 {
    for ([_]f64{ y, m, d }) |x| if (!std.math.isFinite(x)) return std.math.nan(f64);
    const ym = @trunc(y) + @floor(@trunc(m) / 12);
    if (@abs(ym) > 400_000 or @abs(d) > 1e9) return std.math.nan(f64);
    const mn: u8 = @intFromFloat(@mod(@trunc(m), 12));
    const days = picture.civilDays(@intFromFloat(ym), mn + 1, 1);
    return @as(f64, @floatFromInt(days)) + @trunc(d) - 1;
}

fn makeDate(day: f64, time: f64) f64 {
    return day * ms_per_day + time;
}

fn timeClip(t: f64) f64 {
    if (!std.math.isFinite(t) or @abs(t) > 8.64e15) return std.math.nan(f64);
    return @trunc(t) + 0;
}

fn newDate(it: *Interp, t: f64) Err!*Object {
    const o = try it.newObject(.date);
    o.class = .date;
    o.prim = Value.num(t);
    return o;
}

const date_statics = [_]Native{
    .{ .name = "now", .f = dateNow },
    .{ .name = "parse", .f = dateParse, .len = 1 },
    .{ .name = "UTC", .f = dateUTC, .len = 7 },
};

fn dateNow(it: *Interp, _: Call) Err!Value {
    return Value.num(@floatFromInt(it.host.now()));
}

fn dateParse(it: *Interp, c: Call) Err!Value {
    return Value.num(parseDate(try it.toString(c.arg(0))));
}

fn fromParts(it: *Interp, args: []const Value) Err!f64 {
    var v = [_]f64{ std.math.nan(f64), 0, 1, 0, 0, 0, 0 };
    for (args[0..@min(args.len, 7)], 0..) |x, i| v[i] = try it.toNumber(x);
    if (std.math.isFinite(v[0])) {
        const y = @trunc(v[0]);
        if (y >= 0 and y <= 99) v[0] = 1900 + y;
    }
    return timeClip(makeDate(makeDay(v[0], v[1], v[2]), makeTime(v[3], v[4], v[5], v[6])));
}

fn dateUTC(it: *Interp, c: Call) Err!Value {
    return Value.num(try fromParts(it, c.args));
}

fn ctorDate(it: *Interp, c: Call) Err!Value {
    if (!c.construct) {
        return Value.str(try dateString(it.a, @floatFromInt(it.host.now()), .full));
    }
    var t: f64 = undefined;
    if (c.args.len == 0) {
        t = @floatFromInt(it.host.now());
    } else if (c.args.len == 1) {
        const x = c.args[0];
        if (x == .object and x.object.class == .date) {
            t = x.object.prim.number;
        } else {
            const p = try it.toPrimitive(x, false);
            t = if (p == .string) parseDate(p.string) else timeClip(try it.toNumber(p));
        }
    } else t = try fromParts(it, c.args);
    return .{ .object = try newDate(it, t) };
}

/// Date.parse: ISO 8601 (as toISOString writes) and the common US forms
/// ("3/5/2024", "March 5, 2024 13:04", "Tue Mar 05 2024 13:04:05 GMT+0000").
pub fn parseDate(s0: []const u8) f64 {
    const s = std.mem.trim(u8, s0, " \t\r\n");
    if (parseIsoDate(s)) |t| return t;
    return parseLooseDate(s);
}

fn digitsAt(s: []const u8, i: usize, n: usize) ?u32 {
    if (i + n > s.len) return null;
    var v: u32 = 0;
    for (s[i .. i + n]) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
        v = v * 10 + (ch - '0');
    }
    return v;
}

fn parseIsoDate(s: []const u8) ?f64 {
    var i: usize = 0;
    var year: f64 = 0;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        const v = digitsAt(s, 1, 6) orelse return null;
        year = @floatFromInt(v);
        if (s[0] == '-') year = -year;
        i = 7;
    } else {
        year = @floatFromInt(digitsAt(s, 0, 4) orelse return null);
        i = 4;
    }
    var month: f64 = 1;
    var day: f64 = 1;
    if (i < s.len and s[i] == '-') {
        month = @floatFromInt(digitsAt(s, i + 1, 2) orelse return null);
        i += 3;
        if (i < s.len and s[i] == '-') {
            day = @floatFromInt(digitsAt(s, i + 1, 2) orelse return null);
            i += 3;
        }
    }
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    var h: f64 = 0;
    var m: f64 = 0;
    var sec: f64 = 0;
    var ms: f64 = 0;
    var offset: f64 = 0;
    if (i < s.len and (s[i] == 'T' or s[i] == 't' or s[i] == ' ')) {
        h = @floatFromInt(digitsAt(s, i + 1, 2) orelse return null);
        if (i + 3 >= s.len or s[i + 3] != ':') return null;
        m = @floatFromInt(digitsAt(s, i + 4, 2) orelse return null);
        i += 6;
        if (i < s.len and s[i] == ':') {
            sec = @floatFromInt(digitsAt(s, i + 1, 2) orelse return null);
            i += 3;
            if (i < s.len and (s[i] == '.' or s[i] == ',')) {
                i += 1;
                var scale: f64 = 100;
                const start = i;
                while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
                    ms += @as(f64, @floatFromInt(s[i] - '0')) * scale;
                    scale /= 10;
                }
                if (i == start) return null;
                ms = @trunc(ms);
            }
        }
        if (h > 24 or m > 59 or sec > 59) return null;
        if (i < s.len and (s[i] == 'Z' or s[i] == 'z')) {
            i += 1;
        } else if (i < s.len and (s[i] == '+' or s[i] == '-')) {
            const sign: f64 = if (s[i] == '-') -1 else 1;
            const oh = digitsAt(s, i + 1, 2) orelse return null;
            var j = i + 3;
            if (j < s.len and s[j] == ':') j += 1;
            const om = digitsAt(s, j, 2) orelse return null;
            offset = sign * @as(f64, @floatFromInt(oh * 60 + om)) * 60_000;
            i = j + 2;
        }
    }
    if (i != s.len) return null;
    return timeClip(makeDate(makeDay(year, month - 1, day), makeTime(h, m, sec, ms)) - offset);
}

fn parseLooseDate(s: []const u8) f64 {
    const nan = std.math.nan(f64);
    var month: ?f64 = null;
    var day: ?f64 = null;
    var year: ?f64 = null;
    var h: f64 = 0;
    var m: f64 = 0;
    var sec: f64 = 0;
    var pm: ?bool = null;
    var offset: f64 = 0;
    var nums: [3]f64 = undefined;
    var nnums: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (std.ascii.isAlphabetic(ch)) {
            const start = i;
            while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
            const w = s[start..i];
            if (std.ascii.eqlIgnoreCase(w, "am") or std.ascii.eqlIgnoreCase(w, "pm")) {
                pm = (w[0] | 0x20) == 'p';
            } else if (std.ascii.eqlIgnoreCase(w, "gmt") or std.ascii.eqlIgnoreCase(w, "utc") or std.ascii.eqlIgnoreCase(w, "z")) {
                if (i < s.len and (s[i] == '+' or s[i] == '-')) {
                    const sign: f64 = if (s[i] == '-') -1 else 1;
                    const v = digitsAt(s, i + 1, 4) orelse return nan;
                    offset = sign * @as(f64, @floatFromInt((v / 100) * 60 + v % 100)) * 60_000;
                    i += 5;
                }
            } else if (w.len >= 3) {
                if (monthName(w)) |mn| {
                    if (mn[1] == w.len or w.len == 3 or std.ascii.eqlIgnoreCase(w, month_names[mn[0]])) month = @floatFromInt(mn[0]);
                } else {
                    var weekday = false;
                    for (day_names) |dn| if (std.ascii.eqlIgnoreCase(w, dn) or std.ascii.eqlIgnoreCase(w, dn[0..3])) {
                        weekday = true;
                    };
                    if (!weekday) return nan;
                }
            } else return nan;
        } else if (std.ascii.isDigit(ch)) {
            const start = i;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            if (i - start > 6) return nan;
            const v: f64 = @floatFromInt(std.fmt.parseInt(u32, s[start..i], 10) catch return nan);
            if (i < s.len and s[i] == ':') {
                h = v;
                const mm = digitsAt(s, i + 1, 2) orelse return nan;
                m = @floatFromInt(mm);
                i += 3;
                if (i < s.len and s[i] == ':') {
                    sec = @floatFromInt(digitsAt(s, i + 1, 2) orelse return nan);
                    i += 3;
                }
            } else if (i < s.len and s[i] == '/') {
                // M/D/Y
                if (nnums != 0) return nan;
                nums[0] = v;
                nnums = 1;
                i += 1;
                while (nnums < 3) {
                    const st = i;
                    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
                    if (i == st or i - st > 6) return nan;
                    nums[nnums] = @floatFromInt(std.fmt.parseInt(u32, s[st..i], 10) catch return nan);
                    nnums += 1;
                    if (i < s.len and s[i] == '/') {
                        i += 1;
                    } else break;
                }
                if (nnums != 3) return nan;
                month = nums[0] - 1;
                day = nums[1];
                year = nums[2];
            } else if (day == null and month != null and v <= 31) {
                day = v;
            } else if (year == null) {
                year = v;
            } else if (day == null) {
                day = v;
            } else return nan;
        } else if (ch == ' ' or ch == ',' or ch == '-' or ch == '.' or ch == '(' or ch == ')') {
            i += 1;
        } else if (ch == '+') {
            const v = digitsAt(s, i + 1, 4) orelse return nan;
            offset = @as(f64, @floatFromInt((v / 100) * 60 + v % 100)) * 60_000;
            i += 5;
        } else return nan;
    }
    const y = year orelse return nan;
    const mo = month orelse return nan;
    const d = day orelse return nan;
    if (pm) |p| {
        if (p and h < 12) h += 12;
        if (!p and h == 12) h = 0;
    }
    const yy = if (y < 50) 2000 + y else if (y < 100) 1900 + y else y;
    return timeClip(makeDate(makeDay(yy, mo, d), makeTime(h, m, sec, 0)) - offset);
}

const DateStyle = enum { full, date, time, iso, utc, locale_date, locale_time, locale };

fn dateString(a: Allocator, t: f64, style: DateStyle) ![]const u8 {
    if (std.math.isNan(t)) return "Invalid Date";
    const f = dateFields(t);
    const mon = month_names[f.month][0..3];
    const wd = day_names[f.weekday][0..3];
    const y: i64 = f.year;
    const h12 = if (f.hour % 12 == 0) 12 else f.hour % 12;
    const ampm = if (f.hour < 12) "AM" else "PM";
    return switch (style) {
        .full => std.fmt.allocPrint(a, "{s} {s} {d:0>2} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT+0000", .{ wd, mon, f.day, y, f.hour, f.minute, f.second }),
        .date => std.fmt.allocPrint(a, "{s} {s} {d:0>2} {d}", .{ wd, mon, f.day, y }),
        .time => std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2} GMT+0000", .{ f.hour, f.minute, f.second }),
        .iso => if (y >= 0 and y <= 9999)
            std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{ @as(u64, @intCast(y)), f.month + 1, f.day, f.hour, f.minute, f.second, f.ms })
        else
            std.fmt.allocPrint(a, "{s}{d:0>6}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{ if (y < 0) "-" else "+", @abs(y), f.month + 1, f.day, f.hour, f.minute, f.second, f.ms }),
        .utc => std.fmt.allocPrint(a, "{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{ wd, f.day, mon, y, f.hour, f.minute, f.second }),
        .locale_date => std.fmt.allocPrint(a, "{d}/{d}/{d}", .{ f.month + 1, f.day, y }),
        .locale_time => std.fmt.allocPrint(a, "{d}:{d:0>2}:{d:0>2} {s}", .{ h12, f.minute, f.second, ampm }),
        .locale => std.fmt.allocPrint(a, "{d}/{d}/{d}, {d}:{d:0>2}:{d:0>2} {s}", .{ f.month + 1, f.day, y, h12, f.minute, f.second, ampm }),
    };
}

fn thisDate(it: *Interp, c: Call) Err!*Object {
    if (c.this == .object and c.this.object.class == .date) return c.this.object;
    return it.throwError(.type_error, "this is not a Date object", .{});
}

const DateField = enum { year, month, day, hour, minute, second, ms, weekday, time, tz };

fn dateGetter(comptime field: DateField) NativeFn {
    return struct {
        fn f(it: *Interp, c: Call) Err!Value {
            const t = (try thisDate(it, c)).prim.number;
            if (std.math.isNan(t)) return Value.num(t);
            if (field == .time) return Value.num(t);
            if (field == .tz) return Value.num(0);
            const x = dateFields(t);
            return Value.num(switch (field) {
                .year => @floatFromInt(x.year),
                .month => @floatFromInt(x.month),
                .day => @floatFromInt(x.day),
                .hour => @floatFromInt(x.hour),
                .minute => @floatFromInt(x.minute),
                .second => @floatFromInt(x.second),
                .ms => @floatFromInt(x.ms),
                .weekday => @floatFromInt(x.weekday),
                else => unreachable,
            });
        }
    }.f;
}

/// setFullYear, setMonth ...: the arguments replace fields from `first`
/// on (at most `max` of them).
fn dateSetter(comptime first: usize, comptime max: usize) NativeFn {
    return struct {
        fn f(it: *Interp, c: Call) Err!Value {
            const o = try thisDate(it, c);
            var t = o.prim.number;
            if (std.math.isNan(t)) {
                if (first != 0) return Value.num(t);
                t = 0;
            }
            const x = dateFields(t);
            var v = [_]f64{
                @floatFromInt(x.year),   @floatFromInt(x.month),  @floatFromInt(x.day), @floatFromInt(x.hour),
                @floatFromInt(x.minute), @floatFromInt(x.second), @floatFromInt(x.ms),
            };
            const n = @max(1, @min(c.args.len, max));
            for (0..n) |i| v[first + i] = try it.toNumber(c.arg(i));
            const r = timeClip(makeDate(makeDay(v[0], v[1], v[2]), makeTime(v[3], v[4], v[5], v[6])));
            o.prim = Value.num(r);
            return Value.num(r);
        }
    }.f;
}

fn dateSetTime(it: *Interp, c: Call) Err!Value {
    const o = try thisDate(it, c);
    const t = timeClip(try it.toNumber(c.arg(0)));
    o.prim = Value.num(t);
    return Value.num(t);
}

fn dateFormatter(comptime style: DateStyle) NativeFn {
    return struct {
        fn f(it: *Interp, c: Call) Err!Value {
            const t = (try thisDate(it, c)).prim.number;
            if (style == .iso and std.math.isNan(t)) return it.throwError(.range_error, "invalid time value", .{});
            return Value.str(try dateString(it.a, t, style));
        }
    }.f;
}

const date_proto = [_]Native{
    ctorRef("Date"),
    .{ .name = "getTime", .f = dateGetter(.time) },
    .{ .name = "valueOf", .f = dateGetter(.time) },
    .{ .name = "getFullYear", .f = dateGetter(.year) },
    .{ .name = "getUTCFullYear", .f = dateGetter(.year) },
    .{ .name = "getMonth", .f = dateGetter(.month) },
    .{ .name = "getUTCMonth", .f = dateGetter(.month) },
    .{ .name = "getDate", .f = dateGetter(.day) },
    .{ .name = "getUTCDate", .f = dateGetter(.day) },
    .{ .name = "getDay", .f = dateGetter(.weekday) },
    .{ .name = "getUTCDay", .f = dateGetter(.weekday) },
    .{ .name = "getHours", .f = dateGetter(.hour) },
    .{ .name = "getUTCHours", .f = dateGetter(.hour) },
    .{ .name = "getMinutes", .f = dateGetter(.minute) },
    .{ .name = "getUTCMinutes", .f = dateGetter(.minute) },
    .{ .name = "getSeconds", .f = dateGetter(.second) },
    .{ .name = "getUTCSeconds", .f = dateGetter(.second) },
    .{ .name = "getMilliseconds", .f = dateGetter(.ms) },
    .{ .name = "getUTCMilliseconds", .f = dateGetter(.ms) },
    .{ .name = "getTimezoneOffset", .f = dateGetter(.tz) },
    .{ .name = "setTime", .f = dateSetTime, .len = 1 },
    .{ .name = "setFullYear", .f = dateSetter(0, 3), .len = 3 },
    .{ .name = "setUTCFullYear", .f = dateSetter(0, 3), .len = 3 },
    .{ .name = "setMonth", .f = dateSetter(1, 2), .len = 2 },
    .{ .name = "setUTCMonth", .f = dateSetter(1, 2), .len = 2 },
    .{ .name = "setDate", .f = dateSetter(2, 1), .len = 1 },
    .{ .name = "setUTCDate", .f = dateSetter(2, 1), .len = 1 },
    .{ .name = "setHours", .f = dateSetter(3, 4), .len = 4 },
    .{ .name = "setUTCHours", .f = dateSetter(3, 4), .len = 4 },
    .{ .name = "setMinutes", .f = dateSetter(4, 3), .len = 3 },
    .{ .name = "setUTCMinutes", .f = dateSetter(4, 3), .len = 3 },
    .{ .name = "setSeconds", .f = dateSetter(5, 2), .len = 2 },
    .{ .name = "setUTCSeconds", .f = dateSetter(5, 2), .len = 2 },
    .{ .name = "setMilliseconds", .f = dateSetter(6, 1), .len = 1 },
    .{ .name = "setUTCMilliseconds", .f = dateSetter(6, 1), .len = 1 },
    .{ .name = "toString", .f = dateFormatter(.full) },
    .{ .name = "toDateString", .f = dateFormatter(.date) },
    .{ .name = "toTimeString", .f = dateFormatter(.time) },
    .{ .name = "toISOString", .f = dateFormatter(.iso) },
    .{ .name = "toJSON", .f = dateFormatter(.iso) },
    .{ .name = "toUTCString", .f = dateFormatter(.utc) },
    .{ .name = "toGMTString", .f = dateFormatter(.utc) },
    .{ .name = "toLocaleString", .f = dateFormatter(.locale) },
    .{ .name = "toLocaleDateString", .f = dateFormatter(.locale_date) },
    .{ .name = "toLocaleTimeString", .f = dateFormatter(.locale_time) },
};

// RegExp

const regexp_proto = [_]Native{
    ctorRef("RegExp"),
    .{ .name = "exec", .f = reExec, .len = 1 },
    .{ .name = "test", .f = reTest, .len = 1 },
    .{ .name = "toString", .f = reToString },
};

fn ctorRegExp(it: *Interp, c: Call) Err!Value {
    const p = c.arg(0);
    if (isRegExp(p)) {
        if (c.arg(1) == .undefined) {
            if (!c.construct) return p;
            const re = p.object.re.?;
            return .{ .object = try it.newRegExp(re.source, re.flags) };
        }
        return .{ .object = try it.newRegExp(p.object.re.?.source, try it.toString(c.arg(1))) };
    }
    const src = if (p == .undefined) "(?:)" else try it.toString(p);
    const flags = if (c.arg(1) == .undefined) "" else try it.toString(c.arg(1));
    return .{ .object = try it.newRegExp(src, flags) };
}

fn thisRegExp(it: *Interp, c: Call) Err!*Object {
    if (isRegExp(c.this)) return c.this.object;
    return it.throwError(.type_error, "this is not a RegExp object", .{});
}

fn reExec(it: *Interp, c: Call) Err!Value {
    const ro = try thisRegExp(it, c);
    return regexpExecOn(it, ro, try it.toString(c.arg(0)));
}

fn reTest(it: *Interp, c: Call) Err!Value {
    const ro = try thisRegExp(it, c);
    return Value.boolean_(try regexpExecOn(it, ro, try it.toString(c.arg(0))) != .null);
}

fn reToString(it: *Interp, c: Call) Err!Value {
    const ro = try thisRegExp(it, c);
    return Value.str(try std.fmt.allocPrint(it.a, "/{s}/{s}", .{ ro.re.?.source, ro.re.?.flags }));
}

/// The byte offset of UTF-16 index `units` in `s`.
fn byteOffset(s: []const u8, units: usize) usize {
    if (isAscii(s)) return @min(units, s.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len and n < units) {
        const cp = nextCp(s, &i);
        n += if (cp >= 0x10000) 2 else 1;
    }
    return i;
}

fn regexpExecOn(it: *Interp, ro: *Object, s: []const u8) Err!Value {
    const re = ro.re.?;
    var start: usize = 0;
    if (re.global) {
        const li = try it.toInteger(try it.get(ro, "lastIndex"));
        if (li < 0 or li > @as(f64, @floatFromInt(utf16Len(s)))) {
            try it.put(ro, "lastIndex", Value.num(0));
            return .null;
        }
        start = byteOffset(s, @intFromFloat(li));
    }
    const m = (try re.matchFrom(it, s, start)) orelse {
        if (re.global) try it.put(ro, "lastIndex", Value.num(0));
        return .null;
    };
    if (re.global) try it.put(ro, "lastIndex", Value.num(@floatFromInt(utf16Len(s[0..@intCast(m.caps[1])]))));
    const out = try it.newArray(&.{});
    for (0..re.ngroups) |g| {
        const a = m.caps[2 * g];
        const b = m.caps[2 * g + 1];
        try out.items.append(it.a, if (a < 0 or b < 0) .undefined else Value.str(s[@intCast(a)..@intCast(b)]));
    }
    try out.addProp(it.a, "index", Value.num(@floatFromInt(utf16Len(s[0..@intCast(m.caps[0])]))), true);
    try out.addProp(it.a, "input", Value.str(s), true);
    return .{ .object = out };
}

/// Longest regular expression source compiled.
const max_regex = 1 << 14;
/// Largest compiled program.
const max_program = 1 << 16;

const Regex = struct {
    source: []const u8,
    flags: []const u8,
    global: bool = false,
    ignore_case: bool = false,
    multiline: bool = false,
    prog: []const Inst,
    ngroups: usize,
    nregs: usize,
    /// Starts with `^` (and is not multiline): only matches at the start.
    anchored: bool,

    const Match = struct { caps: []isize };

    /// The first match at or after byte offset `start`.
    fn matchFrom(re: *const Regex, it: *Interp, s: []const u8, start: usize) Err!?Match {
        var m = try Matcher.init(re, it, s);
        var p = start;
        while (p <= s.len) {
            if (try m.at(p)) return .{ .caps = m.caps };
            if (re.anchored) break;
            p = nextBoundary(s, p);
        }
        return null;
    }

    /// A match starting exactly at `pos`.
    fn matchHere(re: *const Regex, it: *Interp, s: []const u8, pos: usize) Err!?Match {
        var m = try Matcher.init(re, it, s);
        if (try m.at(pos)) return .{ .caps = m.caps };
        return null;
    }

    fn eqChar(re: *const Regex, pat: u21, cp: u21) bool {
        if (pat == cp) return true;
        return re.ignore_case and caseMap(pat, true) == caseMap(cp, true);
    }

    fn inClass(re: *const Regex, cls: *const CharClass, cp: u21) bool {
        var r = classHas(cls, cp);
        if (!r and re.ignore_case) r = classHas(cls, caseMap(cp, true)) or classHas(cls, caseMap(cp, false));
        return r != cls.neg;
    }
};

const Inst = union(enum) {
    char: u21,
    any,
    class: *const CharClass,
    /// Try the first, then the second.
    split: [2]u32,
    jmp: u32,
    save: u32,
    bol,
    eol,
    wordb,
    nwordb,
    backref: u32,
    /// A lookahead: its program runs from the next instruction up to a
    /// `match`; `end` is where matching goes on.
    look: struct { neg: bool, end: u32 },
    /// Loops: remember the position, and fail an iteration that matched
    /// nothing (so `(a*)*` ends).
    mark: u32,
    check: u32,
    match,
};

const CharClass = struct {
    neg: bool,
    items: []const ClassItem,
};

const ClassItem = union(enum) {
    range: [2]u21,
    digit: bool,
    word: bool,
    space: bool,
};

fn isWordCp(cp: u21) bool {
    return cp < 128 and (std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_');
}

fn isLineTerm(cp: u21) bool {
    return cp == '\n' or cp == '\r' or cp == 0x2028 or cp == 0x2029;
}

fn classHas(cls: *const CharClass, cp: u21) bool {
    for (cls.items) |item| switch (item) {
        .range => |r| if (cp >= r[0] and cp <= r[1]) return true,
        .digit => |neg| if ((cp >= '0' and cp <= '9') != neg) return true,
        .word => |neg| if (isWordCp(cp) != neg) return true,
        .space => |neg| if (isJsSpace(cp) != neg) return true,
    };
    return false;
}

const Matcher = struct {
    re: *const Regex,
    it: *Interp,
    s: []const u8,
    caps: []isize,
    regs: []isize,
    stack: std.ArrayList(Frame) = .empty,
    count: u32 = 0,

    const Frame = union(enum) {
        branch: struct { pc: u32, sp: usize },
        cap: struct { i: u32, old: isize },
        reg: struct { i: u32, old: isize },
    };

    fn init(re: *const Regex, it: *Interp, s: []const u8) Err!Matcher {
        return .{
            .re = re,
            .it = it,
            .s = s,
            .caps = try it.a.alloc(isize, 2 * re.ngroups),
            .regs = try it.a.alloc(isize, @max(re.nregs, 1)),
        };
    }

    fn at(m: *Matcher, pos: usize) Err!bool {
        @memset(m.caps, -1);
        @memset(m.regs, -1);
        m.stack.clearRetainingCapacity();
        const end = (try m.run(0, pos)) orelse return false;
        m.caps[0] = @intCast(pos);
        m.caps[1] = @intCast(end);
        return true;
    }

    fn prevCp(m: *const Matcher, sp: usize) ?u21 {
        if (sp == 0) return null;
        var i = sp - 1;
        while (i > 0 and (m.s[i] & 0xC0) == 0x80 and sp - i < 4) i -= 1;
        var j = i;
        const cp = nextCp(m.s, &j);
        return if (j == sp) cp else m.s[sp - 1];
    }

    fn run(m: *Matcher, pc0: u32, sp0: usize) Err!?usize {
        try m.it.budget.checkStack();
        const a = m.it.a;
        const s = m.s;
        const base = m.stack.items.len;
        var pc = pc0;
        var sp = sp0;
        while (true) {
            m.count +%= 1;
            if (m.count & 31 == 0) try m.it.budget.step(1);
            var ok = true;
            switch (m.re.prog[pc]) {
                .char => |ch| {
                    if (sp >= s.len) {
                        ok = false;
                    } else {
                        var j = sp;
                        const cp = nextCp(s, &j);
                        if (m.re.eqChar(ch, cp)) {
                            sp = j;
                            pc += 1;
                        } else ok = false;
                    }
                },
                .any => {
                    if (sp >= s.len) {
                        ok = false;
                    } else {
                        var j = sp;
                        const cp = nextCp(s, &j);
                        if (!isLineTerm(cp)) {
                            sp = j;
                            pc += 1;
                        } else ok = false;
                    }
                },
                .class => |cls| {
                    if (sp >= s.len) {
                        ok = false;
                    } else {
                        var j = sp;
                        const cp = nextCp(s, &j);
                        if (m.re.inClass(cls, cp)) {
                            sp = j;
                            pc += 1;
                        } else ok = false;
                    }
                },
                .split => |br| {
                    try m.stack.append(a, .{ .branch = .{ .pc = br[1], .sp = sp } });
                    pc = br[0];
                },
                .jmp => |t| pc = t,
                .save => |i| {
                    try m.stack.append(a, .{ .cap = .{ .i = i, .old = m.caps[i] } });
                    m.caps[i] = @intCast(sp);
                    pc += 1;
                },
                .bol => {
                    if (sp == 0 or (m.re.multiline and isLineTerm(m.prevCp(sp).?))) {
                        pc += 1;
                    } else ok = false;
                },
                .eol => {
                    var j = sp;
                    if (sp == s.len or (m.re.multiline and isLineTerm(nextCp(s, &j)))) {
                        pc += 1;
                    } else ok = false;
                },
                .wordb, .nwordb => {
                    const before = if (m.prevCp(sp)) |cp| isWordCp(cp) else false;
                    var j = sp;
                    const after = sp < s.len and isWordCp(nextCp(s, &j));
                    if ((before != after) == (m.re.prog[pc] == .wordb)) {
                        pc += 1;
                    } else ok = false;
                },
                .backref => |g| {
                    const x = if (2 * g + 1 < m.caps.len) m.caps[2 * g] else -1;
                    const y = if (2 * g + 1 < m.caps.len) m.caps[2 * g + 1] else -1;
                    if (x < 0 or y < 0 or y < x) {
                        pc += 1;
                    } else {
                        const sub = s[@intCast(x)..@intCast(y)];
                        if (sp + sub.len <= s.len and (std.mem.eql(u8, s[sp .. sp + sub.len], sub) or
                            (m.re.ignore_case and std.ascii.eqlIgnoreCase(s[sp .. sp + sub.len], sub))))
                        {
                            sp += sub.len;
                            pc += 1;
                        } else ok = false;
                    }
                },
                .look => |l| {
                    const saved = try a.dupe(isize, m.caps);
                    const r = try m.run(pc + 1, sp);
                    if (l.neg) {
                        @memcpy(m.caps, saved);
                        if (r == null) {
                            pc = l.end;
                        } else ok = false;
                    } else if (r != null) {
                        pc = l.end;
                    } else ok = false;
                },
                .mark => |i| {
                    try m.stack.append(a, .{ .reg = .{ .i = i, .old = m.regs[i] } });
                    m.regs[i] = @intCast(sp);
                    pc += 1;
                },
                .check => |i| {
                    if (m.regs[i] == @as(isize, @intCast(sp))) {
                        ok = false;
                    } else pc += 1;
                },
                .match => {
                    m.stack.shrinkRetainingCapacity(base);
                    return sp;
                },
            }
            if (ok) continue;
            // Backtrack.
            while (true) {
                if (m.stack.items.len == base) return null;
                switch (m.stack.pop().?) {
                    .cap => |c| m.caps[c.i] = c.old,
                    .reg => |r| m.regs[r.i] = r.old,
                    .branch => |b| {
                        pc = b.pc;
                        sp = b.sp;
                        break;
                    },
                }
            }
        }
    }
};

const RNode = union(enum) {
    empty,
    char: u21,
    any,
    class: *const CharClass,
    cat: []const *RNode,
    alt: []const *RNode,
    group: struct { idx: ?u32, x: *RNode },
    rep: struct { x: *RNode, min: u32, max: ?u32, greedy: bool },
    bol,
    eol,
    wordb,
    nwordb,
    backref: u32,
    look: struct { neg: bool, x: *RNode },
};

const RegexError = error{ BadRegex, OutOfMemory };

const RParser = struct {
    a: Allocator,
    src: []const u8,
    i: usize = 0,
    ngroups: u32 = 1,
    depth: u32 = 0,
    msg: []const u8 = "",

    fn fail(p: *RParser, msg: []const u8) RegexError {
        p.msg = msg;
        return error.BadRegex;
    }

    fn node(p: *RParser, n: RNode) !*RNode {
        const x = try p.a.create(RNode);
        x.* = n;
        return x;
    }

    fn alt(p: *RParser) RegexError!*RNode {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 100) return p.fail("nested too deeply");
        var alts: std.ArrayList(*RNode) = .empty;
        try alts.append(p.a, try p.seq());
        while (p.i < p.src.len and p.src[p.i] == '|') {
            p.i += 1;
            try alts.append(p.a, try p.seq());
        }
        if (alts.items.len == 1) return alts.items[0];
        return p.node(.{ .alt = alts.items });
    }

    fn seq(p: *RParser) RegexError!*RNode {
        var items: std.ArrayList(*RNode) = .empty;
        while (p.i < p.src.len and p.src[p.i] != '|' and p.src[p.i] != ')') {
            var item = try p.atom();
            // Quantifiers.
            if (p.i < p.src.len) {
                var min: u32 = 0;
                var max: ?u32 = null;
                var quant = true;
                switch (p.src[p.i]) {
                    '*' => p.i += 1,
                    '+' => {
                        p.i += 1;
                        min = 1;
                    },
                    '?' => {
                        p.i += 1;
                        max = 1;
                    },
                    '{' => {
                        if (p.braces()) |b| {
                            min = b[0];
                            max = b[1];
                        } else quant = false;
                    },
                    else => quant = false,
                }
                if (quant) {
                    switch (item.*) {
                        .bol, .eol, .wordb, .nwordb, .look => return p.fail("nothing to repeat"),
                        else => {},
                    }
                    if (max != null and max.? < min) return p.fail("numbers out of order in {} quantifier");
                    var greedy = true;
                    if (p.i < p.src.len and p.src[p.i] == '?') {
                        greedy = false;
                        p.i += 1;
                    }
                    item = try p.node(.{ .rep = .{ .x = item, .min = min, .max = max, .greedy = greedy } });
                }
            }
            try items.append(p.a, item);
        }
        if (items.items.len == 0) return p.node(.empty);
        if (items.items.len == 1) return items.items[0];
        return p.node(.{ .cat = items.items });
    }

    /// `{n}`, `{n,}`, `{n,m}` at p.i (else null, and `{` is literal).
    fn braces(p: *RParser) ?struct { u32, ?u32 } {
        var j = p.i + 1;
        const n1 = num(p.src, &j) orelse return null;
        var max: ?u32 = n1;
        if (j < p.src.len and p.src[j] == ',') {
            j += 1;
            max = num(p.src, &j);
            if (max == null and (j >= p.src.len or p.src[j] != '}')) return null;
        }
        if (j >= p.src.len or p.src[j] != '}') return null;
        p.i = j + 1;
        return .{ n1, max };
    }

    fn num(s: []const u8, j: *usize) ?u32 {
        const start = j.*;
        var v: u32 = 0;
        while (j.* < s.len and std.ascii.isDigit(s[j.*])) : (j.* += 1) v = @min(v * 10 + (s[j.*] - '0'), 100_000);
        return if (j.* == start) null else v;
    }

    fn atom(p: *RParser) RegexError!*RNode {
        const ch = p.src[p.i];
        switch (ch) {
            '^' => {
                p.i += 1;
                return p.node(.bol);
            },
            '$' => {
                p.i += 1;
                return p.node(.eol);
            },
            '.' => {
                p.i += 1;
                return p.node(.any);
            },
            '*', '+', '?' => return p.fail("nothing to repeat"),
            '(' => {
                p.i += 1;
                var idx: ?u32 = null;
                var look: ?bool = null;
                if (std.mem.startsWith(u8, p.src[p.i..], "?:")) {
                    p.i += 2;
                } else if (std.mem.startsWith(u8, p.src[p.i..], "?=")) {
                    p.i += 2;
                    look = false;
                } else if (std.mem.startsWith(u8, p.src[p.i..], "?!")) {
                    p.i += 2;
                    look = true;
                } else if (p.i < p.src.len and p.src[p.i] == '?') {
                    return p.fail("group type not supported");
                } else {
                    idx = p.ngroups;
                    p.ngroups += 1;
                    if (p.ngroups > 1000) return p.fail("too many groups");
                }
                const inner = try p.alt();
                if (p.i >= p.src.len or p.src[p.i] != ')') return p.fail("unterminated group");
                p.i += 1;
                if (look) |neg| return p.node(.{ .look = .{ .neg = neg, .x = inner } });
                return p.node(.{ .group = .{ .idx = idx, .x = inner } });
            },
            '[' => return p.node(.{ .class = try p.class() }),
            '\\' => {
                p.i += 1;
                if (p.i >= p.src.len) return p.fail("\\ at end of pattern");
                const e = p.src[p.i];
                switch (e) {
                    'b' => {
                        p.i += 1;
                        return p.node(.wordb);
                    },
                    'B' => {
                        p.i += 1;
                        return p.node(.nwordb);
                    },
                    '1'...'9' => {
                        var j = p.i;
                        const n = num(p.src, &j).?;
                        p.i = j;
                        return p.node(.{ .backref = n });
                    },
                    'd', 'D', 'w', 'W', 's', 'S' => {
                        p.i += 1;
                        const items = try p.a.alloc(ClassItem, 1);
                        items[0] = shorthand(e);
                        const cls = try p.a.create(CharClass);
                        cls.* = .{ .neg = false, .items = items };
                        return p.node(.{ .class = cls });
                    },
                    else => return p.node(.{ .char = try p.escape() }),
                }
            },
            else => {
                var j = p.i;
                const cp = nextCp(p.src, &j);
                p.i = j;
                return p.node(.{ .char = cp });
            },
        }
    }

    fn shorthand(e: u8) ClassItem {
        return switch (e) {
            'd' => .{ .digit = false },
            'D' => .{ .digit = true },
            'w' => .{ .word = false },
            'W' => .{ .word = true },
            's' => .{ .space = false },
            else => .{ .space = true },
        };
    }

    /// A character escape after `\` (p.i at the letter).
    fn escape(p: *RParser) RegexError!u21 {
        const e = p.src[p.i];
        p.i += 1;
        switch (e) {
            'n' => return '\n',
            'r' => return '\r',
            't' => return '\t',
            'v' => return 0x0b,
            'f' => return 0x0c,
            '0' => return 0,
            'c' => {
                if (p.i < p.src.len and std.ascii.isAlphabetic(p.src[p.i])) {
                    p.i += 1;
                    return p.src[p.i - 1] % 32;
                }
                return '\\';
            },
            'x' => {
                if (p.i + 2 <= p.src.len) if (std.fmt.parseInt(u8, p.src[p.i .. p.i + 2], 16)) |v| {
                    p.i += 2;
                    return v;
                } else |_| {};
                return 'x';
            },
            'u' => {
                if (p.i + 4 <= p.src.len) if (std.fmt.parseInt(u16, p.src[p.i .. p.i + 4], 16)) |v| {
                    p.i += 4;
                    return v;
                } else |_| {};
                return 'u';
            },
            else => {
                p.i -= 1;
                var j = p.i;
                const cp = nextCp(p.src, &j);
                p.i = j;
                return cp;
            },
        }
    }

    fn class(p: *RParser) RegexError!*const CharClass {
        p.i += 1; // [
        var neg = false;
        if (p.i < p.src.len and p.src[p.i] == '^') {
            neg = true;
            p.i += 1;
        }
        var items: std.ArrayList(ClassItem) = .empty;
        while (true) {
            if (p.i >= p.src.len) return p.fail("unterminated character class");
            if (p.src[p.i] == ']') {
                p.i += 1;
                break;
            }
            const lo = try p.classAtom();
            const lo_cp = switch (lo) {
                .range => |r| r[0],
                else => {
                    try items.append(p.a, lo);
                    continue;
                },
            };
            if (p.i + 1 < p.src.len and p.src[p.i] == '-' and p.src[p.i + 1] != ']') {
                p.i += 1;
                const hi = try p.classAtom();
                switch (hi) {
                    .range => |r| {
                        if (r[0] < lo_cp) return p.fail("range out of order in character class");
                        try items.append(p.a, .{ .range = .{ lo_cp, r[0] } });
                    },
                    else => {
                        try items.append(p.a, lo);
                        try items.append(p.a, .{ .range = .{ '-', '-' } });
                        try items.append(p.a, hi);
                    },
                }
            } else try items.append(p.a, lo);
        }
        const cls = try p.a.create(CharClass);
        cls.* = .{ .neg = neg, .items = items.items };
        return cls;
    }

    fn classAtom(p: *RParser) RegexError!ClassItem {
        if (p.src[p.i] == '\\') {
            p.i += 1;
            if (p.i >= p.src.len) return p.fail("\\ at end of pattern");
            const e = p.src[p.i];
            switch (e) {
                'd', 'D', 'w', 'W', 's', 'S' => {
                    p.i += 1;
                    return shorthand(e);
                },
                'b' => {
                    p.i += 1;
                    return .{ .range = .{ 8, 8 } };
                },
                else => {
                    const cp = try p.escape();
                    return .{ .range = .{ cp, cp } };
                },
            }
        }
        var j = p.i;
        const cp = nextCp(p.src, &j);
        p.i = j;
        return .{ .range = .{ cp, cp } };
    }
};

const RCompiler = struct {
    a: Allocator,
    prog: std.ArrayList(Inst) = .empty,
    nregs: u32 = 0,

    fn emit(c: *RCompiler, inst: Inst) RegexError!u32 {
        if (c.prog.items.len >= max_program) return error.BadRegex;
        try c.prog.append(c.a, inst);
        return @intCast(c.prog.items.len - 1);
    }

    fn pc(c: *const RCompiler) u32 {
        return @intCast(c.prog.items.len);
    }

    fn compile(c: *RCompiler, n: *const RNode) RegexError!void {
        switch (n.*) {
            .empty => {},
            .char => |ch| _ = try c.emit(.{ .char = ch }),
            .any => _ = try c.emit(.any),
            .class => |cls| _ = try c.emit(.{ .class = cls }),
            .bol => _ = try c.emit(.bol),
            .eol => _ = try c.emit(.eol),
            .wordb => _ = try c.emit(.wordb),
            .nwordb => _ = try c.emit(.nwordb),
            .backref => |g| _ = try c.emit(.{ .backref = g }),
            .cat => |items| for (items) |x| try c.compile(x),
            .alt => |alts| {
                var jumps: std.ArrayList(u32) = .empty;
                for (alts, 0..) |x, i| {
                    if (i + 1 < alts.len) {
                        const sp = try c.emit(.{ .split = .{ 0, 0 } });
                        try c.compile(x);
                        try jumps.append(c.a, try c.emit(.{ .jmp = 0 }));
                        c.prog.items[sp].split = .{ sp + 1, c.pc() };
                    } else try c.compile(x);
                }
                for (jumps.items) |j| c.prog.items[j].jmp = c.pc();
            },
            .group => |g| {
                if (g.idx) |i| _ = try c.emit(.{ .save = 2 * i });
                try c.compile(g.x);
                if (g.idx) |i| _ = try c.emit(.{ .save = 2 * i + 1 });
            },
            .look => |l| {
                const at = try c.emit(.{ .look = .{ .neg = l.neg, .end = 0 } });
                try c.compile(l.x);
                _ = try c.emit(.match);
                c.prog.items[at].look.end = c.pc();
            },
            .rep => |r| {
                if (r.min > 1000 or (r.max != null and r.max.? > 1000)) return error.BadRegex;
                for (0..r.min) |_| try c.compile(r.x);
                if (r.max) |max| {
                    var splits: std.ArrayList(u32) = .empty;
                    for (r.min..max) |_| {
                        try splits.append(c.a, try c.emit(.{ .split = .{ 0, 0 } }));
                        try c.compile(r.x);
                    }
                    const end = c.pc();
                    for (splits.items) |sp| c.prog.items[sp].split = if (r.greedy) .{ sp + 1, end } else .{ end, sp + 1 };
                } else {
                    const reg = c.nregs;
                    c.nregs += 1;
                    const loop = try c.emit(.{ .split = .{ 0, 0 } });
                    _ = try c.emit(.{ .mark = reg });
                    try c.compile(r.x);
                    _ = try c.emit(.{ .check = reg });
                    _ = try c.emit(.{ .jmp = loop });
                    const end = c.pc();
                    c.prog.items[loop].split = if (r.greedy) .{ loop + 1, end } else .{ end, loop + 1 };
                }
            },
        }
    }
};

/// Compile a regular expression; null (and `msg`) when it is invalid.
fn compileRegex(a: Allocator, source: []const u8, flags: []const u8, msg: *[]const u8) !?*Regex {
    var re: Regex = .{ .source = source, .flags = flags, .prog = &.{}, .ngroups = 1, .nregs = 0, .anchored = false };
    for (flags, 0..) |f, i| {
        if (std.mem.indexOfScalar(u8, flags[0..i], f) != null) {
            msg.* = "duplicate flag";
            return null;
        }
        switch (f) {
            'g' => re.global = true,
            'i' => re.ignore_case = true,
            'm' => re.multiline = true,
            else => {
                msg.* = "flag not supported";
                return null;
            },
        }
    }
    if (source.len > max_regex) {
        msg.* = "pattern too long";
        return null;
    }
    var p: RParser = .{ .a = a, .src = source };
    const root = p.alt() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadRegex => {
            msg.* = p.msg;
            return null;
        },
    };
    if (p.i < source.len) {
        msg.* = "unmatched )";
        return null;
    }
    var c: RCompiler = .{ .a = a };
    c.compile(root) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadRegex => {
            msg.* = "pattern too large";
            return null;
        },
    };
    _ = c.emit(.match) catch {
        msg.* = "pattern too large";
        return null;
    };
    re.prog = c.prog.items;
    re.ngroups = p.ngroups;
    re.nregs = c.nregs;
    re.anchored = !re.multiline and re.prog.len > 0 and re.prog[0] == .bol;
    const out = try a.create(Regex);
    out.* = re;
    return out;
}

fn newRegExpImpl(it: *Interp, source: []const u8, flags: []const u8) Err!*Object {
    var msg: []const u8 = "";
    const re = (try compileRegex(it.a, source, flags, &msg)) orelse
        return it.throwError(.syntax_error, "invalid regular expression /{s}/: {s}", .{ source[0..@min(source.len, 60)], msg });
    const o = try it.newObject(.regexp);
    o.class = .regexp;
    o.re = re;
    try o.addProp(it.a, "lastIndex", Value.num(0), false);
    return o;
}

// Running scripts

/// Run a parsed script against `host`. Its value is the value of the
/// last expression statement it ran (as for eval), converted for the
/// host; error.ScriptError (described in `d`) for an uncaught exception.
pub fn run(a: Allocator, script: Script, host: Host, budget: *sandbox.Budget, d: *Diag) Error!HValue {
    const genv = try a.create(Env);
    genv.* = .{ .parent = null };
    const global = try a.create(Object);
    global.* = .{ .natives = &globals };
    var it: Interp = .{ .a = a, .host = host, .budget = budget, .d = d, .global_env = genv, .global = global };
    return it.runTop(script) catch |e| switch (e) {
        error.Throw => {
            d.message = it.describeThrown();
            d.line = it.throw_line;
            return error.ScriptError;
        },
        error.ScriptError => {
            if (d.line == 0) d.line = it.line;
            return error.ScriptError;
        },
        else => |x| {
            d.line = it.line;
            return x;
        },
    };
}

fn runTopImpl(it: *Interp, script: Script) Err!HValue {
    it.global.proto = try it.proto(.object);
    const f = script.top;
    const env = it.global_env;
    for (f.vars) |name| if (env.own(name) == null) try env.vars.append(it.a, .{ .name = name, .value = .undefined });
    for (f.funcs) |g| try it.declare(env, g.name.?, .{ .object = try it.newClosure(g, env) }, .var_);
    it.this_val = if (it.host.this()) |r| .{ .object = try it.wrap(r) } else .{ .object = it.global };
    for (f.body) |s| {
        try it.exec(env, s);
        if (it.flow != .normal) break;
    }
    return it.toHost(it.last);
}

fn describeThrownImpl(it: *Interp) []const u8 {
    const v = it.thrown;
    switch (v) {
        .object => |o| {
            if (o.class == .error_) {
                const name = it.get(o, "name") catch Value.undefined;
                const msg = it.get(o, "message") catch Value.undefined;
                const n = if (name == .string) name.string else "Error";
                const m = if (msg == .string) msg.string else "";
                if (m.len == 0) return n;
                return std.fmt.allocPrint(it.a, "{s}: {s}", .{ n, m }) catch n;
            }
            return "uncaught exception: [object Object]";
        },
        .string => |s| return std.fmt.allocPrint(it.a, "uncaught exception: {s}", .{s}) catch "uncaught exception",
        else => {
            const s = numberOrName(it.a, v) catch "?";
            return std.fmt.allocPrint(it.a, "uncaught exception: {s}", .{s}) catch "uncaught exception";
        },
    }
}

fn numberOrName(a: Allocator, v: Value) ![]const u8 {
    return switch (v) {
        .undefined => "undefined",
        .null => "null",
        .boolean => |b| if (b) "true" else "false",
        .number => |x| numberToString(a, x),
        .string => |s| s,
        .object => "[object Object]",
    };
}

/// Compile and run `src` in one go (tests, and scripts run once).
pub fn eval(a: Allocator, src: []const u8, host: Host, budget: *sandbox.Budget, d: *Diag) Error!HValue {
    const script = parse(a, src, d) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.ScriptError => error.ScriptError,
    };
    return run(a, script, host, budget, d);
}

/// An interpreter whose global scope outlives one script, for hosts that
/// run many scripts against one document: Acrobat runs a document's
/// scripts once, and its field scripts later call the functions and see
/// the variables they defined. Everything comes from the allocator given
/// to `init` for as long as the context is used (there is no garbage
/// collection); the caller starts the budget's run before each `run`.
pub const Context = struct {
    it: Interp,
    /// Tells the contexts apart (a save knows the one it was taken in).
    serial: u64 = 0,
    /// The scripts run in the context, and where their functions are: a
    /// save names them, a restore in another context finds them again.
    scripts: std.ArrayList(Script) = .empty,
    funcs: std.AutoHashMapUnmanaged(*const Func, FuncAt) = .empty,
    /// The first script of each source, in `scripts`.
    sources: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn init(a: Allocator, host: Host, budget: *sandbox.Budget, d: *Diag) error{OutOfMemory}!*Context {
        const genv = try a.create(Env);
        genv.* = .{ .parent = null };
        const global = try a.create(Object);
        global.* = .{ .natives = &globals };
        const ctx = try a.create(Context);
        ctx.* = .{
            .it = .{ .a = a, .host = host, .budget = budget, .d = d, .global_env = genv, .global = global },
            .serial = context_serial.fetchAdd(1, .monotonic) + 1,
        };
        return ctx;
    }

    /// Copy the context's state into `a` (see Saved), within `limits`;
    /// `tmp` for the work, `hosts` to name host objects for another
    /// context.
    pub fn save(ctx: *Context, a: Allocator, tmp: Allocator, limits: Saved.Limits, hosts: ?Hosts) error{OutOfMemory}!Saved {
        return saveContext(ctx, a, tmp, limits, hosts);
    }

    /// Put back the state `save` copied (nothing when it is not complete):
    /// in the context it was taken in, its objects get back what they
    /// held; in another, they are made again. What the scripts made since
    /// and what is not in it (variables, properties, functions defined
    /// since) is gone. `tmp` for the work.
    pub fn restore(ctx: *Context, saved: *const Saved, tmp: Allocator, hosts: ?Hosts) Error!Restore {
        return restoreContext(ctx, saved, tmp, hosts);
    }

    /// Know a script's functions (Context.run does it).
    fn register(ctx: *Context, script: Script) error{OutOfMemory}!void {
        const a = ctx.it.a;
        const n: u32 = @intCast(ctx.scripts.items.len);
        const gop = try ctx.funcs.getOrPut(a, script.top);
        if (gop.found_existing) return;
        errdefer _ = ctx.funcs.remove(script.top);
        gop.value_ptr.* = .{ .script = n, .ord = std.math.maxInt(u32) };
        try ctx.scripts.append(a, script);
        for (script.funcs, 0..) |f, ord| try ctx.funcs.put(a, f, .{ .script = n, .ord = @intCast(ord) });
        const src = try ctx.sources.getOrPut(a, script.source);
        if (!src.found_existing) src.value_ptr.* = n;
    }

    /// Run a parsed script in the context's global scope, `this` from the
    /// host; its value and errors as for `run`.
    pub fn run(ctx: *Context, script: Script) Error!HValue {
        try ctx.register(script);
        const it = &ctx.it;
        it.flow = .normal;
        it.label = null;
        it.ret = .undefined;
        it.thrown = .undefined;
        it.last = .undefined;
        it.calls = 0;
        it.line = 0;
        const d = it.d;
        return it.runTop(script) catch |e| switch (e) {
            error.Throw => {
                d.message = it.describeThrown();
                d.line = it.throw_line;
                return error.ScriptError;
            },
            error.ScriptError => {
                if (d.line == 0) d.line = it.line;
                return error.ScriptError;
            },
            else => |x| {
                d.line = it.line;
                return x;
            },
        };
    }
};

// Saving and restoring a context's state

/// Numbers the contexts made (Context.serial): a save knows the context it
/// was taken in.
var context_serial: std.atomic.Value(u64) = .init(0);

/// Where a function is: its script (in Context.scripts) and its place
/// among the script's functions (Script.funcs; the top level is maxInt).
const FuncAt = struct { script: u32, ord: u32 };

/// How a host names its objects in another context of its own: the host
/// objects a save meets are kept as references to them, not copied.
pub const Hosts = struct {
    ctx: *anyopaque,
    /// A name for host object `r` that holds in another context of the
    /// host (null: none).
    key: *const fn (ctx: *anyopaque, a: Allocator, r: Ref) error{OutOfMemory}!?[]const u8,
    /// The host object a name stands for in the context restored to
    /// (null: gone).
    ref: *const fn (ctx: *anyopaque, key: []const u8) error{OutOfMemory}!?Ref,
    /// A script's source as the host keeps it for as long as the saves
    /// (null: copied), such as a library of its own.
    lasting: ?*const fn (ctx: *anyopaque, text: []const u8) ?[]const u8 = null,
};

const proto_count = @backingInt(Proto.uri_error) + 1;

/// A context's state, copied out of it (`Context.save`): the graph of what
/// its scripts reach from the global scope (the global variables, the
/// global object, the built-in prototypes, and all they hold): objects and
/// arrays, objects made by constructors with their prototype links,
/// functions with the scopes they close over, dates, regular expressions,
/// errors, boxed values and bound functions, with their aliases and
/// cycles. Host objects are kept as references, not copied.
/// `Context.restore` puts it back: in place in the context it was taken in
/// (objects keep their identity), and as new objects in another context
/// (one made again), where functions are found again in their scripts'
/// source. A save is whole or nothing: past `Limits`, `complete` is false
/// and `over` says which limit; nothing of the graph is kept.
pub const Saved = struct {
    /// The context it was taken in (Context.serial).
    serial: u64 = 0,
    complete: bool = false,
    over: ?Over = null,
    /// The global object first, the prototypes where `protos` says.
    objects: []const SObject = &.{},
    /// The global scope first.
    envs: []const SEnv = &.{},
    hosts: []const SHost = &.{},
    /// The source of the scripts the functions come from.
    sources: []const Source = &.{},
    protos: [proto_count]u32 = @splat(0),

    pub const Over = enum { values, bytes };
    /// Most values (objects, scopes, properties, elements and variables)
    /// and bytes (of text: strings, names, and the source of the scripts
    /// whose functions are kept) a save copies.
    pub const Limits = struct { values: usize = 1 << 16, bytes: usize = 4 << 20 };

    pub const Source = struct {
        text: []const u8,
        /// The host's own (Hosts.lasting), not copied.
        lasting: bool = false,
    };

    /// A copy in `a` (`tmp` for the work); the texts saved once are copied
    /// once.
    pub fn dupe(s: *const Saved, a: Allocator, tmp: Allocator) error{OutOfMemory}!Saved {
        var c: Copier = .{ .a = a, .tmp = tmp };
        var out = s.*;
        const objects = try a.alloc(SObject, s.objects.len);
        for (s.objects, objects) |so, *o| {
            o.* = so;
            o.proto = try c.slot(so.proto);
            const props = try a.alloc(SProp, so.props.len);
            for (so.props, props) |p, *q| q.* = .{ .key = try c.text(p.key), .value = try c.slot(p.value), .enumerable = p.enumerable };
            o.props = props;
            o.items = try c.slots(so.items);
            o.prim = try c.slot(so.prim);
            if (so.fun) |f| o.fun = switch (f) {
                .script => f,
                .native => |n| .{ .native = .{ .f = n.f, .len = n.len, .name = try c.text(n.name), .data = try c.slot(n.data) } },
                .bound => |b| .{ .bound = .{ .target = b.target, .this = try c.slot(b.this), .args = try c.slots(b.args) } },
                .host => |h| .{ .host = .{ .obj = h.obj, .name = try c.text(h.name) } },
            };
            o.refs = try a.dupe(u32, so.refs);
            if (so.re) |re| o.re = .{ .live = re.live, .source = try c.text(re.source), .flags = try c.text(re.flags) };
        }
        out.objects = objects;
        const envs = try a.alloc(SEnv, s.envs.len);
        for (s.envs, envs) |se, *e| {
            e.* = se;
            const vars = try a.alloc(SBinding, se.vars.len);
            for (se.vars, vars) |b, *v| v.* = .{ .name = try c.text(b.name), .value = try c.slot(b.value), .kind = b.kind };
            e.vars = vars;
        }
        out.envs = envs;
        const hosts = try a.alloc(SHost, s.hosts.len);
        for (s.hosts, hosts) |h, *x| x.* = .{ .ref = h.ref, .key = if (h.key) |k| try c.text(k) else null };
        out.hosts = hosts;
        const sources = try a.alloc(Source, s.sources.len);
        for (s.sources, sources) |src, *x| x.* = if (src.lasting) src else .{ .text = try c.text(src.text) };
        out.sources = sources;
        return out;
    }

    /// The same state (saved from the same context): what a restore of
    /// either makes is the same.
    pub fn eql(a: *const Saved, b: *const Saved) bool {
        if (a.serial != b.serial or a.complete != b.complete or a.over != b.over) return false;
        if (!std.mem.eql(u32, &a.protos, &b.protos)) return false;
        if (a.objects.len != b.objects.len or a.envs.len != b.envs.len or a.hosts.len != b.hosts.len or a.sources.len != b.sources.len) return false;
        for (a.hosts, b.hosts) |x, y| if (!x.ref.eql(y.ref)) return false;
        for (a.sources, b.sources) |x, y| if (!std.mem.eql(u8, x.text, y.text)) return false;
        for (a.envs, b.envs) |x, y| {
            if (x.parent != y.parent or x.vars.len != y.vars.len) return false;
            for (x.vars, y.vars) |p, q| if (p.kind != q.kind or !std.mem.eql(u8, p.name, q.name) or !p.value.eql(q.value)) return false;
        }
        for (a.objects, b.objects) |x, y| if (!x.eql(&y)) return false;
        return true;
    }
};

/// A value in a Saved.
const Slot = union(enum) {
    undefined,
    null,
    boolean: bool,
    number: f64,
    string: []const u8,
    /// In Saved.objects.
    object: u32,
    /// The object of a host object, in Saved.hosts.
    host: u32,

    fn eql(x: Slot, y: Slot) bool {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        return switch (x) {
            .undefined, .null => true,
            .boolean => |b| b == y.boolean,
            .number => |n| sameNumber(n, y.number),
            .string => |t| std.mem.eql(u8, t, y.string),
            .object => |k| k == y.object,
            .host => |k| k == y.host,
        };
    }
};

fn sameNumber(x: f64, y: f64) bool {
    return @as(u64, @bitCast(x)) == @as(u64, @bitCast(y)) or (std.math.isNan(x) and std.math.isNan(y));
}

const SProp = struct { key: []const u8, value: Slot, enumerable: bool };
const SBinding = struct { name: []const u8, value: Slot, kind: DeclKind };
const SHost = struct { ref: Ref, key: ?[]const u8 };
const SRegex = struct { live: *Regex, source: []const u8, flags: []const u8 };

const SFun = union(enum) {
    /// `source` and `ord` find `f` in another context (null: its script
    /// is not known there).
    script: struct { f: *const Func, source: ?u32, ord: u32, env: u32 },
    native: struct { f: NativeFn, len: u8, name: []const u8, data: Slot },
    bound: struct { target: u32, this: Slot, args: []const Slot },
    host: struct { obj: u32, name: []const u8 },

    fn eql(x: SFun, y: SFun) bool {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        return switch (x) {
            .script => |s| s.f == y.script.f and s.env == y.script.env,
            .native => |n| n.f == y.native.f and n.len == y.native.len and std.mem.eql(u8, n.name, y.native.name) and n.data.eql(y.native.data),
            .bound => |b| b.target == y.bound.target and b.this.eql(y.bound.this) and slotsEql(b.args, y.bound.args),
            .host => |h| h.obj == y.host.obj and std.mem.eql(u8, h.name, y.host.name),
        };
    }
};

fn slotsEql(x: []const Slot, y: []const Slot) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!p.eql(q)) return false;
    return true;
}

const SObject = struct {
    /// The object in the context saved.
    live: *Object,
    class: Class = .object,
    proto: Slot = .null,
    props: []const SProp = &.{},
    natives: []const Native = &.{},
    items: []const Slot = &.{},
    prim: Slot = .undefined,
    fun: ?SFun = null,
    /// A list of host objects: in Saved.hosts.
    refs: []const u32 = &.{},
    re: ?SRegex = null,

    fn eql(x: *const SObject, y: *const SObject) bool {
        if (x.class != y.class or !x.proto.eql(y.proto) or x.natives.ptr != y.natives.ptr or x.natives.len != y.natives.len) return false;
        if (x.props.len != y.props.len or !slotsEql(x.items, y.items) or !x.prim.eql(y.prim)) return false;
        for (x.props, y.props) |p, q| if (p.enumerable != q.enumerable or !std.mem.eql(u8, p.key, q.key) or !p.value.eql(q.value)) return false;
        if ((x.fun == null) != (y.fun == null) or (x.fun != null and !x.fun.?.eql(y.fun.?))) return false;
        if (!std.mem.eql(u32, x.refs, y.refs)) return false;
        if ((x.re == null) != (y.re == null) or (x.re != null and x.re.?.live != y.re.?.live)) return false;
        return true;
    }
};

const SEnv = struct { live: *Env, parent: ?u32 = null, vars: []const SBinding = &.{} };

/// Saved.dupe: texts copied once each.
const Copier = struct {
    a: Allocator,
    tmp: Allocator,
    texts: std.AutoHashMapUnmanaged(struct { usize, usize }, []const u8) = .empty,

    fn text(c: *Copier, t: []const u8) error{OutOfMemory}![]const u8 {
        if (t.len == 0) return "";
        const gop = try c.texts.getOrPut(c.tmp, .{ @intFromPtr(t.ptr), t.len });
        if (!gop.found_existing) gop.value_ptr.* = c.a.dupe(u8, t) catch |e| {
            _ = c.texts.remove(.{ @intFromPtr(t.ptr), t.len });
            return e;
        };
        return gop.value_ptr.*;
    }

    fn slot(c: *Copier, s: Slot) error{OutOfMemory}!Slot {
        return if (s == .string) .{ .string = try c.text(s.string) } else s;
    }

    fn slots(c: *Copier, ss: []const Slot) error{OutOfMemory}![]const Slot {
        const out = try c.a.alloc(Slot, ss.len);
        for (ss, out) |s, *o| o.* = try c.slot(s);
        return out;
    }
};

const Saver = struct {
    ctx: *Context,
    /// The copy; `tmp` for the work.
    a: Allocator,
    tmp: Allocator,
    hosts: ?Hosts,
    values: usize,
    bytes: usize,
    over: ?Saved.Over = null,
    objects: std.ArrayList(SObject) = .empty,
    envs: std.ArrayList(SEnv) = .empty,
    host_list: std.ArrayList(SHost) = .empty,
    sources: std.ArrayList(Saved.Source) = .empty,
    object_ids: std.AutoHashMapUnmanaged(*Object, u32) = .empty,
    env_ids: std.AutoHashMapUnmanaged(*Env, u32) = .empty,
    host_ids: std.AutoHashMapUnmanaged(struct { usize, u8 }, u32) = .empty,
    source_ids: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    texts: std.AutoHashMapUnmanaged(struct { usize, usize }, []const u8) = .empty,

    const Fail = error{ OutOfMemory, Over };

    fn charge(sv: *Saver, n: usize) Fail!void {
        if (n > sv.values) {
            sv.over = .values;
            return error.Over;
        }
        sv.values -= n;
    }

    /// A copy of a text (one for each text of the context).
    fn text(sv: *Saver, t: []const u8) Fail![]const u8 {
        if (t.len == 0) return "";
        const gop = try sv.texts.getOrPut(sv.tmp, .{ @intFromPtr(t.ptr), t.len });
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = sv.texts.remove(.{ @intFromPtr(t.ptr), t.len });
        if (t.len > sv.bytes) {
            sv.over = .bytes;
            return error.Over;
        }
        sv.bytes -= t.len;
        gop.value_ptr.* = try sv.a.dupe(u8, t);
        return gop.value_ptr.*;
    }

    fn slot(sv: *Saver, v: Value) Fail!Slot {
        return switch (v) {
            .undefined => .undefined,
            .null => .null,
            .boolean => |b| .{ .boolean = b },
            .number => |x| .{ .number = x },
            .string => |t| .{ .string = try sv.text(t) },
            .object => |o| try sv.objectSlot(o),
        };
    }

    fn objectSlot(sv: *Saver, o: *Object) Fail!Slot {
        if (o.class == .host) if (o.ref) |r| return .{ .host = try sv.host(r) };
        return .{ .object = try sv.object(o) };
    }

    fn object(sv: *Saver, o: *Object) Fail!u32 {
        const gop = try sv.object_ids.getOrPut(sv.tmp, o);
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = sv.object_ids.remove(o);
        try sv.charge(1);
        const k: u32 = @intCast(sv.objects.items.len);
        try sv.objects.append(sv.tmp, .{ .live = o });
        gop.value_ptr.* = k;
        return k;
    }

    fn env(sv: *Saver, e: *Env) Fail!u32 {
        const gop = try sv.env_ids.getOrPut(sv.tmp, e);
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = sv.env_ids.remove(e);
        try sv.charge(1);
        const k: u32 = @intCast(sv.envs.items.len);
        try sv.envs.append(sv.tmp, .{ .live = e });
        gop.value_ptr.* = k;
        return k;
    }

    fn host(sv: *Saver, r: Ref) Fail!u32 {
        const gop = try sv.host_ids.getOrPut(sv.tmp, .{ @intFromPtr(r.ptr), r.kind });
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = sv.host_ids.remove(.{ @intFromPtr(r.ptr), r.kind });
        try sv.charge(1);
        const key = if (sv.hosts) |h| try h.key(h.ctx, sv.tmp, r) else null;
        const k: u32 = @intCast(sv.host_list.items.len);
        try sv.host_list.append(sv.tmp, .{ .ref = r, .key = if (key) |t| try sv.text(t) else null });
        gop.value_ptr.* = k;
        return k;
    }

    fn source(sv: *Saver, script: u32) Fail!u32 {
        const gop = try sv.source_ids.getOrPut(sv.tmp, script);
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = sv.source_ids.remove(script);
        const k: u32 = @intCast(sv.sources.items.len);
        const src = sv.ctx.scripts.items[script].source;
        const lasting = if (sv.hosts) |h| (if (h.lasting) |f| f(h.ctx, src) else null) else null;
        try sv.sources.append(sv.tmp, if (lasting) |t| .{ .text = t, .lasting = true } else .{ .text = try sv.text(src) });
        gop.value_ptr.* = k;
        return k;
    }

    fn slots(sv: *Saver, vs: []const Value) Fail![]const Slot {
        try sv.charge(vs.len);
        const out = try sv.a.alloc(Slot, vs.len);
        for (vs, out) |v, *s| s.* = try sv.slot(v);
        return out;
    }

    /// The object `k` is: what it holds (which numbers what it reaches).
    fn fill(sv: *Saver, k: usize) Fail!void {
        const o = sv.objects.items[k].live;
        var so: SObject = .{ .live = o, .class = o.class, .natives = o.natives };
        so.proto = if (o.proto) |p| try sv.objectSlot(p) else .null;
        try sv.charge(o.props.items.len);
        const props = try sv.a.alloc(SProp, o.props.items.len);
        for (o.props.items, props) |p, *sp| sp.* = .{ .key = try sv.text(p.key), .value = try sv.slot(p.value), .enumerable = p.enumerable };
        so.props = props;
        so.items = try sv.slots(o.items.items);
        so.prim = try sv.slot(o.prim);
        if (o.fun) |f| so.fun = switch (f) {
            .script => |s| blk: {
                const at = sv.ctx.funcs.get(s.f);
                break :blk .{ .script = .{
                    .f = s.f,
                    .source = if (at) |x| try sv.source(x.script) else null,
                    .ord = if (at) |x| x.ord else 0,
                    .env = try sv.env(s.env),
                } };
            },
            .native => |n| .{ .native = .{ .f = n.f, .len = n.len, .name = try sv.text(n.name), .data = try sv.slot(n.data) } },
            .bound => |b| .{ .bound = .{ .target = try sv.object(b.target), .this = try sv.slot(b.this), .args = try sv.slots(b.args) } },
            .host => |h| .{ .host = .{ .obj = try sv.host(h.obj), .name = try sv.text(h.name) } },
        };
        if (o.class == .list) {
            try sv.charge(o.refs.len);
            const refs = try sv.a.alloc(u32, o.refs.len);
            for (o.refs, refs) |r, *x| x.* = try sv.host(r);
            so.refs = refs;
        }
        if (o.re) |re| so.re = .{ .live = re, .source = try sv.text(re.source), .flags = try sv.text(re.flags) };
        sv.objects.items[k] = so;
    }

    fn fillEnv(sv: *Saver, k: usize) Fail!void {
        const e = sv.envs.items[k].live;
        var se: SEnv = .{ .live = e };
        se.parent = if (e.parent) |p| try sv.env(p) else null;
        try sv.charge(e.vars.items.len);
        const vars = try sv.a.alloc(SBinding, e.vars.items.len);
        for (e.vars.items, vars) |b, *sb| sb.* = .{ .name = try sv.text(b.name), .value = try sv.slot(b.value), .kind = b.kind };
        se.vars = vars;
        sv.envs.items[k] = se;
    }

    fn run(sv: *Saver) Fail!Saved {
        const it = &sv.ctx.it;
        var out: Saved = .{ .serial = sv.ctx.serial, .complete = true };
        _ = try sv.object(it.global);
        _ = try sv.env(it.global_env);
        for (&out.protos, 0..) |*p, k| p.* = try sv.object(it.proto(@fromBackingInt(@intCast(k))) catch return error.OutOfMemory);
        var next_object: usize = 0;
        var next_env: usize = 0;
        while (next_object < sv.objects.items.len or next_env < sv.envs.items.len) {
            while (next_object < sv.objects.items.len) : (next_object += 1) try sv.fill(next_object);
            while (next_env < sv.envs.items.len) : (next_env += 1) try sv.fillEnv(next_env);
        }
        out.objects = try sv.a.dupe(SObject, sv.objects.items);
        out.envs = try sv.a.dupe(SEnv, sv.envs.items);
        out.hosts = try sv.a.dupe(SHost, sv.host_list.items);
        out.sources = try sv.a.dupe(Saved.Source, sv.sources.items);
        return out;
    }
};

pub fn saveContext(ctx: *Context, a: Allocator, tmp: Allocator, limits: Saved.Limits, hosts: ?Hosts) error{OutOfMemory}!Saved {
    var sv: Saver = .{ .ctx = ctx, .a = a, .tmp = tmp, .hosts = hosts, .values = limits.values, .bytes = limits.bytes };
    return sv.run() catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Over => .{ .serial = ctx.serial, .complete = false, .over = sv.over },
    };
}

/// What a restore could not put back: host objects the host no longer has,
/// and functions whose script is not known (they throw when called).
pub const Restore = struct { hosts_gone: usize = 0, functions_gone: usize = 0 };

const Restorer = struct {
    ctx: *Context,
    it: *Interp,
    saved: *const Saved,
    tmp: Allocator,
    /// In the context saved: the objects are put back in place.
    same: bool,
    objects: []*Object,
    envs: []*Env,
    refs: []?Ref,
    scripts: []?Script,
    out: Restore = .{},

    /// A value of the copy, in the context; `was` is the value there now
    /// (its text is kept when it is the same).
    fn value(r: *Restorer, s: Slot, was: ?Value) Err!Value {
        return switch (s) {
            .undefined => .undefined,
            .null => .null,
            .boolean => |b| .{ .boolean = b },
            .number => |x| .{ .number = x },
            .string => |t| blk: {
                if (was) |w| if (w == .string and std.mem.eql(u8, w.string, t)) break :blk w;
                break :blk .{ .string = try r.it.a.dupe(u8, t) };
            },
            .object => |k| .{ .object = r.objects[k] },
            .host => |k| if (r.refs[k]) |ref| .{ .object = try r.it.wrap(ref) } else blk: {
                r.out.hosts_gone += 1;
                break :blk .undefined;
            },
        };
    }

    /// `v` is what `s` stands for (in the context saved).
    fn holds(r: *Restorer, v: Value, s: Slot) bool {
        return switch (s) {
            .undefined => v == .undefined,
            .null => v == .null,
            .boolean => |b| v == .boolean and v.boolean == b,
            .number => |x| v == .number and sameNumber(v.number, x),
            .string => |t| v == .string and std.mem.eql(u8, v.string, t),
            .object => |k| v == .object and v.object == r.objects[k],
            .host => |k| v == .object and v.object.class == .host and v.object.ref != null and r.refs[k] != null and v.object.ref.?.eql(r.refs[k].?),
        };
    }

    fn holdsAll(r: *Restorer, vs: []const Value, ss: []const Slot) bool {
        if (vs.len != ss.len) return false;
        for (vs, ss) |v, s| if (!r.holds(v, s)) return false;
        return true;
    }

    fn protoOf(r: *Restorer, s: Slot) Err!?*Object {
        const v = try r.value(s, null);
        return if (v == .object) v.object else null;
    }

    /// Object `o` is as `so` says (nothing to put back).
    fn unchanged(r: *Restorer, o: *Object, so: *const SObject) bool {
        if (o.class != so.class or o.natives.ptr != so.natives.ptr or o.natives.len != so.natives.len) return false;
        if (o.proto) |p| {
            if (!r.holds(.{ .object = p }, so.proto)) return false;
        } else if (so.proto != .null) return false;
        if (o.props.items.len != so.props.len) return false;
        for (o.props.items, so.props) |p, sp| if (p.enumerable != sp.enumerable or !std.mem.eql(u8, p.key, sp.key) or !r.holds(p.value, sp.value)) return false;
        if (!r.holdsAll(o.items.items, so.items) or !r.holds(o.prim, so.prim)) return false;
        if (o.re != (if (so.re) |x| x.live else null)) return false;
        if (o.class == .list) {
            if (o.refs.len != so.refs.len) return false;
            for (o.refs, so.refs) |x, k| if (r.refs[k] == null or !x.eql(r.refs[k].?)) return false;
        }
        const f = o.fun orelse return so.fun == null;
        const sf = so.fun orelse return false;
        if (!std.mem.eql(u8, @tagName(std.meta.activeTag(f)), @tagName(std.meta.activeTag(sf)))) return false;
        return switch (f) {
            .script => |s| s.f == sf.script.f and s.env == r.envs[sf.script.env],
            .native => |n| n.f == sf.native.f and n.len == sf.native.len and std.mem.eql(u8, n.name, sf.native.name) and r.holds(n.data, sf.native.data),
            .bound => |b| b.target == r.objects[sf.bound.target] and r.holds(b.this, sf.bound.this) and r.holdsAll(b.args, sf.bound.args),
            .host => |h| r.refs[sf.host.obj] != null and h.obj.eql(r.refs[sf.host.obj].?) and std.mem.eql(u8, h.name, sf.host.name),
        };
    }

    fn putObject(r: *Restorer, k: usize) Err!void {
        const so = &r.saved.objects[k];
        const o = r.objects[k];
        if (r.same and r.unchanged(o, so)) return;
        const a = r.it.a;
        const old_props = try r.tmp.dupe(Prop, o.props.items);
        var old_index: std.StringHashMapUnmanaged(u32) = .empty;
        if (old_props.len > 8) for (old_props, 0..) |p, i| try old_index.put(r.tmp, p.key, @intCast(i));
        o.class = so.class;
        o.proto = try r.protoOf(so.proto);
        o.natives = so.natives;
        o.props.clearRetainingCapacity();
        o.index.clearRetainingCapacity();
        try o.props.ensureTotalCapacity(a, so.props.len);
        for (so.props) |sp| {
            var was: ?Prop = null;
            if (old_props.len > 8) {
                if (old_index.get(sp.key)) |i| was = old_props[i];
            } else for (old_props) |p| if (std.mem.eql(u8, p.key, sp.key)) {
                was = p;
                break;
            };
            const key = if (was) |w| w.key else try a.dupe(u8, sp.key);
            try o.addProp(a, key, try r.value(sp.value, if (was) |w| w.value else null), sp.enumerable);
        }
        const old_items = try r.tmp.dupe(Value, o.items.items);
        o.items.clearRetainingCapacity();
        try o.items.ensureTotalCapacity(a, so.items.len);
        for (so.items, 0..) |s, i| o.items.appendAssumeCapacity(try r.value(s, if (i < old_items.len) old_items[i] else null));
        o.prim = try r.value(so.prim, o.prim);
        o.ref = null;
        o.refs = &.{};
        if (so.class == .list) {
            const refs = try a.alloc(Ref, so.refs.len);
            var n: usize = 0;
            for (so.refs) |h| if (r.refs[h]) |ref| {
                refs[n] = ref;
                n += 1;
            } else {
                r.out.hosts_gone += 1;
            };
            o.refs = refs[0..n];
        }
        o.re = null;
        if (so.re) |sr| o.re = if (r.same) sr.live else blk: {
            var msg: []const u8 = "";
            break :blk (try compileRegex(a, try a.dupe(u8, sr.source), try a.dupe(u8, sr.flags), &msg)) orelse return error.OutOfMemory;
        };
        o.fun = if (so.fun) |sf| switch (sf) {
            .script => |s| blk: {
                const f = if (r.same) s.f else (try r.func(s.source, s.ord)) orelse {
                    r.out.functions_gone += 1;
                    break :blk Fun{ .native = .{ .f = goneFn, .name = "gone" } };
                };
                break :blk Fun{ .script = .{ .f = f, .env = r.envs[s.env] } };
            },
            .native => |n| Fun{ .native = .{ .f = n.f, .len = n.len, .name = if (r.same) n.name else try a.dupe(u8, n.name), .data = try r.value(n.data, null) } },
            .bound => |b| blk: {
                const args = try a.alloc(Value, b.args.len);
                for (b.args, args) |s, *v| v.* = try r.value(s, null);
                break :blk Fun{ .bound = .{ .target = r.objects[b.target], .this = try r.value(b.this, null), .args = args } };
            },
            .host => |h| if (r.refs[h.obj]) |ref| Fun{ .host = .{ .obj = ref, .name = try a.dupe(u8, h.name) } } else blk: {
                r.out.functions_gone += 1;
                break :blk Fun{ .native = .{ .f = goneFn, .name = "gone" } };
            },
        } else null;
    }

    fn putEnv(r: *Restorer, k: usize) Err!void {
        const se = &r.saved.envs[k];
        const e = r.envs[k];
        const parent = if (se.parent) |p| r.envs[p] else null;
        if (r.same and e.parent == parent and e.vars.items.len == se.vars.len) same: {
            for (e.vars.items, se.vars) |b, sb| if (b.kind != sb.kind or !std.mem.eql(u8, b.name, sb.name) or !r.holds(b.value, sb.value)) break :same;
            return;
        }
        const a = r.it.a;
        const old = try r.tmp.dupe(Binding, e.vars.items);
        var old_index: std.StringHashMapUnmanaged(u32) = .empty;
        if (old.len > 8) for (old, 0..) |b, i| try old_index.put(r.tmp, b.name, @intCast(i));
        e.parent = parent;
        e.vars.clearRetainingCapacity();
        try e.vars.ensureTotalCapacity(a, se.vars.len);
        for (se.vars) |sb| {
            var was: ?Binding = null;
            if (old.len > 8) {
                if (old_index.get(sb.name)) |i| was = old[i];
            } else for (old) |b| if (std.mem.eql(u8, b.name, sb.name)) {
                was = b;
                break;
            };
            const name = if (was) |w| w.name else try a.dupe(u8, sb.name);
            e.vars.appendAssumeCapacity(.{ .name = name, .value = try r.value(sb.value, if (was) |w| w.value else null), .kind = sb.kind });
        }
    }

    /// The function `ord` of the script of source `src`, in this context
    /// (the script is compiled when it is not there yet).
    fn func(r: *Restorer, src: ?u32, ord: u32) Err!?*const Func {
        const i = src orelse return null;
        const script = r.scripts[i] orelse blk: {
            const text = r.saved.sources[i].text;
            const s = if (r.ctx.sources.get(text)) |at| r.ctx.scripts.items[at] else s: {
                var d: Diag = .{};
                const parsed = parse(r.it.a, try r.it.a.dupe(u8, text), &d) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ScriptError => return null,
                };
                try r.ctx.register(parsed);
                break :s parsed;
            };
            r.scripts[i] = s;
            break :blk s;
        };
        return if (ord < script.funcs.len) script.funcs[ord] else null;
    }

    fn run(r: *Restorer) Err!void {
        const it = r.it;
        const saved = r.saved;
        for (saved.objects, r.objects, 0..) |so, *o, k| o.* = if (r.same) so.live else if (k == 0) it.global else undefined;
        if (!r.same) {
            var is_proto: std.DynamicBitSetUnmanaged = try .initEmpty(r.tmp, saved.objects.len);
            for (saved.protos, 0..) |k, p| {
                r.objects[k] = try it.proto(@fromBackingInt(@intCast(p)));
                is_proto.set(k);
            }
            for (r.objects[1..], 1..) |*o, k| if (!is_proto.isSet(k)) {
                const x = try it.a.create(Object);
                x.* = .{};
                o.* = x;
            };
        }
        for (saved.envs, r.envs, 0..) |se, *e, k| e.* = if (r.same) se.live else if (k == 0) it.global_env else blk: {
            const x = try it.a.create(Env);
            x.* = .{ .parent = null };
            break :blk x;
        };
        for (0..saved.objects.len) |k| try r.putObject(k);
        for (0..saved.envs.len) |k| try r.putEnv(k);
    }
};

fn goneFn(it: *Interp, _: Call) Err!Value {
    return it.throwError(.reference_error, "this function was lost: its script is no longer known", .{});
}

pub fn restoreContext(ctx: *Context, saved: *const Saved, tmp: Allocator, hosts: ?Hosts) Error!Restore {
    if (!saved.complete or saved.objects.len == 0 or saved.envs.len == 0) return .{};
    const same = saved.serial == ctx.serial;
    const refs = try tmp.alloc(?Ref, saved.hosts.len);
    for (saved.hosts, refs) |h, *x| x.* = if (same) h.ref else if (hosts) |hs| (if (h.key) |key| try hs.ref(hs.ctx, key) else null) else null;
    var r: Restorer = .{
        .ctx = ctx,
        .it = &ctx.it,
        .saved = saved,
        .tmp = tmp,
        .same = same,
        .objects = try tmp.alloc(*Object, saved.objects.len),
        .envs = try tmp.alloc(*Env, saved.envs.len),
        .refs = refs,
        .scripts = try tmp.alloc(?Script, saved.sources.len),
    };
    @memset(r.scripts, null);
    r.run() catch |e| return switch (e) {
        error.Throw => error.ScriptError,
        else => |x| x,
    };
    return r.out;
}

// Tests

const testing = std.testing;

const T = struct {
    arena: std.heap.ArenaAllocator,
    host: sandbox.NullHost = .{},
    budget: sandbox.Budget = .{},
    d: Diag = .{},

    fn init() T {
        return .{ .arena = .init(testing.allocator) };
    }

    fn deinit(t: *T) void {
        t.arena.deinit();
    }

    fn eval(t: *T, src: []const u8) !HValue {
        t.d = .{};
        t.budget.begin();
        return js.eval(t.arena.allocator(), src, t.host.host(), &t.budget, &t.d) catch |e| {
            std.debug.print("{s}: {s} (line {d})\n", .{ src, t.d.message, t.d.line });
            return e;
        };
    }

    fn expectStr(t: *T, want: []const u8, src: []const u8) !void {
        const v = try t.eval(src);
        if (v != .string) {
            std.debug.print("{s}: not a string: {any}\n", .{ src, v });
            return error.TestExpectedEqual;
        }
        testing.expectEqualStrings(want, v.string) catch |e| {
            std.debug.print("{s}\n", .{src});
            return e;
        };
    }

    fn expectNum(t: *T, want: f64, src: []const u8) !void {
        const v = try t.eval(src);
        if (v != .number) {
            std.debug.print("{s}: not a number: {any}\n", .{ src, v });
            return error.TestExpectedEqual;
        }
        if (std.math.isNan(want)) {
            if (!std.math.isNan(v.number)) return error.TestExpectedEqual;
            return;
        }
        testing.expectApproxEqRel(want, v.number, 1e-12) catch |e| {
            std.debug.print("{s}\n", .{src});
            return e;
        };
    }

    fn expectBool(t: *T, want: bool, src: []const u8) !void {
        const v = try t.eval(src);
        if (v != .boolean or v.boolean != want) {
            std.debug.print("{s}: got {any}\n", .{ src, v });
            return error.TestExpectedEqual;
        }
    }

    fn expectError(t: *T, err: anyerror, contains: []const u8, src: []const u8) !void {
        t.d = .{};
        t.budget.begin();
        const r = js.eval(t.arena.allocator(), src, t.host.host(), &t.budget, &t.d);
        if (r) |v| {
            std.debug.print("{s}: expected an error, got {any}\n", .{ src, v });
            return error.TestUnexpectedResult;
        } else |e| {
            testing.expectEqual(err, e) catch |x| {
                std.debug.print("{s}: {s}\n", .{ src, t.d.message });
                return x;
            };
            if (std.mem.indexOf(u8, t.d.message, contains) == null) {
                std.debug.print("{s}: message {s}\n", .{ src, t.d.message });
                return error.TestUnexpectedResult;
            }
        }
    }
};

const js = @This();

test "numbers as text" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("0.1", "String(0.1)");
    try t.expectStr("0.30000000000000004", "String(0.1 + 0.2)");
    try t.expectStr("1e+21", "String(1e21)");
    try t.expectStr("100000000000000000000", "String(1e20)");
    try t.expectStr("1.5e-7", "String(0.00000015)");
    try t.expectStr("0.000001", "String(0.000001)");
    try t.expectStr("-123.456", "String(-123.456)");
    try t.expectStr("NaN", "String(0/0)");
    try t.expectStr("-Infinity", "String(-1/0)");
    try t.expectStr("123456789012345680000", "String(123456789012345678901)");
    try t.expectStr("1.00", "(1.005).toFixed(2)");
    try t.expectStr("1.01", "(1.0051).toFixed(2)");
    try t.expectStr("3", "(2.5).toFixed(0)");
    try t.expectStr("-2.50", "(-2.5).toFixed(2)");
    try t.expectStr("0.000", "(0).toFixed(3)");
    try t.expectStr("1234.5679", "(1234.56789).toFixed(4)");
    try t.expectStr("1.23e+5", "(123456).toPrecision(3)");
    try t.expectStr("0.00123", "(0.00123).toPrecision(3)");
    try t.expectStr("1.2346e+4", "(12345.6789).toExponential(4)");
    try t.expectStr("ff", "(255).toString(16)");
    try t.expectStr("-1010", "(-10).toString(2)");
    try t.expectStr("1,234,567.891", "(1234567.891).toLocaleString()");
}

test "type coercion" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("12", "'1' + 2");
    try t.expectNum(-1, "'1' - 2");
    try t.expectNum(6, "'2' * '3'");
    try t.expectStr("1,23", "[1,2] + 3");
    try t.expectStr("[object Object]", "({}) + ''");
    try t.expectNum(0, "+[]");
    try t.expectNum(0, "+''");
    try t.expectNum(0, "+' \\n '");
    try t.expectNum(255, "+'0xff'");
    try t.expectNum(std.math.nan(f64), "+'12px'");
    try t.expectNum(1, "+true");
    try t.expectNum(std.math.nan(f64), "+undefined");
    try t.expectNum(0, "+null");
    try t.expectBool(true, "null == undefined");
    try t.expectBool(false, "null == 0");
    try t.expectBool(true, "'1' == 1");
    try t.expectBool(true, "true == 1");
    try t.expectBool(false, "'1' === 1");
    try t.expectBool(false, "NaN == NaN");
    try t.expectBool(true, "[1] == 1");
    try t.expectBool(true, "'b' > 'a'");
    try t.expectBool(true, "'10' < '9'");
    try t.expectBool(false, "'10' < 9");
    try t.expectBool(false, "undefined < 1 || undefined >= 1");
    try t.expectStr("object", "typeof null");
    try t.expectStr("undefined", "typeof notDeclared");
    try t.expectStr("function", "typeof function(){}");
    try t.expectStr("number", "typeof NaN");
    try t.expectNum(-1, "~0");
    try t.expectNum(4294967295, "-1 >>> 0");
    try t.expectNum(-2147483648, "1 << 31");
    try t.expectNum(1, "5 % 2");
    try t.expectNum(-1, "-5 % 2");
    try t.expectNum(5.5, "5.5 % 6");
    try t.expectStr("b", "0 || 'b'");
    try t.expectNum(0, "0 && 'b'");
    try t.expectStr("yes", "1 > 0 ? 'yes' : 'no'");
    try t.expectNum(3, "parseInt('3.9px')");
    try t.expectNum(255, "parseInt('ff', 16)");
    try t.expectNum(std.math.nan(f64), "parseInt('x')");
    try t.expectNum(3.25, "parseFloat(' 3.25e0abc')");
    try t.expectBool(true, "isNaN('abc')");
}

test "statements and control flow" {
    var t = T.init();
    defer t.deinit();
    try t.expectNum(55, "var s = 0; for (var i = 1; i <= 10; i++) s += i; s");
    try t.expectNum(10, "var n = 0; while (true) { if (++n >= 10) break; } n");
    try t.expectNum(25, "var s = 0; for (var i = 0; i < 10; i++) { if (i % 2 == 0) continue; s += i; } s");
    try t.expectNum(3, "var i = 0; do { i++; } while (i < 3); i");
    try t.expectStr("abc", "var o = {a: 1, b: 2, c: 3}, k = ''; for (var x in o) k += x; k");
    try t.expectStr("two", "switch (2) { case 1: 'one'; break; case 2: 'two'; break; default: 'other'; }");
    try t.expectStr("fall", "var r; switch (1) { case 1: case 2: r = 'fall'; break; default: r = 'no'; } r");
    try t.expectStr("default", "var r; switch (9) { case 1: r = 'one'; break; default: r = 'default'; } r");
    try t.expectNum(4, "var n = 0; outer: for (var i = 0; i < 3; i++) { for (var j = 0; j < 3; j++) { if (j == 2) continue outer; if (i == 2) break outer; n++; } } n");
    try t.expectNum(2, "let x = 1; { let x = 2; } x + 1");
    try t.expectError(error.ScriptError, "constant", "const c = 1; c = 2;");
    try t.expectStr("0,1,2", "var fs = []; for (let i = 0; i < 3; i++) fs.push(function () { return i; }); fs.map(function (f) { return f(); }).join()");
    try t.expectNum(7, "if (false) 1; else if (true) 7; else 3;");
}

test "functions and closures" {
    var t = T.init();
    defer t.deinit();
    try t.expectNum(120, "function f(n) { return n <= 1 ? 1 : n * f(n - 1); } f(5)");
    try t.expectNum(3, "function counter() { var c = 0; return function () { return ++c; }; } var k = counter(); k(); k(); k()");
    try t.expectNum(6, "function sum() { var s = 0; for (var i = 0; i < arguments.length; i++) s += arguments[i]; return s; } sum(1, 2, 3)");
    try t.expectNum(2, "var o = { v: 2, get: function () { return this.v; } }; o.get()");
    try t.expectNum(9, "function P(x) { this.x = x; } P.prototype.sq = function () { return this.x * this.x; }; new P(3).sq()");
    try t.expectBool(true, "function P() {} new P() instanceof P");
    try t.expectNum(5, "function add(a, b) { return a + b; } add.call(null, 2, 3)");
    try t.expectNum(5, "function add(a, b) { return a + b; } add.apply(null, [2, 3])");
    try t.expectNum(12, "function mul(a, b) { return a * b; } var d = mul.bind(null, 3); d(4)");
    try t.expectNum(1, "var f = function g(n) { return n == 0 ? 1 : g(n - 1); }; f(3)");
    try t.expectNum(10, "hoisted(); function hoisted() { return 10; } hoisted()");
    try t.expectStr("undefined", "typeof v; var v = 1; typeof w; var w; typeof w");
}

test "exceptions" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("caught boom", "try { throw 'boom'; } catch (e) { 'caught ' + e; }");
    try t.expectStr("TypeError", "try { null.x; } catch (e) { e.name; }");
    try t.expectStr("ReferenceError: nope is not defined", "try { nope; } catch (e) { String(e); }");
    try t.expectStr("finally", "var r = ''; try { r = 'try'; } finally { r = 'finally'; } r");
    try t.expectNum(2, "function f() { try { return 1; } finally { return 2; } } f()");
    try t.expectStr("in finally", "var log = ''; try { try { throw new Error('x'); } finally { log = 'in finally'; } } catch (e) {} log");
    try t.expectStr("custom", "try { throw new RangeError('custom'); } catch (e) { e instanceof RangeError ? e.message : 'no'; }");
    try t.expectBool(true, "try { throw new TypeError('t'); } catch (e) { e instanceof Error; }");
    try t.expectError(error.ScriptError, "Error: bad", "throw new Error('bad');");
    try t.expectError(error.ScriptError, "uncaught exception: 42", "throw 42;");
    try t.expectError(error.ScriptError, "x is not a function", "var x = 1; x();");
    try t.expectError(error.ScriptError, "eval is not supported", "eval('1 + 1')");
    try t.expectError(error.ScriptError, "Function constructor", "new Function('return 1')");
    try t.expectError(error.ScriptError, "Function constructor", "Function('return 1')()");
    try t.expectError(error.ScriptError, "arrow functions", "var f = (x) => x;");
    try t.expectError(error.ScriptError, "with statement", "with (Math) { PI }");
    try t.expectError(error.ScriptError, "template literals", "var s = `x`;");
    try t.expectError(error.ScriptError, "syntax error", "var = 1;");
    // Errors report their line.
    t.d = .{};
    t.budget.begin();
    _ = js.eval(t.arena.allocator(), "var a = 1;\nvar b = 2;\nnull.boom;", t.host.host(), &t.budget, &t.d) catch {};
    try testing.expectEqual(@as(u32, 3), t.d.line);
}

test "strings" {
    var t = T.init();
    defer t.deinit();
    try t.expectNum(5, "'hello'.length");
    try t.expectStr("ell", "'hello'.substring(1, 4)");
    try t.expectStr("ell", "'hello'.substring(4, 1)");
    try t.expectStr("ell", "'hello'.substr(1, 3)");
    try t.expectStr("lo", "'hello'.slice(-2)");
    try t.expectNum(2, "'hello'.indexOf('l')");
    try t.expectNum(3, "'hello'.lastIndexOf('l')");
    try t.expectNum(-1, "'hello'.indexOf('z')");
    try t.expectStr("HELLO", "'hello'.toUpperCase()");
    try t.expectStr("e", "'hello'.charAt(1)");
    try t.expectNum(104, "'hello'.charCodeAt(0)");
    try t.expectStr("a-b-c", "'a,b,c'.split(',').join('-')");
    try t.expectNum(3, "'abc'.split('').length");
    try t.expectStr("x", "'  x  '.trim()");
    try t.expectStr("hexlo", "'hello'.replace('l', 'x')");
    try t.expectStr("hexxo", "'hello'.replace(/l/g, 'x')");
    try t.expectStr("[l][l]", "'hello'.match(/l/g).map(function (m) { return '[' + m + ']'; }).join('')");
    try t.expectStr("2024/03/05", "'2024-03-05'.replace(/(\\d+)-(\\d+)-(\\d+)/, '$1/$2/$3')");
    try t.expectStr("HeLLo", "'hello'.replace(/[hl]/g, function (m, i) { return i == 0 ? 'H' : m.toUpperCase(); })");
    try t.expectNum(2, "'hello'.search(/l+/)");
    try t.expectNum(4, "'h\\u00e9llo'.indexOf('o')");
    try t.expectNum(2, "'\\ud83d\\ude00'.length");
    try t.expectStr("\u{e9}", "'h\\u00e9llo'.charAt(1)");
    try t.expectStr("A", "String.fromCharCode(65)");
    try t.expectStr("abc", "'a'.concat('b', 'c')");
    try t.expectStr("\u{c9}T\u{c9}", "'\u{e9}t\u{e9}'.toUpperCase()");
}

test "regular expressions" {
    var t = T.init();
    defer t.deinit();
    try t.expectBool(true, "/^\\d{5}(-\\d{4})?$/.test('12345-6789')");
    try t.expectBool(false, "/^\\d{5}(-\\d{4})?$/.test('1234')");
    try t.expectBool(true, "/^[\\w.+-]+@[\\w-]+\\.[\\w.]+$/.test('a.b+c@example.com')");
    try t.expectBool(true, "/HELLO/i.test('say hello')");
    try t.expectStr("b,c", "/a(b)(c)?/.exec('abc').slice(1).join()");
    try t.expectNum(1, "/b/.exec('abc').index");
    try t.expectStr("aaa", "/a+?/.exec('aaa') && /a+/.exec('aaa')[0]");
    try t.expectStr("a", "/a+?/.exec('aaa')[0]");
    try t.expectBool(true, "/^(a|b)*c$/.test('ababc')");
    try t.expectBool(true, "/(\\w)\\1/.test('hello')");
    try t.expectBool(true, "/foo(?=bar)/.test('foobar')");
    try t.expectBool(false, "/foo(?!bar)/.test('foobar')");
    try t.expectBool(true, "/\\bword\\b/.test('a word here')");
    try t.expectBool(true, "/^line2$/m.test('line1\\nline2')");
    try t.expectBool(true, "/^(a*)*$/.test('aaaa')");
    try t.expectStr("1,2,3", "'1 2  3'.split(/\\s+/).join()");
    try t.expectNum(2, "var re = /o/g; re.exec('foo'); re.lastIndex");
    try t.expectError(error.ScriptError, "invalid regular expression", "new RegExp('(')");
    try t.expectBool(true, "new RegExp('^a.c$').test('abc')");
}

test "arrays and objects" {
    var t = T.init();
    defer t.deinit();
    try t.expectNum(3, "[1, 2, 3].length");
    try t.expectNum(4, "var a = [1, 2, 3]; a.push(4)");
    try t.expectStr("1,2,3,4", "var a = [3, 1, 4, 2]; a.sort(); a.join()");
    try t.expectStr("10,9,1", "[1, 10, 9].sort(function (a, b) { return b - a; }).join()");
    try t.expectStr("1,10,9", "[1, 10, 9].sort().join()");
    try t.expectNum(6, "[1, 2, 3].reduce(function (s, x) { return s + x; }, 0)");
    try t.expectStr("2,4", "[1, 2, 3, 4].filter(function (x) { return x % 2 == 0; }).join()");
    try t.expectNum(1, "[1, 2, 3].indexOf(2)");
    try t.expectStr("b,c", "['a', 'b', 'c', 'd'].slice(1, 3).join()");
    try t.expectStr("a,x,d", "var a = ['a', 'b', 'c', 'd']; a.splice(1, 2, 'x'); a.join()");
    try t.expectStr("3,2,1", "[1, 2, 3].reverse().join()");
    try t.expectStr("1,2,3,4", "[1, 2].concat([3], 4).join()");
    try t.expectNum(5, "var a = []; a[4] = 1; a.length");
    try t.expectNum(2, "var a = [1, 2, 3]; a.length = 2; a.length");
    try t.expectBool(true, "Array.isArray([])");
    try t.expectNum(2, "var o = {a: 1}; o.b = 2; Object.keys(o).length");
    try t.expectBool(true, "({a: 1}).hasOwnProperty('a')");
    try t.expectBool(false, "({a: 1}).hasOwnProperty('toString')");
    try t.expectBool(true, "'a' in {a: undefined}");
    try t.expectBool(false, "var o = {a: 1}; delete o.a; 'a' in o");
    try t.expectStr("[object Array]", "Object.prototype.toString.call([])");
    try t.expectNum(1, "var o = Object.create({x: 1}); o.x");
    try t.expectNum(3, "var o = {'my key': 3}; o['my key']");
}

test "Math, Date, util" {
    var t = T.init();
    defer t.deinit();
    try t.expectNum(1, "app.alert({cMsg: 'Check the total'})");
    try testing.expectEqualStrings("Check the total", t.host.last_note);
    try t.expectNum(1, "app.alert('plain')");
    try testing.expectEqualStrings("plain", t.host.last_note);
    try t.expectNum(3, "Math.round(2.5)");
    try t.expectNum(-2, "Math.round(-2.5)");
    try t.expectNum(8, "Math.pow(2, 3)");
    try t.expectNum(5, "Math.max(1, 5, 3)");
    try t.expectNum(std.math.nan(f64), "Math.max(1, NaN)");
    try t.expectNum(3, "Math.floor(3.7)");
    try t.expectBool(true, "var r = Math.random(); r >= 0 && r < 1");
    try t.expectStr("2024-03-05T13:04:05.000Z", "new Date(2024, 2, 5, 13, 4, 5).toISOString()");
    try t.expectNum(1709596800000, "Date.parse('2024-03-05')");
    try t.expectNum(1709596800000, "Date.parse('3/5/2024')");
    try t.expectNum(1709643845000, "Date.parse('March 5, 2024 13:04:05')");
    try t.expectNum(2, "new Date(2024, 2, 5).getDay()");
    try t.expectNum(29, "new Date(2024, 1, 29).getDate()");
    try t.expectNum(1, "new Date(2024, 1, 30).getDate()");
    try t.expectStr("Tue Mar 05 2024 13:04:05 GMT+0000", "String(new Date(2024, 2, 5, 13, 4, 5))");
    try t.expectNum(30, "var d = new Date(2024, 0, 31); d.setDate(d.getDate() + 30); d.getDate() + d.getMonth() * 0 + 29 - d.getDate() + 1");
    try t.expectStr("03/05/2024", "util.printd('mm/dd/yyyy', new Date(2024, 2, 5))");
    try t.expectStr("Tuesday, March 5, 2024 1:04 pm", "util.printd('dddd, mmmm d, yyyy h:MM tt', new Date(2024, 2, 5, 13, 4))");
    try t.expectStr("2024.03.05 13:04:05", "util.printd(1, new Date(2024, 2, 5, 13, 4, 5))");
    try t.expectStr("Mar 5, 2024", "util.printd('MMM D, YYYY', new Date(2024, 2, 5), true)");
    try t.expectNum(1709596800000, "util.scand('mm/dd/yyyy', '03/05/2024').getTime()");
    try t.expectStr("(555) 123-4567", "util.printx('(999) 999-9999', '5551234567')");
    try t.expectStr("AB-12", "util.printx('>AA-99', 'ab12')");
    try t.expectStr("1,234.50", "util.printf('%,0.2f', 1234.5)");
    try t.expectStr("1234.50", "util.printf('%.2f', 1234.5)");
    try t.expectStr("007 x", "util.printf('%03d %s', 7, 'x')");
}

test "budgets stop hostile scripts" {
    var t = T.init();
    defer t.deinit();
    t.budget.limits.steps_per_run = 100_000;
    try t.expectError(error.StepLimit, "", "while (true) {}");
    try t.expectError(error.StepLimit, "", "for (;;) { var x = 1; }");
    try t.expectError(error.StepLimit, "", "/^(a+)+$/.test('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab')");
    t.budget.limits.steps_per_run = 2_000_000;
    try t.expectError(error.TooDeep, "", "function f() { return f(); } f()");
    try t.expectError(error.ScriptError, "too long", "var s = 'x'; while (true) s += s;");
    try t.expectError(error.ScriptError, "array too long", "var a = []; a[1e9] = 1;");
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    try src.appendNTimes(testing.allocator, '(', 1000);
    try t.expectError(error.ScriptError, "nests too deeply", src.items);
}

test "host objects" {
    // A host with one object, `field`, whose rawValue is settable.
    const H = struct {
        raw: f64 = 2,
        d: Diag = .{},
        notes: usize = 0,
        dummy: u8 = 0,

        fn host(self: *@This()) Host {
            return .{ .ctx = self, .vt = &vt };
        }
        fn me(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        const vt: Host.VTable = .{
            .this = struct {
                fn f(ctx: *anyopaque) ?Ref {
                    return .{ .ptr = &me(ctx).dummy };
                }
            }.f,
            .lookup = struct {
                fn f(ctx: *anyopaque, _: Allocator, name: []const u8, _: sandbox.Index) sandbox.Error!?HValue {
                    if (std.mem.eql(u8, name, "field")) return .{ .ref = .{ .ptr = &me(ctx).dummy } };
                    return null;
                }
            }.f,
            .step = struct {
                fn f(_: *anyopaque, _: Allocator, _: Ref, _: sandbox.Step) sandbox.Error![]const Ref {
                    return &.{};
                }
            }.f,
            .get = struct {
                fn f(ctx: *anyopaque, a: Allocator, obj: Ref, name: []const u8) sandbox.Error!?HValue {
                    if (std.mem.eql(u8, name, "rawValue")) return .{ .number = me(ctx).raw };
                    if (std.mem.eql(u8, name, "double")) return .{ .method = .{ .obj = obj, .name = "double" } };
                    if (std.mem.eql(u8, name, "nodes")) {
                        // From the allocator: a slice of a literal holding
                        // `obj` would point into this stack frame.
                        const list = try a.alloc(Ref, 2);
                        @memset(list, obj);
                        return .{ .list = list };
                    }
                    return null;
                }
            }.f,
            .set = struct {
                fn f(ctx: *anyopaque, a: Allocator, _: Ref, name: []const u8, v: HValue) sandbox.Error!bool {
                    _ = a;
                    if (!std.mem.eql(u8, name, "rawValue")) return false;
                    me(ctx).raw = switch (v) {
                        .number => |x| x,
                        else => -1,
                    };
                    return true;
                }
            }.f,
            .value = struct {
                fn f(_: *anyopaque, _: Allocator, _: Ref) sandbox.Error!?HValue {
                    return null;
                }
            }.f,
            .assign = struct {
                fn f(_: *anyopaque, _: Allocator, _: Ref, _: HValue) sandbox.Error!bool {
                    return false;
                }
            }.f,
            .call = struct {
                fn f(ctx: *anyopaque, _: Allocator, _: Ref, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
                    if (!std.mem.eql(u8, name, "double")) return null;
                    if (args.len != 1 or args[0] != .number) {
                        me(ctx).d.message = "double needs a number";
                        return error.ScriptError;
                    }
                    return .{ .number = args[0].number * 2 };
                }
            }.f,
            .now = struct {
                fn f(_: *anyopaque) i64 {
                    return 0;
                }
            }.f,
            .diag = struct {
                fn f(ctx: *anyopaque) *Diag {
                    return &me(ctx).d;
                }
            }.f,
            .note = struct {
                fn f(ctx: *anyopaque, _: []const u8) void {
                    me(ctx).notes += 1;
                }
            }.f,
        };
    };
    var h: H = .{};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var budget: sandbox.Budget = .{};
    var d: Diag = .{};
    budget.begin();
    const v = try js.eval(arena.allocator(), "this.rawValue = field.rawValue * 10; console.println('set'); field.double(this.rawValue) + field.nodes.length", h.host(), &budget, &d);
    try testing.expectEqual(@as(f64, 20), h.raw);
    try testing.expectEqual(@as(f64, 42), v.number);
    try testing.expectEqual(@as(usize, 1), h.notes);
    const same = try js.eval(arena.allocator(), "this === field && field.nodes.item(1) === field", h.host(), &budget, &d);
    try testing.expect(same.boolean);
    // Host errors are exceptions scripts can catch.
    const caught = try js.eval(arena.allocator(), "try { field.double('x'); } catch (e) { e.message; }", h.host(), &budget, &d);
    try testing.expectEqualStrings("double needs a number", caught.string);
    // The value of the script is a host value.
    const r = try js.eval(arena.allocator(), "field", h.host(), &budget, &d);
    try testing.expect(r == .ref);
}

test "context and structured host values" {
    // A host that takes arrays and objects: `echo` hands back what it got.
    const H = struct {
        d: Diag = .{},
        got: usize = 0,

        fn host(self: *@This()) Host {
            return .{ .ctx = self, .vt = &vt };
        }
        fn me(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        const vt: Host.VTable = blk: {
            var t = sandbox.NullHost.vt;
            t.structured = true;
            t.now = struct {
                fn f(_: *anyopaque) i64 {
                    return 0;
                }
            }.f;
            t.note = struct {
                fn f(_: *anyopaque, _: []const u8) void {}
            }.f;
            t.lookup = struct {
                fn f(_: *anyopaque, _: Allocator, name: []const u8, _: sandbox.Index) sandbox.Error!?HValue {
                    const o: *anyopaque = @ptrCast(@constCast(&vt));
                    if (std.mem.eql(u8, name, "echo")) return .{ .method = .{ .obj = .{ .ptr = o }, .name = "echo" } };
                    return null;
                }
            }.f;
            t.call = struct {
                fn f(ctx: *anyopaque, _: Allocator, _: Ref, _: []const u8, args: []const HValue) sandbox.Error!?HValue {
                    me(ctx).got += 1;
                    return if (args.len > 0) args[0] else .undefined;
                }
            }.f;
            t.diag = struct {
                fn f(ctx: *anyopaque) *Diag {
                    return &me(ctx).d;
                }
            }.f;
            break :blk t;
        };
    };
    var h: H = .{};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var budget: sandbox.Budget = .{};
    var d: Diag = .{};
    const ctx = try Context.init(arena.allocator(), h.host(), &budget, &d);
    var pd: Diag = .{};
    budget.begin();
    _ = try ctx.run(try parse(arena.allocator(), "var n = 1; function inc() { return ++n; }", &pd));
    budget.begin();
    const v = try ctx.run(try parse(arena.allocator(), "inc(); inc()", &pd));
    try testing.expectEqual(@as(f64, 3), v.number);
    budget.begin();
    const e = try ctx.run(try parse(arena.allocator(), "var a = [1, ['x', 'y'], {k: 'v'}]; a.push(a); var b = echo(a); " ++
        "b.length + ':' + b[1][1] + ':' + b[2].k + ':' + (b[3][3] === undefined) + ':' + echo({cMsg: 'hi'}).cMsg", &pd));
    try testing.expectEqualStrings("4:y:v:false:hi", e.string);
    // Errors leave the context usable.
    budget.begin();
    try testing.expectError(error.ScriptError, ctx.run(try parse(arena.allocator(), "null.x", &pd)));
    budget.begin();
    const after = try ctx.run(try parse(arena.allocator(), "inc()", &pd));
    try testing.expectEqual(@as(f64, 4), after.number);
}

test "a context's state saved and put back: in place, and in a context made again" {
    var nh: sandbox.NullHost = .{};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp: std.heap.ArenaAllocator = .init(testing.allocator);
    defer tmp.deinit();
    var budget: sandbox.Budget = .{};
    var d: Diag = .{};
    const ctx = try Context.init(a, nh.host(), &budget, &d);
    var pd: Diag = .{};
    budget.begin();
    _ = try ctx.run(try parse(a,
        \\var n = 1, s = 'a', when = new Date(5), lib = {a: [1, 'x'], f: function () { return 2; }}; g = 5;
        \\function inc() { return ++n; }
        \\function Point(x) { this.x = x; }
        \\Point.prototype.norm = function () { return this.x * 2; };
        \\var p = new Point(3);
        \\var counter = (function () { var c = 0; return function () { return ++c; }; })();
        \\counter();
        \\var alias = lib.a; lib.self = lib;
        \\Array.prototype.sum = function () { var t = 0; for (var i = 0; i < this.length; i++) t += this[i]; return t; };
        \\var re = /a+/g, twice = function (x) { return 2 * x; }.bind(null, 21), boxed = new Number(4), err = new TypeError('no');
    , &pd));
    var saved_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer saved_arena.deinit();
    const saved = try ctx.save(saved_arena.allocator(), tmp.allocator(), .{}, null);
    try testing.expect(saved.complete);
    budget.begin();
    _ = try ctx.run(try parse(a,
        \\inc(); s += 'b'; when = 0; lib.a.push(3); lib.k = 1; g = 6; h = 7; var m = 9; p.x = 10;
        \\Point.prototype.norm = function () { return -1; };
        \\function later() { return 'later'; }
        \\counter(); counter();
        \\inc = function () { return 'redefined'; };
        \\delete Array.prototype.sum; Array.prototype.extra = 1;
        \\re.lastIndex = 5; lib.self = null; boxed = 0; err.message = 'yes';
    , &pd));
    var again_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer again_arena.deinit();
    try testing.expect(!saved.eql(&try ctx.save(again_arena.allocator(), tmp.allocator(), .{}, null)));
    const check =
        \\[n, s, when.getTime(), lib.a.length, lib.k, g, typeof h, typeof m, lib.f(), inc(), p.x, p.norm(), p instanceof Point,
        \\ typeof later, counter(), alias === lib.a, lib.self === lib, [1, 2].sum(), typeof [].extra, re.lastIndex, twice(),
        \\ boxed + 1, err instanceof TypeError, err.message].join()
    ;
    const want = "1,a,5,2,,5,undefined,undefined,2,2,3,6,true,undefined,2,true,true,3,undefined,0,42,5,true,no";
    // In place: as it was, the same objects (identity kept).
    const p_before = ctx.it.global_env.own("p").?.value.object;
    _ = try ctx.restore(&saved, tmp.allocator(), null);
    var after_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer after_arena.deinit();
    try testing.expect(saved.eql(&try ctx.save(after_arena.allocator(), tmp.allocator(), .{}, null)));
    try testing.expectEqual(p_before, ctx.it.global_env.own("p").?.value.object);
    budget.begin();
    try testing.expectEqualStrings(want, (try ctx.run(try parse(a, check, &pd))).string);

    // In a context made again: the same state, its functions found in
    // their script's source.
    var arena2: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena2.deinit();
    const a2 = arena2.allocator();
    const ctx2 = try Context.init(a2, nh.host(), &budget, &d);
    budget.begin();
    _ = try ctx2.run(try parse(a2, "var n = 100, unrelated = 1;", &pd));
    const got = try ctx2.restore(&saved, tmp.allocator(), null);
    try testing.expectEqual(@as(usize, 0), got.functions_gone);
    budget.begin();
    try testing.expectEqualStrings("undefined", (try ctx2.run(try parse(a2, "typeof unrelated", &pd))).string);
    budget.begin();
    try testing.expectEqualStrings(want, (try ctx2.run(try parse(a2, check, &pd))).string);
}

test "a context's state is saved within limits, whole or not at all" {
    var nh: sandbox.NullHost = .{};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: sandbox.Budget = .{};
    var d: Diag = .{};
    var pd: Diag = .{};
    const ctx = try Context.init(a, nh.host(), &budget, &d);
    budget.begin();
    _ = try ctx.run(try parse(a, "var big = []; for (var i = 0; i < 200; i++) big.push('item ' + i); var x = 1;", &pd));
    const few = try ctx.save(a, a, .{ .values = 100 }, null);
    try testing.expect(!few.complete);
    try testing.expectEqual(Saved.Over.values, few.over.?);
    const short = try ctx.save(a, a, .{ .bytes = 100 }, null);
    try testing.expectEqual(Saved.Over.bytes, short.over.?);
    // Put back, an incomplete save changes nothing.
    budget.begin();
    _ = try ctx.run(try parse(a, "x = 2;", &pd));
    _ = try ctx.restore(&few, a, null);
    budget.begin();
    try testing.expectEqual(@as(f64, 2), (try ctx.run(try parse(a, "x", &pd))).number);
    try testing.expect((try ctx.save(a, a, .{}, null)).complete);
}
