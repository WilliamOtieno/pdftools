//! FormCalc (XFA 3.3 chapter 25), the default script language of XFA
//! forms: a lexer, a parser to a syntax tree and an evaluator that runs
//! against a sandbox.Host (the form, see xfascript.zig).
//!
//! The language: expression lists separated by blanks, `;` and `//`
//! comments, numbers, strings ("" for a quote, \uXXXX escapes), null,
//! the operators with their precedence (or |, and &, eq == ne <>,
//! lt < le <= gt > ge >=, + -, * /, unary - + not), assignments, `var`,
//! `func ... do ... endfunc` with `return`, `if ... then ... elseif ...
//! else ... endif`, `while ... do ... endwhile`, `for ... = ... upto |
//! downto ... step ... do ... endfor`, `foreach ... in (...) do ...
//! endfor`, `break`, `continue` and `do ... end` blocks. Accessors are SOM
//! expressions: `Name`, `Name[n]`, `[*]`, `[+n]`/`[-n]` (relative), `..`,
//! `.#class`, `.*`, `$`, `$form`, `$data`, `$record`, `$template`,
//! `$event`, `$host`, `$layout`, `!name` and method calls.
//!
//! Null semantics follow the specification: arithmetic on two nulls is
//! null and otherwise treats null as 0, a comparison with null is false
//! except null eq null (and null eq ""), `and`/`or`/`not` of nulls are
//! null, and string functions return null for a null string.
//!
//! The built-in functions are listed in `builtins`, with Eval (which runs
//! FormCalc text in the calling script's scope, within the same budget),
//! Exists and Ref. The URL functions (Get, Post, Put) are refused:
//! scripts have no way to reach the network. Numbers convert to text with
//! up to 15 significant digits (picture.numberText).
//!
//! Memory comes from the allocator given to `parse` (the tree) and `run`
//! (values); every step is counted against the budget.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sandbox = @import("sandbox.zig");
const picture = @import("picture.zig");
const ustr = @import("js/str.zig");
const Host = sandbox.Host;
const Ref = sandbox.Ref;
const Value = sandbox.Value;
const Error = sandbox.Error;
const Diag = sandbox.Diag;

/// Longest script text parsed.
pub const max_source = 1 << 18;
/// Deepest nesting of expressions in the source.
const max_nesting = 200;
/// Longest name, in bytes: names are hashed and compared each time they
/// are looked up, in one step.
const max_name = 256;

// Lexer

const Tag = enum {
    eof,
    number,
    string,
    ident,
    /// `$`, `$form`, `$data`, ...
    dollar,
    /// `!` (the datasets)
    bang,
    lparen,
    rparen,
    lbracket,
    rbracket,
    comma,
    dot,
    dotdot,
    dothash,
    dotstar,
    assign,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    plus,
    minus,
    star,
    slash,
    amp,
    pipe,
    // Keywords.
    kw_and,
    kw_break,
    kw_continue,
    kw_do,
    kw_downto,
    kw_else,
    kw_elseif,
    kw_end,
    kw_endfor,
    kw_endfunc,
    kw_endif,
    kw_endwhile,
    kw_eq,
    kw_for,
    kw_foreach,
    kw_func,
    kw_ge,
    kw_gt,
    kw_if,
    kw_in,
    kw_infinity,
    kw_le,
    kw_lt,
    kw_nan,
    kw_ne,
    kw_not,
    kw_null,
    kw_or,
    kw_return,
    kw_step,
    kw_then,
    kw_this,
    kw_throw,
    kw_upto,
    kw_var,
    kw_while,
};

const keywords = [_]struct { []const u8, Tag }{
    .{ "and", .kw_and },         .{ "break", .kw_break },   .{ "continue", .kw_continue },
    .{ "do", .kw_do },           .{ "downto", .kw_downto }, .{ "else", .kw_else },
    .{ "elseif", .kw_elseif },   .{ "end", .kw_end },       .{ "endfor", .kw_endfor },
    .{ "endfunc", .kw_endfunc }, .{ "endif", .kw_endif },   .{ "endwhile", .kw_endwhile },
    .{ "eq", .kw_eq },           .{ "for", .kw_for },       .{ "foreach", .kw_foreach },
    .{ "func", .kw_func },       .{ "ge", .kw_ge },         .{ "gt", .kw_gt },
    .{ "if", .kw_if },           .{ "in", .kw_in },         .{ "infinity", .kw_infinity },
    .{ "le", .kw_le },           .{ "lt", .kw_lt },         .{ "nan", .kw_nan },
    .{ "ne", .kw_ne },           .{ "not", .kw_not },       .{ "null", .kw_null },
    .{ "or", .kw_or },           .{ "return", .kw_return }, .{ "step", .kw_step },
    .{ "then", .kw_then },       .{ "this", .kw_this },     .{ "throw", .kw_throw },
    .{ "upto", .kw_upto },       .{ "var", .kw_var },       .{ "while", .kw_while },
};

const Token = struct {
    tag: Tag,
    /// Source text (identifiers, `$` names) or decoded text (strings).
    text: []const u8 = "",
    num: f64 = 0,
    line: u32,
    /// A line break comes before this token.
    nl: bool = false,
};

fn keyword(text: []const u8) ?Tag {
    if (text.len > 8) return null;
    for (keywords) |k| if (std.ascii.eqlIgnoreCase(text, k[0])) return k[1];
    return null;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn fail(d: *Diag, line: u32, msg: []const u8) error{ScriptError} {
    d.message = msg;
    d.line = line;
    return error.ScriptError;
}

fn lex(a: Allocator, src: []const u8, d: *Diag) ![]Token {
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    var line: u32 = 1;
    var nl = false;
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
            } else if (c == ';' or (c == '/' and i + 1 < src.len and src[i + 1] == '/')) {
                while (i < src.len and src[i] != '\n') i += 1;
            } else break;
        }
        if (i >= src.len) {
            try out.append(a, .{ .tag = .eof, .line = line, .nl = true });
            return out.toOwnedSlice(a);
        }
        const start = i;
        const c = src[i];
        var t: Token = .{ .tag = .eof, .line = line, .nl = nl };
        nl = false;
        if (std.ascii.isDigit(c) or (c == '.' and i + 1 < src.len and std.ascii.isDigit(src[i + 1]))) {
            while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
            if (i < src.len and src[i] == '.' and !(i + 1 < src.len and src[i + 1] == '.')) {
                i += 1;
                while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
            }
            if (i < src.len and (src[i] == 'e' or src[i] == 'E')) {
                var j = i + 1;
                if (j < src.len and (src[j] == '+' or src[j] == '-')) j += 1;
                if (j < src.len and std.ascii.isDigit(src[j])) {
                    i = j;
                    while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
                }
            }
            var text = src[start..i];
            var buf: [400]u8 = undefined;
            if (text.len < buf.len - 2) {
                var n: usize = 0;
                if (text[0] == '.') {
                    buf[0] = '0';
                    n = 1;
                }
                @memcpy(buf[n .. n + text.len], text);
                n += text.len;
                if (buf[n - 1] == '.') {
                    buf[n] = '0';
                    n += 1;
                }
                text = buf[0..n];
            }
            t.tag = .number;
            t.num = std.fmt.parseFloat(f64, text) catch std.math.inf(f64);
        } else if (c == '"') {
            i += 1;
            var s: std.ArrayList(u8) = .empty;
            while (true) {
                if (i >= src.len) return fail(d, line, "unterminated string");
                const ch = src[i];
                if (ch == '"') {
                    if (i + 1 < src.len and src[i + 1] == '"') {
                        try s.append(a, '"');
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                if (ch == '\\' and i + 5 < src.len + 0 and (src[i + 1] == 'u' or src[i + 1] == 'U')) {
                    if (std.fmt.parseInt(u21, src[i + 2 .. i + 6], 16)) |cp| {
                        var ub: [4]u8 = undefined;
                        const n = std.unicode.wtf8Encode(cp, &ub) catch 0;
                        try s.appendSlice(a, ub[0..n]);
                        i += 6;
                        continue;
                    } else |_| {}
                }
                if (ch == '\n') line += 1;
                try s.append(a, ch);
                i += 1;
            }
            t.tag = .string;
            t.text = s.items;
        } else if (isIdentStart(c)) {
            while (i < src.len and isIdentChar(src[i])) i += 1;
            if (i - start > max_name) return fail(d, line, "a name is too long (more than 256 bytes)");
            t.text = src[start..i];
            t.tag = keyword(t.text) orelse .ident;
        } else if (c == '$') {
            i += 1;
            while (i < src.len and isIdentChar(src[i])) i += 1;
            if (i - start > max_name) return fail(d, line, "a name is too long (more than 256 bytes)");
            t.tag = .dollar;
            t.text = src[start..i];
        } else {
            const two = if (i + 1 < src.len) src[i .. i + 2] else src[i .. i + 1];
            const pairs = [_]struct { []const u8, Tag }{
                .{ "==", .eq }, .{ "<>", .ne }, .{ "<=", .le }, .{ ">=", .ge }, .{ "..", .dotdot }, .{ ".#", .dothash }, .{ ".*", .dotstar },
            };
            var matched = false;
            for (pairs) |p| if (std.mem.eql(u8, two, p[0])) {
                t.tag = p[1];
                i += 2;
                matched = true;
                break;
            };
            if (!matched) {
                t.tag = switch (c) {
                    '(' => .lparen,
                    ')' => .rparen,
                    '[' => .lbracket,
                    ']' => .rbracket,
                    ',' => .comma,
                    '.' => .dot,
                    '=' => .assign,
                    '<' => .lt,
                    '>' => .gt,
                    '+' => .plus,
                    '-' => .minus,
                    '*' => .star,
                    '/' => .slash,
                    '&' => .amp,
                    '|' => .pipe,
                    '!' => .bang,
                    else => return fail(d, line, "unexpected character"),
                };
                i += 1;
            }
        }
        try out.append(a, t);
    }
}

// Syntax tree

pub const Op = enum { or_, and_, eq, ne, lt, le, gt, ge, add, sub, mul, div, neg, pos, not };

const IndexExpr = union(enum) {
    none,
    all,
    abs: *Node,
    rel: struct { neg: bool, e: *Node },
};

const Part = struct {
    kind: enum { name, class, descendant, all, call },
    name: []const u8 = "",
    index: IndexExpr = .none,
    args: []*Node = &.{},
};

const Accessor = struct {
    /// The first name: an identifier, `$...`, `!` or `this`.
    root: []const u8,
    /// An identifier (which may be a variable), not a `$` root.
    plain: bool,
    index: IndexExpr = .none,
    parts: []Part = &.{},
};

const Node = struct {
    line: u32,
    data: Data,

    const Data = union(enum) {
        number: f64,
        string: []const u8,
        null_,
        accessor: Accessor,
        call: struct { name: []const u8, args: []*Node },
        unary: struct { op: Op, x: *Node },
        binary: struct { op: Op, l: *Node, r: *Node },
        assign: struct { target: *Node, value: *Node },
        var_decl: struct { name: []const u8, init: ?*Node },
        func_decl: *Func,
        if_: struct { conds: []*Node, bodies: [][]*Node, else_: ?[]*Node },
        while_: struct { cond: *Node, body: []*Node },
        for_: struct { name: []const u8, start: *Node, end: *Node, step: ?*Node, down: bool, body: []*Node },
        foreach_: struct { name: []const u8, list: []*Node, body: []*Node },
        block: []*Node,
        break_,
        continue_,
        return_: ?*Node,
        throw_: *Node,
    };
};

const Func = struct {
    name: []const u8,
    params: []const []const u8,
    body: []*Node,
};

/// A parsed script.
pub const Script = struct {
    body: []*Node,
};

const Parser = struct {
    a: Allocator,
    toks: []const Token,
    pos: usize = 0,
    depth: usize = 0,
    d: *Diag,

    fn peek(p: *Parser) Token {
        return p.toks[p.pos];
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
        const msg = std.fmt.allocPrint(p.a, "syntax error: expected {s}", .{what}) catch return error.OutOfMemory;
        return fail(p.d, t.line, msg);
    }

    fn node(p: *Parser, line: u32, data: Node.Data) !*Node {
        const n = try p.a.create(Node);
        n.* = .{ .line = line, .data = data };
        return n;
    }

    fn enter(p: *Parser) !void {
        p.depth += 1;
        if (p.depth > max_nesting) return fail(p.d, p.peek().line, "the script nests too deeply");
    }

    /// Expressions until one of the `ends` (not consumed).
    fn list(p: *Parser, ends: []const Tag) anyerror![]*Node {
        var out: std.ArrayList(*Node) = .empty;
        while (true) {
            const t = p.peek().tag;
            if (t == .eof) break;
            if (std.mem.indexOfScalar(Tag, ends, t) != null) break;
            try out.append(p.a, try p.expression());
        }
        return out.toOwnedSlice(p.a);
    }

    fn expression(p: *Parser) anyerror!*Node {
        try p.enter();
        defer p.depth -= 1;
        const t = p.peek();
        switch (t.tag) {
            .kw_var => {
                _ = p.next();
                const name = try p.expect(.ident, "a variable name");
                var init: ?*Node = null;
                if (p.eat(.assign)) init = try p.simple();
                return p.node(t.line, .{ .var_decl = .{ .name = name.text, .init = init } });
            },
            .kw_func => {
                _ = p.next();
                const name = try p.expect(.ident, "a function name");
                _ = try p.expect(.lparen, "(");
                var params: std.ArrayList([]const u8) = .empty;
                if (!p.eat(.rparen)) {
                    while (true) {
                        try params.append(p.a, (try p.expect(.ident, "a parameter name")).text);
                        if (p.eat(.rparen)) break;
                        _ = try p.expect(.comma, ", or )");
                    }
                }
                _ = try p.expect(.kw_do, "do");
                const body = try p.list(&.{.kw_endfunc});
                _ = try p.expect(.kw_endfunc, "endfunc");
                const f = try p.a.create(Func);
                f.* = .{ .name = name.text, .params = try params.toOwnedSlice(p.a), .body = body };
                return p.node(t.line, .{ .func_decl = f });
            },
            .kw_if => {
                _ = p.next();
                var conds: std.ArrayList(*Node) = .empty;
                var bodies: std.ArrayList([]*Node) = .empty;
                var else_: ?[]*Node = null;
                _ = try p.expect(.lparen, "(");
                try conds.append(p.a, try p.simple());
                _ = try p.expect(.rparen, ")");
                _ = try p.expect(.kw_then, "then");
                try bodies.append(p.a, try p.list(&.{ .kw_elseif, .kw_else, .kw_endif }));
                while (true) {
                    if (p.eat(.kw_elseif)) {
                        _ = try p.expect(.lparen, "(");
                        try conds.append(p.a, try p.simple());
                        _ = try p.expect(.rparen, ")");
                        _ = try p.expect(.kw_then, "then");
                        try bodies.append(p.a, try p.list(&.{ .kw_elseif, .kw_else, .kw_endif }));
                    } else if (p.eat(.kw_else)) {
                        else_ = try p.list(&.{.kw_endif});
                        _ = try p.expect(.kw_endif, "endif");
                        break;
                    } else {
                        _ = try p.expect(.kw_endif, "endif");
                        break;
                    }
                }
                return p.node(t.line, .{ .if_ = .{ .conds = try conds.toOwnedSlice(p.a), .bodies = try bodies.toOwnedSlice(p.a), .else_ = else_ } });
            },
            .kw_while => {
                _ = p.next();
                _ = try p.expect(.lparen, "(");
                const cond = try p.simple();
                _ = try p.expect(.rparen, ")");
                _ = try p.expect(.kw_do, "do");
                const body = try p.list(&.{.kw_endwhile});
                _ = try p.expect(.kw_endwhile, "endwhile");
                return p.node(t.line, .{ .while_ = .{ .cond = cond, .body = body } });
            },
            .kw_for => {
                _ = p.next();
                _ = p.eat(.kw_var);
                const name = try p.expect(.ident, "a variable name");
                _ = try p.expect(.assign, "=");
                const start = try p.simple();
                const down = if (p.eat(.kw_upto)) false else if (p.eat(.kw_downto)) true else return p.err("upto or downto");
                const end = try p.simple();
                var step: ?*Node = null;
                if (p.eat(.kw_step)) step = try p.simple();
                _ = try p.expect(.kw_do, "do");
                const body = try p.list(&.{.kw_endfor});
                _ = try p.expect(.kw_endfor, "endfor");
                return p.node(t.line, .{ .for_ = .{ .name = name.text, .start = start, .end = end, .step = step, .down = down, .body = body } });
            },
            .kw_foreach => {
                _ = p.next();
                _ = p.eat(.kw_var);
                const name = try p.expect(.ident, "a variable name");
                _ = try p.expect(.kw_in, "in");
                _ = try p.expect(.lparen, "(");
                const items = try p.args();
                _ = try p.expect(.kw_do, "do");
                const body = try p.list(&.{.kw_endfor});
                _ = try p.expect(.kw_endfor, "endfor");
                return p.node(t.line, .{ .foreach_ = .{ .name = name.text, .list = items, .body = body } });
            },
            .kw_do => {
                _ = p.next();
                const body = try p.list(&.{.kw_end});
                _ = try p.expect(.kw_end, "end");
                return p.node(t.line, .{ .block = body });
            },
            .kw_break => {
                _ = p.next();
                return p.node(t.line, .break_);
            },
            .kw_continue => {
                _ = p.next();
                return p.node(t.line, .continue_);
            },
            .kw_return => {
                _ = p.next();
                const n = p.peek();
                if (!n.nl and startsValue(n.tag)) return p.node(t.line, .{ .return_ = try p.simple() });
                return p.node(t.line, .{ .return_ = null });
            },
            .kw_throw => {
                _ = p.next();
                return p.node(t.line, .{ .throw_ = try p.simple() });
            },
            else => {
                const lhs = try p.simple();
                if (p.peek().tag == .assign) {
                    _ = p.next();
                    if (lhs.data != .accessor) return fail(p.d, t.line, "syntax error: only a name or an object can be assigned to");
                    const rhs = try p.simple();
                    return p.node(t.line, .{ .assign = .{ .target = lhs, .value = rhs } });
                }
                return lhs;
            },
        }
    }

    fn startsValue(tag: Tag) bool {
        return switch (tag) {
            .number, .string, .ident, .dollar, .bang, .lparen, .minus, .plus, .kw_not, .kw_null, .kw_nan, .kw_infinity, .kw_this => true,
            else => false,
        };
    }

    /// Arguments after `(`, through `)`.
    fn args(p: *Parser) anyerror![]*Node {
        var out: std.ArrayList(*Node) = .empty;
        if (p.eat(.rparen)) return out.toOwnedSlice(p.a);
        while (true) {
            try out.append(p.a, try p.simple());
            if (p.eat(.rparen)) break;
            _ = try p.expect(.comma, ", or )");
        }
        return out.toOwnedSlice(p.a);
    }

    fn simple(p: *Parser) anyerror!*Node {
        try p.enter();
        defer p.depth -= 1;
        return p.binary(0);
    }

    const levels = [_][]const struct { Tag, Op }{
        &.{ .{ .kw_or, .or_ }, .{ .pipe, .or_ } },
        &.{ .{ .kw_and, .and_ }, .{ .amp, .and_ } },
        &.{ .{ .eq, .eq }, .{ .kw_eq, .eq }, .{ .ne, .ne }, .{ .kw_ne, .ne } },
        &.{ .{ .lt, .lt }, .{ .kw_lt, .lt }, .{ .le, .le }, .{ .kw_le, .le }, .{ .gt, .gt }, .{ .kw_gt, .gt }, .{ .ge, .ge }, .{ .kw_ge, .ge } },
        &.{ .{ .plus, .add }, .{ .minus, .sub } },
        &.{ .{ .star, .mul }, .{ .slash, .div } },
    };

    fn binary(p: *Parser, level: usize) anyerror!*Node {
        if (level == levels.len) return p.unary();
        var lhs = try p.binary(level + 1);
        outer: while (true) {
            const t = p.peek();
            for (levels[level]) |entry| if (t.tag == entry[0]) {
                _ = p.next();
                try p.enter();
                defer p.depth -= 1;
                const rhs = try p.binary(level + 1);
                lhs = try p.node(t.line, .{ .binary = .{ .op = entry[1], .l = lhs, .r = rhs } });
                continue :outer;
            };
            break;
        }
        return lhs;
    }

    fn unary(p: *Parser) anyerror!*Node {
        const t = p.peek();
        const op: ?Op = switch (t.tag) {
            .minus => .neg,
            .plus => .pos,
            .kw_not => .not,
            else => null,
        };
        if (op) |o| {
            _ = p.next();
            try p.enter();
            defer p.depth -= 1;
            return p.node(t.line, .{ .unary = .{ .op = o, .x = try p.unary() } });
        }
        return p.primary();
    }

    fn primary(p: *Parser) anyerror!*Node {
        const t = p.next();
        switch (t.tag) {
            .number => return p.node(t.line, .{ .number = t.num }),
            .string => return p.node(t.line, .{ .string = t.text }),
            .kw_null => {
                // Null(), the function.
                if (p.peek().tag == .lparen and !p.peek().nl) {
                    _ = p.next();
                    return p.node(t.line, .{ .call = .{ .name = "null", .args = try p.args() } });
                }
                return p.node(t.line, .null_);
            },
            .kw_nan => return p.node(t.line, .{ .number = std.math.nan(f64) }),
            .kw_infinity => return p.node(t.line, .{ .number = std.math.inf(f64) }),
            .lparen => {
                const e = try p.simple();
                _ = try p.expect(.rparen, ")");
                return e;
            },
            .ident => {
                // A function call: a name and `(` on the same line.
                if (p.peek().tag == .lparen and !p.peek().nl) {
                    _ = p.next();
                    const a = try p.args();
                    return p.node(t.line, .{ .call = .{ .name = t.text, .args = a } });
                }
                return p.accessor(t, true);
            },
            .dollar, .kw_this => return p.accessor(t, false),
            .bang => {
                // `!name`: a name in the datasets.
                const n = try p.expect(.ident, "a name after !");
                var parts: std.ArrayList(Part) = .empty;
                try parts.append(p.a, .{ .kind = .name, .name = n.text, .index = try p.index() });
                return p.accessorRest(.{ .root = "!", .plain = false }, &parts, t.line);
            },
            else => {
                p.pos -= @intFromBool(t.tag != .eof);
                return p.err("a value");
            },
        }
    }

    fn index(p: *Parser) anyerror!IndexExpr {
        if (!p.eat(.lbracket)) return .none;
        if (p.eat(.star)) {
            _ = try p.expect(.rbracket, "]");
            return .all;
        }
        var ix: IndexExpr = undefined;
        if (p.peek().tag == .plus or p.peek().tag == .minus) {
            const neg = p.next().tag == .minus;
            ix = .{ .rel = .{ .neg = neg, .e = try p.simple() } };
        } else ix = .{ .abs = try p.simple() };
        _ = try p.expect(.rbracket, "]");
        return ix;
    }

    fn accessor(p: *Parser, first: Token, plain: bool) anyerror!*Node {
        var acc: Accessor = .{ .root = if (first.tag == .kw_this) "$" else first.text, .plain = plain };
        acc.index = try p.index();
        var parts: std.ArrayList(Part) = .empty;
        return p.accessorRest(acc, &parts, first.line);
    }

    /// The `.name`, `..name`, `.#class`, `.*` and `.method(...)` steps
    /// after the first name.
    fn accessorRest(p: *Parser, acc0: Accessor, parts: *std.ArrayList(Part), line: u32) anyerror!*Node {
        var acc = acc0;
        while (true) {
            const t = p.peek();
            switch (t.tag) {
                .dot, .dotdot => {
                    _ = p.next();
                    const n = p.next();
                    // A property may share its name with a keyword.
                    if (n.tag != .ident and (n.text.len == 0 or keyword(n.text) == null)) return p.err("a name after .");
                    if (p.peek().tag == .lparen and !p.peek().nl and t.tag == .dot) {
                        _ = p.next();
                        try parts.append(p.a, .{ .kind = .call, .name = n.text, .args = try p.args() });
                        continue;
                    }
                    try parts.append(p.a, .{ .kind = if (t.tag == .dot) .name else .descendant, .name = n.text, .index = try p.index() });
                },
                .dothash => {
                    _ = p.next();
                    const n = try p.expect(.ident, "a class name after .#");
                    try parts.append(p.a, .{ .kind = .class, .name = n.text, .index = try p.index() });
                },
                .dotstar => {
                    _ = p.next();
                    try parts.append(p.a, .{ .kind = .all });
                },
                else => break,
            }
        }
        acc.parts = try parts.toOwnedSlice(p.a);
        return p.node(line, .{ .accessor = acc });
    }
};

/// Parse a FormCalc script; error.ScriptError (described in `d`) when it
/// is not valid FormCalc.
pub fn parse(a: Allocator, src: []const u8, d: *Diag) (error{ ScriptError, OutOfMemory })!Script {
    if (src.len > max_source) return fail(d, 0, "the script is too long");
    const toks = lex(a, src, d) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.ScriptError,
    };
    var p: Parser = .{ .a = a, .toks = toks, .d = d };
    const body = p.list(&.{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ScriptError => error.ScriptError,
        else => fail(d, p.peek().line, "syntax error"),
    };
    if (p.peek().tag != .eof) return p.err("an expression");
    return .{ .body = body };
}

// Evaluation

const Flow = enum { normal, break_, continue_, return_ };

const Scope = struct {
    parent: ?*Scope,
    vars: std.ArrayList(Var) = .empty,
    funcs: std.ArrayList(*const Func) = .empty,
    /// The variables and functions by name once there are many (a scan
    /// for each name would take time in proportion to them, in one step).
    var_index: std.StringHashMapUnmanaged(u32) = .empty,
    func_index: std.StringHashMapUnmanaged(u32) = .empty,

    const scan_max = 8;

    fn findVar(sc: *Scope, name: []const u8) ?*Var {
        if (sc.vars.items.len > scan_max) {
            const i = sc.var_index.get(name) orelse return null;
            return &sc.vars.items[i];
        }
        for (sc.vars.items) |*x| if (std.mem.eql(u8, x.name, name)) return x;
        return null;
    }

    /// A new variable (its name is not one of the scope's).
    fn addVar(sc: *Scope, a: Allocator, v: Var) !void {
        try sc.vars.append(a, v);
        const n = sc.vars.items.len;
        if (n == scan_max + 1) {
            for (sc.vars.items, 0..) |x, i| try sc.var_index.put(a, x.name, @intCast(i));
        } else if (n > scan_max + 1) try sc.var_index.put(a, v.name, @intCast(n - 1));
    }

    /// The first function of the name declared.
    fn findFunc(sc: *Scope, name: []const u8) ?*const Func {
        if (sc.funcs.items.len > scan_max) {
            const i = sc.func_index.get(name) orelse return null;
            return sc.funcs.items[i];
        }
        for (sc.funcs.items) |f| if (std.mem.eql(u8, f.name, name)) return f;
        return null;
    }

    fn addFunc(sc: *Scope, a: Allocator, f: *const Func) !void {
        try sc.funcs.append(a, f);
        const n = sc.funcs.items.len;
        if (n == scan_max + 1) {
            for (sc.funcs.items, 0..) |g, i| {
                const gop = try sc.func_index.getOrPut(a, g.name);
                if (!gop.found_existing) gop.value_ptr.* = @intCast(i);
            }
        } else if (n > scan_max + 1) {
            const gop = try sc.func_index.getOrPut(a, f.name);
            if (!gop.found_existing) gop.value_ptr.* = @intCast(n - 1);
        }
    }
};

const Var = struct { name: []const u8, value: Value };

pub const Interp = struct {
    a: Allocator,
    host: Host,
    budget: *sandbox.Budget,
    d: *Diag,
    scope: *Scope,
    flow: Flow = .normal,
    ret: Value = .null,
    line: u32 = 0,
    uuids: u64 = 0,

    fn err(it: *Interp, comptime f: []const u8, args: anytype) Error {
        it.d.message = std.fmt.allocPrint(it.a, f, args) catch "out of memory";
        it.d.line = it.line;
        return error.ScriptError;
    }

    fn hostFailed(it: *Interp) void {
        if (it.d.line == 0) it.d.line = it.line;
    }

    fn checkLen(it: *Interp, n: usize) Error!void {
        if (n > it.budget.limits.max_string) return it.err("a string grew too long", .{});
    }

    /// Steps for a pass over `n` bytes of text (comparing, converting,
    /// searching): one for every 64, so that one step never hides a pass
    /// over a megabyte.
    fn chargeBytes(it: *Interp, n: usize) Error!void {
        if (n >= 64) try it.budget.step(n / 64);
    }

    /// Steps for a look-up of `name` through the scopes: one for every
    /// 16 scopes asked (blocks nest a few hundred deep at most), and the
    /// name's hashing and comparing in each.
    fn chargeScopes(it: *Interp, n: usize, name: []const u8) Error!void {
        if (n % 16 == 0 or name.len >= 64) try it.budget.step(name.len / 64 + @intFromBool(n % 16 == 0));
    }

    fn findVar(it: *Interp, name: []const u8) Error!?*Var {
        var s: ?*Scope = it.scope;
        var n: usize = 0;
        while (s) |sc| : (s = sc.parent) {
            n += 1;
            try it.chargeScopes(n, name);
            if (sc.findVar(name)) |v| return v;
        }
        return null;
    }

    fn findFunc(it: *Interp, name: []const u8) Error!?*const Func {
        var s: ?*Scope = it.scope;
        var n: usize = 0;
        while (s) |sc| : (s = sc.parent) {
            n += 1;
            try it.chargeScopes(n, name);
            if (sc.findFunc(name)) |f| return f;
        }
        return null;
    }

    fn declare(it: *Interp, name: []const u8, v: Value) Error!void {
        try it.chargeScopes(1, name);
        if (it.scope.findVar(name)) |x| {
            x.value = v;
            return;
        }
        try it.budget.step(1);
        try it.scope.addVar(it.a, .{ .name = name, .value = v });
    }

    fn pushScope(it: *Interp) Error!void {
        const s = try it.a.create(Scope);
        s.* = .{ .parent = it.scope };
        it.scope = s;
    }

    fn popScope(it: *Interp) void {
        it.scope = it.scope.parent.?;
    }

    fn list(it: *Interp, nodes: []const *Node) Error!Value {
        var last: Value = .null;
        for (nodes) |n| {
            last = try it.eval(n);
            if (it.flow != .normal) break;
        }
        return last;
    }

    /// A list in a scope of its own.
    fn block(it: *Interp, nodes: []const *Node) Error!Value {
        try it.pushScope();
        defer it.popScope();
        return it.list(nodes);
    }

    fn eval(it: *Interp, n: *const Node) Error!Value {
        try it.budget.step(1);
        try it.budget.checkStack();
        it.line = n.line;
        switch (n.data) {
            .number => |x| return .{ .number = x },
            .string => |s| return .{ .string = s },
            .null_ => return .null,
            .accessor => |*acc| return it.accessor(acc, .value),
            .call => |c| return it.call(n, c.name, c.args),
            .unary => |u| return it.unary(u.op, try it.simpleValue(u.x)),
            .binary => |b| {
                const l = try it.simpleValue(b.l);
                const r = try it.simpleValue(b.r);
                it.line = n.line;
                return it.binary(b.op, l, r);
            },
            .assign => |as| {
                const v = try it.simpleValue(as.value);
                it.line = n.line;
                try it.assign(&as.target.data.accessor, v);
                return v;
            },
            .var_decl => |vd| {
                const v: Value = if (vd.init) |e| try it.simpleValue(e) else .{ .string = "" };
                try it.declare(vd.name, v);
                return v;
            },
            .func_decl => |f| {
                try it.scope.addFunc(it.a, f);
                return .null;
            },
            .if_ => |x| {
                for (x.conds, x.bodies) |c, b| {
                    if (try it.truthy(try it.simpleValue(c))) return it.block(b);
                }
                if (x.else_) |b| return it.block(b);
                return .null;
            },
            .while_ => |x| {
                var last: Value = .null;
                while (try it.truthy(try it.simpleValue(x.cond))) {
                    try it.budget.step(1);
                    last = try it.block(x.body);
                    if (try it.loopFlow()) break;
                }
                return last;
            },
            .for_ => |x| {
                const start = try it.num(try it.simpleValue(x.start));
                const end = try it.num(try it.simpleValue(x.end));
                const step = if (x.step) |s| try it.num(try it.simpleValue(s)) else 1;
                if (!(step > 0)) return it.err("the step of a for loop must be positive", .{});
                try it.pushScope();
                defer it.popScope();
                try it.declare(x.name, .{ .number = start });
                var last: Value = .null;
                while (true) {
                    try it.budget.step(1);
                    const cur = try it.num((try it.findVar(x.name)).?.value);
                    if (if (x.down) cur < end else cur > end) break;
                    last = try it.block(x.body);
                    if (try it.loopFlow()) break;
                    const v = (try it.findVar(x.name)).?;
                    const now = try it.num(v.value);
                    v.value = .{ .number = if (x.down) now - step else now + step };
                }
                return last;
            },
            .foreach_ => |x| {
                const items = try it.expand(x.list);
                try it.pushScope();
                defer it.popScope();
                try it.declare(x.name, .null);
                var last: Value = .null;
                for (items) |v| {
                    try it.budget.step(1);
                    (try it.findVar(x.name)).?.value = v;
                    last = try it.block(x.body);
                    if (try it.loopFlow()) break;
                }
                return last;
            },
            .block => |b| return it.block(b),
            .break_ => {
                it.flow = .break_;
                return .null;
            },
            .continue_ => {
                it.flow = .continue_;
                return .null;
            },
            .return_ => |r| {
                it.ret = if (r) |e| try it.simpleValue(e) else .null;
                it.flow = .return_;
                return it.ret;
            },
            .throw_ => |e| {
                const v = try it.str(try it.simpleValue(e));
                return it.err("{s}", .{v orelse "null"});
            },
        }
    }

    /// After a loop body: true to leave the loop.
    fn loopFlow(it: *Interp) !bool {
        switch (it.flow) {
            .normal => return false,
            .continue_ => {
                it.flow = .normal;
                return false;
            },
            .break_ => {
                it.flow = .normal;
                return true;
            },
            .return_ => return true,
        }
    }

    /// The value of an expression, objects replaced by their values.
    fn simpleValue(it: *Interp, n: *const Node) Error!Value {
        return it.valueOf(try it.eval(n));
    }

    fn valueOf(it: *Interp, v: Value) Error!Value {
        return switch (v) {
            .ref => |r| (it.host.value(it.a, r) catch |e| {
                it.hostFailed();
                return e;
            }) orelse it.err("the object has no value", .{}),
            .list => |l| switch (l.len) {
                0 => it.err("the accessor refers to no object", .{}),
                1 => it.valueOf(.{ .ref = l[0] }),
                else => it.err("the accessor refers to {d} objects where one value is needed", .{l.len}),
            },
            .undefined => .null,
            .boolean => |b| .{ .number = if (b) 1 else 0 },
            .method => |m| it.err("'{s}' is a method, not a value", .{m.name}),
            .script => it.err("a script object is not a value", .{}),
            else => v,
        };
    }

    const Mode = enum { value, objects, exists };

    /// Evaluate an accessor: its objects (or a property's value).
    fn accessor(it: *Interp, acc: *const Accessor, mode: Mode) Error!Value {
        var cur: Value = undefined;
        if (acc.plain and acc.index == .none) {
            if (try it.findVar(acc.root)) |v| {
                cur = v.value;
            } else cur = (try it.lookupRoot(acc, mode)) orelse return .{ .number = 0 };
        } else cur = (try it.lookupRoot(acc, mode)) orelse return .{ .number = 0 };
        for (acc.parts) |*part| {
            try it.budget.step(1);
            const objs: []const Ref = switch (cur) {
                .ref => |r| &.{r},
                .list => |l| l,
                else => {
                    if (mode == .exists) return .{ .number = 0 };
                    return it.err("'{s}' is not an object", .{part.name});
                },
            };
            if (part.kind == .call) {
                if (objs.len != 1) return it.err("cannot call {s} on {d} objects", .{ part.name, objs.len });
                var args = try it.a.alloc(Value, part.args.len);
                for (part.args, 0..) |e, i| args[i] = try it.eval(e);
                for (args) |*x| x.* = switch (x.*) {
                    .list => |l| if (l.len == 1) .{ .ref = l[0] } else x.*,
                    else => x.*,
                };
                cur = (it.host.call(it.a, objs[0], part.name, args) catch |e| {
                    it.hostFailed();
                    return e;
                }) orelse return it.err("unknown method '{s}'", .{part.name});
                continue;
            }
            if (part.kind == .name and part.index == .none) {
                // A property or child of each object.
                if (objs.len == 1) {
                    cur = (it.host.get(it.a, objs[0], part.name) catch |e| {
                        it.hostFailed();
                        return e;
                    }) orelse {
                        if (mode == .exists) return .{ .number = 0 };
                        return it.err("'{s}' has no property or child '{s}'", .{ try it.describeRoot(acc), part.name });
                    };
                    continue;
                }
                var out: std.ArrayList(Ref) = .empty;
                for (objs) |o| {
                    try it.budget.step(1);
                    const got = (it.host.get(it.a, o, part.name) catch |e| {
                        it.hostFailed();
                        return e;
                    }) orelse continue;
                    switch (got) {
                        .ref => |r| try out.append(it.a, r),
                        .list => |l| try out.appendSlice(it.a, l),
                        else => return it.err("'{s}' is a property of several objects", .{part.name}),
                    }
                }
                cur = .{ .list = out.items };
                continue;
            }
            const step: sandbox.Step = .{
                .kind = switch (part.kind) {
                    .name => .name,
                    .class => .class,
                    .descendant => .descendant,
                    .all => .all,
                    .call => unreachable,
                },
                .name = part.name,
                .index = try it.index(part.index),
            };
            var out: std.ArrayList(Ref) = .empty;
            for (objs) |o| {
                try it.budget.step(1);
                const got = it.host.step(it.a, o, step) catch |e| {
                    it.hostFailed();
                    return e;
                };
                try out.appendSlice(it.a, got);
            }
            cur = .{ .list = out.items };
        }
        if (mode == .exists) {
            return .{ .number = switch (cur) {
                .list => |l| if (l.len > 0) 1 else 0,
                .ref => 1,
                else => 0,
            } };
        }
        return cur;
    }

    fn describeRoot(it: *Interp, acc: *const Accessor) ![]const u8 {
        _ = it;
        return acc.root;
    }

    fn lookupRoot(it: *Interp, acc: *const Accessor, mode: Mode) Error!?Value {
        const ix = try it.index(acc.index);
        const got = it.host.lookup(it.a, acc.root, ix) catch |e| {
            it.hostFailed();
            return e;
        };
        if (got) |g| {
            if (g == .list and g.list.len == 0 and mode != .exists) return it.err("'{s}' is not defined", .{acc.root});
            return g;
        }
        if (mode == .exists) return null;
        return it.err("'{s}' is not defined", .{acc.root});
    }

    fn index(it: *Interp, ix: IndexExpr) Error!sandbox.Index {
        return switch (ix) {
            .none => .none,
            .all => .all,
            .abs => |e| .{ .abs = try it.intOf(try it.simpleValue(e)) },
            .rel => |r| blk: {
                const n = try it.intOf(try it.simpleValue(r.e));
                break :blk .{ .rel = if (r.neg) -n else n };
            },
        };
    }

    fn intOf(it: *Interp, v: Value) Error!i64 {
        const x = try it.num(v);
        if (!std.math.isFinite(x) or @abs(x) > 1e15) return it.err("index out of range", .{});
        return @intFromFloat(@trunc(x));
    }

    fn assign(it: *Interp, acc: *const Accessor, v: Value) Error!void {
        if (acc.parts.len == 0 and acc.plain and acc.index == .none) {
            if (try it.findVar(acc.root)) |x| {
                x.value = v;
                return;
            }
        }
        if (acc.parts.len > 0) {
            const last = acc.parts[acc.parts.len - 1];
            if (last.kind == .name and last.index == .none) {
                // Everything before the last name, then a property of it.
                const head: Accessor = .{ .root = acc.root, .plain = acc.plain, .index = acc.index, .parts = acc.parts[0 .. acc.parts.len - 1] };
                const objs = try it.accessor(&head, .objects);
                const refs: []const Ref = switch (objs) {
                    .ref => |r| &.{r},
                    .list => |l| l,
                    else => return it.err("cannot assign to a property of a value", .{}),
                };
                if (refs.len != 1) return it.err("the accessor refers to {d} objects where one is needed", .{refs.len});
                if (it.host.set(it.a, refs[0], last.name, v) catch |e| {
                    it.hostFailed();
                    return e;
                }) return;
            }
        }
        const target = try it.accessor(acc, .objects);
        const refs: []const Ref = switch (target) {
            .ref => |r| &.{r},
            .list => |l| l,
            else => return it.err("cannot assign to '{s}'", .{acc.root}),
        };
        if (refs.len != 1) return it.err("the accessor refers to {d} objects where one is needed", .{refs.len});
        if (!(it.host.assign(it.a, refs[0], v) catch |e| {
            it.hostFailed();
            return e;
        })) return it.err("'{s}' does not hold a value", .{acc.root});
    }

    // Conversions

    fn isNull(it: *Interp, v: Value) Error!bool {
        return switch (try it.valueOf(v)) {
            .null, .undefined => true,
            else => false,
        };
    }

    /// FormCalc number conversion: null is 0, text is read as a number
    /// (its longest numeric prefix; 0 when there is none).
    fn num(it: *Interp, v0: Value) Error!f64 {
        const v = try it.valueOf(v0);
        return switch (v) {
            .number => |x| x,
            .string => |s| blk: {
                const x, const read = readNumber(s);
                try it.chargeBytes(read);
                break :blk x;
            },
            .boolean => |b| if (b) 1 else 0,
            else => 0,
        };
    }

    /// Text of a value; null for null.
    fn str(it: *Interp, v0: Value) Error!?[]const u8 {
        const v = try it.valueOf(v0);
        return switch (v) {
            .null, .undefined => null,
            .string => |s| s,
            .number => |x| try picture.numberText(it.a, x),
            .boolean => |b| if (b) "1" else "0",
            else => "",
        };
    }

    fn strOr(it: *Interp, v: Value) Error![]const u8 {
        return (try it.str(v)) orelse "";
    }

    fn truthy(it: *Interp, v: Value) Error!bool {
        const x = try it.valueOf(v);
        return switch (x) {
            .null, .undefined => false,
            else => (try it.num(x)) != 0,
        };
    }

    fn unary(it: *Interp, op: Op, v: Value) Error!Value {
        if (v == .null or v == .undefined) return .null;
        return switch (op) {
            .neg => .{ .number = -(try it.num(v)) },
            .pos => .{ .number = try it.num(v) },
            .not => .{ .number = if ((try it.num(v)) == 0) 1 else 0 },
            else => unreachable,
        };
    }

    fn binary(it: *Interp, op: Op, l: Value, r: Value) Error!Value {
        const ln = l == .null;
        const rn = r == .null;
        switch (op) {
            .add, .sub, .mul, .div => {
                if (ln and rn) return .null;
                const x = try it.num(l);
                const y = try it.num(r);
                return .{ .number = switch (op) {
                    .add => x + y,
                    .sub => x - y,
                    .mul => x * y,
                    .div => blk: {
                        if (y == 0) return it.err("divide by zero", .{});
                        break :blk x / y;
                    },
                    else => unreachable,
                } };
            },
            .and_, .or_ => {
                if (ln and rn) return .null;
                const x = (try it.num(l)) != 0;
                const y = (try it.num(r)) != 0;
                return bool01(if (op == .and_) x and y else x or y);
            },
            .eq, .ne => {
                const same = try it.equal(l, r);
                return bool01(if (op == .eq) same else !same);
            },
            .lt, .le, .gt, .ge => {
                if (ln or rn) return bool01(ln and rn and (op == .le or op == .ge));
                const ord = try it.compare(l, r);
                return bool01(switch (op) {
                    .lt => ord == .lt,
                    .le => ord != .gt,
                    .gt => ord == .gt,
                    .ge => ord != .lt,
                    else => unreachable,
                });
            },
            else => unreachable,
        }
    }

    fn equal(it: *Interp, l: Value, r: Value) Error!bool {
        const ln = l == .null;
        const rn = r == .null;
        if (ln or rn) {
            if (ln and rn) return true;
            // An empty string counts as null.
            const other = if (ln) r else l;
            return other == .string and other.string.len == 0;
        }
        if (l == .string and r == .string) {
            if (l.string.len != r.string.len) return false;
            try it.chargeBytes(l.string.len);
            return std.mem.eql(u8, l.string, r.string);
        }
        const x = try it.num(l);
        const y = try it.num(r);
        return x == y;
    }

    fn compare(it: *Interp, l: Value, r: Value) Error!std.math.Order {
        if (l == .string and r == .string) {
            try it.chargeBytes(@min(l.string.len, r.string.len));
            return std.mem.order(u8, l.string, r.string);
        }
        const x = try it.num(l);
        const y = try it.num(r);
        if (x < y) return .lt;
        if (x > y) return .gt;
        return .eq;
    }

    /// The values of a list of arguments, objects replaced by their
    /// values and `[*]` accessors by one value per object.
    fn expand(it: *Interp, nodes: []const *Node) Error![]Value {
        var out: std.ArrayList(Value) = .empty;
        for (nodes) |n| {
            const v = try it.eval(n);
            switch (v) {
                .list => |l| for (l) |r| {
                    try it.budget.step(1);
                    try out.append(it.a, try it.valueOf(.{ .ref = r }));
                },
                else => try out.append(it.a, try it.valueOf(v)),
            }
        }
        return out.toOwnedSlice(it.a);
    }

    fn call(it: *Interp, n: *const Node, name: []const u8, args: []const *Node) Error!Value {
        if (try it.findFunc(name)) |f| return it.callUser(f, args);
        var lower_buf: [16]u8 = undefined;
        if (name.len > lower_buf.len) return it.err("unknown function '{s}'", .{name});
        const lower = std.ascii.lowerString(&lower_buf, name);
        for (refused) |r| if (std.mem.eql(u8, lower, r)) return it.err("{s} is not allowed: scripts cannot reach the network", .{name});
        if (std.mem.eql(u8, lower, "eval")) {
            if (args.len != 1) return it.err("wrong number of arguments to {s}", .{name});
            const text = (try it.str(try it.simpleValue(args[0]))) orelse return .null;
            it.line = n.line;
            return it.evalText(text);
        }
        const b = builtin(lower) orelse return it.err("unknown function '{s}'", .{name});
        if (args.len < b.min or (b.max >= 0 and args.len > @as(usize, @intCast(b.max))))
            return it.err("wrong number of arguments to {s}", .{name});
        // Functions that look at objects rather than values.
        if (std.mem.eql(u8, lower, "exists")) {
            if (args[0].data != .accessor) return .{ .number = 0 };
            return it.accessor(&args[0].data.accessor, .exists);
        }
        if (std.mem.eql(u8, lower, "ref")) {
            const v = try it.eval(args[0]);
            return switch (v) {
                .list => |l| if (l.len == 1) .{ .ref = l[0] } else if (l.len == 0) .null else v,
                else => v,
            };
        }
        const vals = if (b.expand) try it.expand(args) else blk: {
            const out = try it.a.alloc(Value, args.len);
            for (args, out) |e, *o| o.* = try it.simpleValue(e);
            break :blk out;
        };
        it.line = n.line;
        if (b.expand and vals.len < b.min) return it.err("wrong number of arguments to {s}", .{name});
        // The text functions take time in proportion to their arguments'
        // length (Len, Left, At, Replace, Ltrim, number conversion...).
        var bytes: usize = 0;
        for (vals) |v| if (v == .string) {
            bytes += v.string.len;
        };
        try it.chargeBytes(bytes);
        return b.f(it, vals);
    }

    /// Eval: run FormCalc text in the current scope (its variables and
    /// functions), as a nested call.
    fn evalText(it: *Interp, text: []const u8) Error!Value {
        try it.budget.step(1 + text.len / 16);
        const script = parse(it.a, text, it.d) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ScriptError => {
                it.d.message = std.fmt.allocPrint(it.a, "Eval: {s}", .{it.d.message}) catch it.d.message;
                it.d.line = it.line;
                return error.ScriptError;
            },
        };
        try it.budget.enterCall();
        defer it.budget.leaveCall();
        const line = it.line;
        defer it.line = line;
        var v = try it.list(script.body);
        switch (it.flow) {
            .normal => {},
            .return_ => {
                v = it.ret;
                it.flow = .normal;
            },
            .break_, .continue_ => return it.err("break or continue outside a loop", .{}),
        }
        return switch (v) {
            .ref, .list => it.valueOf(v),
            else => v,
        };
    }

    fn callUser(it: *Interp, f: *const Func, args: []const *Node) Error!Value {
        if (args.len != f.params.len) return it.err("{s} takes {d} argument(s)", .{ f.name, f.params.len });
        const vals = try it.a.alloc(Value, args.len);
        for (args, vals) |e, *v| v.* = try it.eval(e);
        try it.budget.enterCall();
        defer it.budget.leaveCall();
        const saved = it.scope;
        // A function sees its parameters and the script's top level.
        var top = it.scope;
        while (top.parent) |p| top = p;
        const s = try it.a.create(Scope);
        s.* = .{ .parent = top };
        it.scope = s;
        defer it.scope = saved;
        for (f.params, vals) |p, v| try it.declare(p, v);
        var r = try it.list(f.body);
        if (it.flow == .return_) {
            r = it.ret;
            it.flow = .normal;
        } else if (it.flow != .normal) {
            it.flow = .normal;
        }
        return r;
    }
};

fn bool01(b: bool) Value {
    return .{ .number = if (b) 1 else 0 };
}

/// A number from text as FormCalc reads it: the longest numeric prefix
/// after blanks, 0 when there is none.
pub fn textNumber(s: []const u8) f64 {
    return readNumber(s)[0];
}

/// textNumber, and the bytes it read.
fn readNumber(s0: []const u8) struct { f64, usize } {
    const s = std.mem.trimStart(u8, s0, " \t\r\n");
    const blanks = s0.len - s.len;
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    const digits_start = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    }
    if (i == digits_start or (i == digits_start + 1 and s[digits_start] == '.')) return .{ 0, blanks + i };
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        if (j < s.len and std.ascii.isDigit(s[j])) {
            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
            i = j;
        }
    }
    if (i > 400) return .{ 0, blanks + i };
    return .{ std.fmt.parseFloat(f64, s[0..i]) catch 0, blanks + i };
}

/// Run a parsed script; its value is the value of its last expression.
pub fn run(a: Allocator, script: Script, host: Host, budget: *sandbox.Budget, d: *Diag) Error!Value {
    const top = try a.create(Scope);
    top.* = .{ .parent = null };
    var it: Interp = .{ .a = a, .host = host, .budget = budget, .d = d, .scope = top };
    var v = try it.list(script.body);
    if (it.flow == .return_) v = it.ret;
    if (it.flow == .break_ or it.flow == .continue_) return it.err("break or continue outside a loop", .{});
    return switch (v) {
        .ref, .list => it.valueOf(v),
        else => v,
    };
}

// Built-in functions

const Builtin = struct {
    name: []const u8,
    min: usize,
    /// -1: any number.
    max: i32,
    /// The arguments are lists: `[*]` accessors give one value per object.
    expand: bool = false,
    f: *const fn (it: *Interp, args: []const Value) Error!Value,
};

const refused = [_][]const u8{ "get", "post", "put" };

fn builtin(lower: []const u8) ?*const Builtin {
    for (&builtins) |*b| if (std.mem.eql(u8, b.name, lower)) return b;
    return null;
}

const builtins = [_]Builtin{
    // Arithmetic
    .{ .name = "abs", .min = 1, .max = 1, .f = fAbs },
    .{ .name = "avg", .min = 1, .max = -1, .expand = true, .f = fAvg },
    .{ .name = "ceil", .min = 1, .max = 1, .f = fCeil },
    .{ .name = "count", .min = 1, .max = -1, .expand = true, .f = fCount },
    .{ .name = "floor", .min = 1, .max = 1, .f = fFloor },
    .{ .name = "max", .min = 1, .max = -1, .expand = true, .f = fMax },
    .{ .name = "min", .min = 1, .max = -1, .expand = true, .f = fMin },
    .{ .name = "mod", .min = 2, .max = 2, .f = fMod },
    .{ .name = "round", .min = 1, .max = 2, .f = fRound },
    .{ .name = "sum", .min = 1, .max = -1, .expand = true, .f = fSum },
    // Dates and times
    .{ .name = "date", .min = 0, .max = 0, .f = fDate },
    .{ .name = "date2num", .min = 1, .max = 3, .f = fDate2Num },
    .{ .name = "datefmt", .min = 0, .max = 2, .f = fDateFmt },
    .{ .name = "isodate2num", .min = 1, .max = 1, .f = fIsoDate2Num },
    .{ .name = "isotime2num", .min = 1, .max = 1, .f = fIsoTime2Num },
    .{ .name = "localdatefmt", .min = 0, .max = 2, .f = fDateFmt },
    .{ .name = "localtimefmt", .min = 0, .max = 2, .f = fTimeFmt },
    .{ .name = "num2date", .min = 1, .max = 3, .f = fNum2Date },
    .{ .name = "num2gmtime", .min = 1, .max = 3, .f = fNum2Time },
    .{ .name = "num2time", .min = 1, .max = 3, .f = fNum2Time },
    .{ .name = "time", .min = 0, .max = 0, .f = fTime },
    .{ .name = "time2num", .min = 1, .max = 3, .f = fTime2Num },
    .{ .name = "timefmt", .min = 0, .max = 2, .f = fTimeFmt },
    // Financial
    .{ .name = "apr", .min = 3, .max = 3, .f = fApr },
    .{ .name = "cterm", .min = 3, .max = 3, .f = fCTerm },
    .{ .name = "fv", .min = 3, .max = 3, .f = fFV },
    .{ .name = "ipmt", .min = 5, .max = 5, .f = fIPmt },
    .{ .name = "npv", .min = 2, .max = -1, .expand = true, .f = fNPV },
    .{ .name = "pmt", .min = 3, .max = 3, .f = fPmt },
    .{ .name = "ppmt", .min = 5, .max = 5, .f = fPPmt },
    .{ .name = "pv", .min = 3, .max = 3, .f = fPV },
    .{ .name = "rate", .min = 3, .max = 3, .f = fRate },
    .{ .name = "term", .min = 3, .max = 3, .f = fTerm },
    // Logical
    .{ .name = "choose", .min = 2, .max = -1, .expand = true, .f = fChoose },
    .{ .name = "exists", .min = 1, .max = 1, .f = fNull },
    .{ .name = "hasvalue", .min = 1, .max = 1, .f = fHasValue },
    .{ .name = "oneof", .min = 2, .max = -1, .expand = true, .f = fOneof },
    .{ .name = "within", .min = 3, .max = 3, .f = fWithin },
    // Miscellaneous
    .{ .name = "null", .min = 0, .max = 0, .f = fNull },
    .{ .name = "ref", .min = 1, .max = 1, .f = fNull },
    .{ .name = "unittype", .min = 1, .max = 1, .f = fUnitType },
    .{ .name = "unitvalue", .min = 1, .max = 2, .f = fUnitValue },
    // Strings
    .{ .name = "at", .min = 2, .max = 2, .f = fAt },
    .{ .name = "concat", .min = 1, .max = -1, .expand = true, .f = fConcat },
    .{ .name = "decode", .min = 1, .max = 2, .f = fDecode },
    .{ .name = "encode", .min = 1, .max = 2, .f = fEncode },
    .{ .name = "format", .min = 2, .max = -1, .f = fFormat },
    .{ .name = "left", .min = 2, .max = 2, .f = fLeft },
    .{ .name = "len", .min = 1, .max = 1, .f = fLen },
    .{ .name = "lower", .min = 1, .max = 2, .f = fLower },
    .{ .name = "ltrim", .min = 1, .max = 1, .f = fLtrim },
    .{ .name = "parse", .min = 2, .max = 2, .f = fParse },
    .{ .name = "replace", .min = 2, .max = 3, .f = fReplace },
    .{ .name = "right", .min = 2, .max = 2, .f = fRight },
    .{ .name = "rtrim", .min = 1, .max = 1, .f = fRtrim },
    .{ .name = "space", .min = 1, .max = 1, .f = fSpace },
    .{ .name = "str", .min = 1, .max = 3, .f = fStr },
    .{ .name = "stuff", .min = 3, .max = 4, .f = fStuff },
    .{ .name = "substr", .min = 3, .max = 3, .f = fSubstr },
    .{ .name = "upper", .min = 1, .max = 2, .f = fUpper },
    .{ .name = "uuid", .min = 0, .max = 1, .f = fUuid },
    .{ .name = "wordnum", .min = 1, .max = 3, .f = fWordNum },
};

fn numOrNull(it: *Interp, v: Value) Error!?f64 {
    if (try it.isNull(v)) return null;
    return try it.num(v);
}

fn numberValue(x: f64) Value {
    return .{ .number = x };
}

fn fAbs(it: *Interp, args: []const Value) Error!Value {
    const x = (try numOrNull(it, args[0])) orelse return .null;
    return numberValue(@abs(x));
}

fn fCeil(it: *Interp, args: []const Value) Error!Value {
    const x = (try numOrNull(it, args[0])) orelse return .null;
    return numberValue(@ceil(x));
}

fn fFloor(it: *Interp, args: []const Value) Error!Value {
    const x = (try numOrNull(it, args[0])) orelse return .null;
    return numberValue(@floor(x));
}

fn fMod(it: *Interp, args: []const Value) Error!Value {
    const x = (try numOrNull(it, args[0])) orelse return .null;
    const y = (try numOrNull(it, args[1])) orelse return .null;
    if (y == 0) return it.err("divide by zero", .{});
    return numberValue(@rem(x, y));
}

fn fRound(it: *Interp, args: []const Value) Error!Value {
    const x = (try numOrNull(it, args[0])) orelse return .null;
    var k: f64 = 0;
    if (args.len > 1) k = try it.num(args[1]);
    if (!std.math.isFinite(k) or k < 0) k = 0;
    return numberValue(picture.roundTo(x, @intFromFloat(@min(@trunc(k), 12))));
}

/// The non-null values of an expanded list, as numbers.
fn numbers(it: *Interp, args: []const Value) Error![]f64 {
    var out: std.ArrayList(f64) = .empty;
    for (args) |v| {
        if (v == .null) continue;
        try out.append(it.a, try it.num(v));
    }
    return out.items;
}

fn fSum(it: *Interp, args: []const Value) Error!Value {
    const xs = try numbers(it, args);
    if (xs.len == 0) return .null;
    var s: f64 = 0;
    for (xs) |x| s += x;
    return numberValue(s);
}

fn fAvg(it: *Interp, args: []const Value) Error!Value {
    const xs = try numbers(it, args);
    if (xs.len == 0) return .null;
    var s: f64 = 0;
    for (xs) |x| s += x;
    return numberValue(s / @as(f64, @floatFromInt(xs.len)));
}

fn fCount(it: *Interp, args: []const Value) Error!Value {
    const xs = try numbers(it, args);
    return numberValue(@floatFromInt(xs.len));
}

fn fMax(it: *Interp, args: []const Value) Error!Value {
    const xs = try numbers(it, args);
    if (xs.len == 0) return .null;
    var m = xs[0];
    for (xs[1..]) |x| m = @max(m, x);
    return numberValue(m);
}

fn fMin(it: *Interp, args: []const Value) Error!Value {
    const xs = try numbers(it, args);
    if (xs.len == 0) return .null;
    var m = xs[0];
    for (xs[1..]) |x| m = @min(m, x);
    return numberValue(m);
}

// Dates and times

fn localeArg(it: *Interp, args: []const Value, i: usize) Error!*const picture.Locale {
    if (args.len > i) return picture.locale(try it.str(args[i]));
    return picture.locale(null);
}

fn datePicture(it: *Interp, args: []const Value, i: usize, loc: *const picture.Locale) Error![]const u8 {
    const pat = if (args.len > i) (try it.str(args[i])) orelse loc.date_formats[1] else loc.date_formats[1];
    if (std.mem.indexOfScalar(u8, pat, '{') != null) return pat;
    return std.mem.concat(it.a, u8, &.{ "date{", pat, "}" });
}

fn timePicture(it: *Interp, args: []const Value, i: usize, loc: *const picture.Locale) Error![]const u8 {
    const pat = if (args.len > i) (try it.str(args[i])) orelse loc.time_formats[1] else loc.time_formats[1];
    if (std.mem.indexOfScalar(u8, pat, '{') != null) return pat;
    return std.mem.concat(it.a, u8, &.{ "time{", pat, "}" });
}

fn today(it: *Interp) i64 {
    const ms = it.host.now();
    return @divFloor(ms, picture.ms_per_day) + picture.civilDays(1970, 1, 1) - picture.civilDays(1900, 1, 1) + 1;
}

fn fDate(it: *Interp, _: []const Value) Error!Value {
    return numberValue(@floatFromInt(today(it)));
}

fn fTime(it: *Interp, _: []const Value) Error!Value {
    return numberValue(@floatFromInt(@mod(it.host.now(), picture.ms_per_day) + 1));
}

fn fDate2Num(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const loc = try localeArg(it, args, 2);
    const pat = try datePicture(it, args, 1, loc);
    const iso = (try picture.parse(it.a, pat, s, loc)) orelse return numberValue(0);
    const d = picture.parseIsoDate(iso) orelse return numberValue(0);
    const n = picture.dayNumber(d);
    return numberValue(if (n < 1) 0 else @floatFromInt(n));
}

fn fDateFmt(it: *Interp, args: []const Value) Error!Value {
    var style: f64 = 0;
    if (args.len > 0) style = try it.num(args[0]);
    const loc = try localeArg(it, args, 1);
    const i: usize = if (style >= 1 and style <= 4) @intFromFloat(style) else 2;
    return .{ .string = loc.date_formats[i - 1] };
}

fn fTimeFmt(it: *Interp, args: []const Value) Error!Value {
    var style: f64 = 0;
    if (args.len > 0) style = try it.num(args[0]);
    const loc = try localeArg(it, args, 1);
    const i: usize = if (style >= 1 and style <= 4) @intFromFloat(style) else 2;
    return .{ .string = loc.time_formats[i - 1] };
}

fn fIsoDate2Num(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const d = picture.parseIsoDate(s) orelse return numberValue(0);
    const n = picture.dayNumber(d);
    return numberValue(if (n < 1) 0 else @floatFromInt(n));
}

fn fIsoTime2Num(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const t = picture.parseIsoTime(s) orelse return numberValue(0);
    return numberValue(@floatFromInt(gmtMs(t) + 1));
}

/// Milliseconds since midnight GMT (local time is GMT here).
fn gmtMs(t: picture.Time) i64 {
    return @mod(t.ms - @as(i64, t.zone orelse 0) * 60_000, picture.ms_per_day);
}

fn fNum2Date(it: *Interp, args: []const Value) Error!Value {
    const n = (try numOrNull(it, args[0])) orelse return .null;
    if (!(n >= 1 and n <= picture.max_day)) return .{ .string = "" };
    const loc = try localeArg(it, args, 2);
    const pat = try datePicture(it, args, 1, loc);
    const d = picture.fromDayNumber(@intFromFloat(@trunc(n)));
    const iso = try std.fmt.allocPrint(it.a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(d.year)), d.month, d.day });
    return .{ .string = (try picture.format(it.a, pat, .{ .text = iso }, loc)) orelse "" };
}

fn fNum2Time(it: *Interp, args: []const Value) Error!Value {
    const n = (try numOrNull(it, args[0])) orelse return .null;
    if (!(n >= 1 and n < 1e15)) return .{ .string = "" };
    const loc = try localeArg(it, args, 2);
    const pat = try timePicture(it, args, 1, loc);
    const ms = @mod(@as(i64, @intFromFloat(@trunc(n))) - 1, picture.ms_per_day);
    return .{ .string = (try formatTimeMs(it, pat, ms, loc)) orelse "" };
}

fn formatTimeMs(it: *Interp, pat: []const u8, ms: i64, loc: *const picture.Locale) Error!?[]const u8 {
    const text = try picture.timeText(it.a, .{ .ms = ms });
    return picture.format(it.a, pat, .{ .text = text }, loc);
}

fn fTime2Num(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const loc = try localeArg(it, args, 2);
    const pat = try timePicture(it, args, 1, loc);
    // Parse with the picture, keeping the zone it gave.
    var alts = std.mem.splitScalar(u8, pat, '|');
    while (alts.next()) |alt| {
        const body = if (std.mem.startsWith(u8, alt, "time{") and std.mem.endsWith(u8, alt, "}")) alt[5 .. alt.len - 1] else alt;
        if (try picture.parseTime(it.a, body, s, loc)) |t| return numberValue(@floatFromInt(gmtMs(t) + 1));
    }
    return numberValue(0);
}

// Financial

fn fin(it: *Interp, args: []const Value, out: []f64) Error!bool {
    for (args, 0..) |v, i| {
        out[i] = (try numOrNull(it, v)) orelse return false;
        if (!std.math.isFinite(out[i])) return it.err("invalid argument", .{});
    }
    return true;
}

fn fApr(it: *Interp, args: []const Value) Error!Value {
    var x: [3]f64 = undefined;
    if (!try fin(it, args, &x)) return .null;
    const p = x[0];
    const pmt = x[1];
    const n = x[2];
    if (p <= 0 or pmt <= 0 or n <= 0) return it.err("Apr: the arguments must be positive", .{});
    if (pmt * n <= p) return it.err("Apr: the payments do not repay the principal", .{});
    // Monthly rate r with p * r / (1 - (1 + r)^-n) = pmt, by bisection.
    var lo: f64 = 1e-12;
    var hi: f64 = 1;
    for (0..200) |_| {
        const r = (lo + hi) / 2;
        const v = p * r / (1 - std.math.pow(f64, 1 + r, -n));
        if (v > pmt) hi = r else lo = r;
    }
    return numberValue((lo + hi) / 2 * 12);
}

fn fCTerm(it: *Interp, args: []const Value) Error!Value {
    var x: [3]f64 = undefined;
    if (!try fin(it, args, &x)) return .null;
    const r = x[0];
    const fv = x[1];
    const pv = x[2];
    if (r <= 0 or fv <= 0 or pv <= 0) return it.err("CTerm: the arguments must be positive", .{});
    return numberValue(@log(fv / pv) / @log(1 + r));
}

fn fFV(it: *Interp, args: []const Value) Error!Value {
    var x: [3]f64 = undefined;
    if (!try fin(it, args, &x)) return .null;
    const pmt = x[0];
    const r = x[1];
    const n = x[2];
    if (pmt <= 0 or r < 0 or n <= 0) return it.err("FV: invalid argument", .{});
    if (r == 0) return numberValue(pmt * n);
    return numberValue(pmt * (std.math.pow(f64, 1 + r, n) - 1) / r);
}

fn fPV(it: *Interp, args: []const Value) Error!Value {
    var x: [3]f64 = undefined;
    if (!try fin(it, args, &x)) return .null;
    const pmt = x[0];
    const r = x[1];
    const n = x[2];
    if (pmt <= 0 or r < 0 or n <= 0) return it.err("PV: invalid argument", .{});
    if (r == 0) return numberValue(pmt * n);
    return numberValue(pmt * (1 - std.math.pow(f64, 1 + r, -n)) / r);
}

fn fPmt(it: *Interp, args: []const Value) Error!Value {
    var x: [3]f64 = undefined;
    if (!try fin(it, args, &x)) return .null;
    const p = x[0];
    const r = x[1];
    const n = x[2];
    if (p <= 0 or r < 0 or n <= 0) return it.err("Pmt: invalid argument", .{});
    if (r == 0) return numberValue(p / n);
    return numberValue(p * r / (1 - std.math.pow(f64, 1 + r, -n)));
}

fn fRate(it: *Interp, args: []const Value) Error!Value {
    var x: [3]f64 = undefined;
    if (!try fin(it, args, &x)) return .null;
    const fv = x[0];
    const pv = x[1];
    const n = x[2];
    if (fv <= 0 or pv <= 0 or n <= 0) return it.err("Rate: the arguments must be positive", .{});
    return numberValue(std.math.pow(f64, fv / pv, 1 / n) - 1);
}

fn fTerm(it: *Interp, args: []const Value) Error!Value {
    var x: [3]f64 = undefined;
    if (!try fin(it, args, &x)) return .null;
    const pmt = x[0];
    const r = x[1];
    const fv = x[2];
    if (pmt <= 0 or r <= 0 or fv <= 0) return it.err("Term: the arguments must be positive", .{});
    return numberValue(@log(1 + fv * r / pmt) / @log(1 + r));
}

/// Interest (or principal) paid on a loan of `p` at the yearly rate `r`
/// with monthly payments `pmt`, over `count` months from month `first`.
fn loanSplit(it: *Interp, args: []const Value, want_interest: bool) Error!Value {
    var x: [5]f64 = undefined;
    if (!try fin(it, args, &x)) return .null;
    const p = x[0];
    const rm = x[1] / 12;
    const pmt = x[2];
    const first = @trunc(x[3]);
    const count = @trunc(x[4]);
    if (p <= 0 or rm <= 0 or pmt <= 0 or first < 1 or count < 1) return it.err("invalid argument", .{});
    if (pmt <= p * rm) return it.err("the payment does not cover the interest", .{});
    if (first + count > 1e6) return it.err("too many months", .{});
    try it.budget.step(@intFromFloat(first + count));
    var balance = p;
    var m: f64 = 1;
    while (m < first) : (m += 1) balance -= pmt - balance * rm;
    var interest: f64 = 0;
    var principal: f64 = 0;
    var k: f64 = 0;
    while (k < count and balance > 0) : (k += 1) {
        const i = balance * rm;
        const pp = @min(pmt - i, balance);
        interest += i;
        principal += pp;
        balance -= pp;
    }
    return numberValue(if (want_interest) interest else principal);
}

fn fIPmt(it: *Interp, args: []const Value) Error!Value {
    return loanSplit(it, args, true);
}

fn fPPmt(it: *Interp, args: []const Value) Error!Value {
    return loanSplit(it, args, false);
}

fn fNPV(it: *Interp, args: []const Value) Error!Value {
    for (args) |v| if (v == .null) return .null;
    const r = try it.num(args[0]);
    if (r <= -1) return it.err("NPV: invalid rate", .{});
    var s: f64 = 0;
    var f: f64 = 1;
    for (args[1..]) |v| {
        f *= 1 + r;
        s += (try it.num(v)) / f;
    }
    return numberValue(s);
}

// Logical

fn fChoose(it: *Interp, args: []const Value) Error!Value {
    const n = (try numOrNull(it, args[0])) orelse return .null;
    const k = @trunc(n);
    if (k < 1 or k > @as(f64, @floatFromInt(args.len - 1))) return .{ .string = "" };
    return args[@intFromFloat(k)];
}

fn fHasValue(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return numberValue(0);
    return bool01(std.mem.trim(u8, s, " \t\r\n").len > 0);
}

fn fOneof(it: *Interp, args: []const Value) Error!Value {
    for (args[1..]) |v| if (try it.equal(args[0], v)) return numberValue(1);
    return numberValue(0);
}

fn fWithin(it: *Interp, args: []const Value) Error!Value {
    if (args[0] == .null) return .null;
    if (args[0] == .string and args[1] == .string and args[2] == .string)
        return bool01(std.mem.order(u8, args[1].string, args[0].string) != .gt and std.mem.order(u8, args[0].string, args[2].string) != .gt);
    const x = try it.num(args[0]);
    return bool01(try it.num(args[1]) <= x and x <= try it.num(args[2]));
}

fn fNull(_: *Interp, _: []const Value) Error!Value {
    return .null;
}

// Units

const Unit = struct { name: []const u8, per_inch: f64 };
const units = [_]struct { []const u8, Unit }{
    .{ "in", .{ .name = "in", .per_inch = 1 } },              .{ "inches", .{ .name = "in", .per_inch = 1 } },
    .{ "cm", .{ .name = "cm", .per_inch = 2.54 } },           .{ "centimeters", .{ .name = "cm", .per_inch = 2.54 } },
    .{ "mm", .{ .name = "mm", .per_inch = 25.4 } },           .{ "millimeters", .{ .name = "mm", .per_inch = 25.4 } },
    .{ "pt", .{ .name = "pt", .per_inch = 72 } },             .{ "points", .{ .name = "pt", .per_inch = 72 } },
    .{ "picas", .{ .name = "pt", .per_inch = 72 } },          .{ "mp", .{ .name = "mp", .per_inch = 72000 } },
    .{ "millipoints", .{ .name = "mp", .per_inch = 72000 } },
};

/// A measurement: its number and unit (inches when none is given).
fn measurement(s: []const u8) struct { value: ?f64, unit: Unit } {
    const t = std.mem.trim(u8, s, " ");
    var i: usize = 0;
    if (i < t.len and (t[i] == '-' or t[i] == '+')) i += 1;
    while (i < t.len and (std.ascii.isDigit(t[i]) or t[i] == '.')) i += 1;
    const num_part = t[0..i];
    const unit_part = std.mem.trim(u8, t[i..], " ");
    var unit: Unit = units[0][1];
    for (units) |u| if (std.ascii.eqlIgnoreCase(unit_part, u[0])) {
        unit = u[1];
    };
    const v: ?f64 = if (num_part.len == 0) null else std.fmt.parseFloat(f64, num_part) catch null;
    return .{ .value = v, .unit = unit };
}

fn fUnitType(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    return .{ .string = measurement(s).unit.name };
}

fn fUnitValue(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const m = measurement(s);
    const v = m.value orelse 0;
    var to = m.unit;
    if (args.len > 1) {
        const want = (try it.str(args[1])) orelse "";
        to = units[0][1];
        for (units) |u| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, want, " "), u[0])) {
            to = u[1];
        };
    }
    return numberValue(v / m.unit.per_inch * to.per_inch);
}

// Strings (positions count Unicode characters)

/// Byte offset of character `n` (clamped to the end).
fn charOffset(s: []const u8, n: usize) usize {
    var i: usize = 0;
    var k: usize = 0;
    while (i < s.len and k < n) : (k += 1) i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    return @min(i, s.len);
}

fn charCount(s: []const u8) usize {
    var i: usize = 0;
    var k: usize = 0;
    while (i < s.len) : (k += 1) i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    return k;
}

fn countArg(it: *Interp, v: Value) Error!usize {
    const x = try it.num(v);
    if (!(x > 0)) return 0;
    return @intFromFloat(@min(@trunc(x), 1e9));
}

fn fAt(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const sub = (try it.str(args[1])) orelse return .null;
    if (sub.len == 0) return numberValue(1);
    // In linear time, whatever the texts (see str.find).
    const i = ustr.find(s, sub, 0) orelse return numberValue(0);
    return numberValue(@floatFromInt(charCount(s[0..i]) + 1));
}

fn fConcat(it: *Interp, args: []const Value) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    var any = false;
    for (args) |v| {
        const s = (try it.str(v)) orelse continue;
        any = true;
        try it.checkLen(out.items.len + s.len);
        try out.appendSlice(it.a, s);
    }
    if (!any) return .null;
    return .{ .string = out.items };
}

fn fLeft(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    return .{ .string = s[0..charOffset(s, try countArg(it, args[1]))] };
}

fn fRight(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const n = try countArg(it, args[1]);
    const total = charCount(s);
    return .{ .string = s[charOffset(s, total -| n)..] };
}

fn fLen(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return numberValue(0);
    return numberValue(@floatFromInt(charCount(s)));
}

fn mapCase(it: *Interp, s: []const u8, upper: bool) Error![]const u8 {
    const out = try it.a.alloc(u8, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (n == 2 and i + 1 < s.len and std.unicode.utf8Decode2(s[i..][0..2].*) catch null != null) {
            // Latin-1 letters: U+00C0-U+00DE <-> U+00E0-U+00FE.
            var cp = std.unicode.utf8Decode2(s[i..][0..2].*) catch unreachable;
            if (upper and cp >= 0xE0 and cp <= 0xFE and cp != 0xF7) cp -= 0x20;
            if (!upper and cp >= 0xC0 and cp <= 0xDE and cp != 0xD7) cp += 0x20;
            _ = std.unicode.utf8Encode(cp, out[i..][0..2]) catch unreachable;
            i += 2;
            continue;
        }
        out[i] = if (upper) std.ascii.toUpper(s[i]) else std.ascii.toLower(s[i]);
        i += 1;
    }
    return out;
}

fn fLower(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    return .{ .string = try mapCase(it, s, false) };
}

fn fUpper(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    return .{ .string = try mapCase(it, s, true) };
}

fn fLtrim(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    return .{ .string = std.mem.trimStart(u8, s, " \t\r\n\x0b\x0c") };
}

fn fRtrim(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    return .{ .string = std.mem.trimEnd(u8, s, " \t\r\n\x0b\x0c") };
}

fn fReplace(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const find = (try it.str(args[1])) orelse "";
    const with = if (args.len > 2) (try it.str(args[2])) orelse "" else "";
    if (find.len == 0) return .{ .string = s };
    // In linear time, whatever the texts (see str.find); the length
    // checked as it grows.
    const finder: ustr.Finder = .init(find);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (finder.next(s, i)) |j| {
        try it.checkLen(out.items.len + (j - i) + with.len);
        try out.appendSlice(it.a, s[i..j]);
        try out.appendSlice(it.a, with);
        try it.chargeBytes(j - i + find.len + with.len);
        i = j + find.len;
    }
    if (i == 0) return .{ .string = s };
    try it.checkLen(out.items.len + s.len - i);
    try out.appendSlice(it.a, s[i..]);
    return .{ .string = out.items };
}

fn fSpace(it: *Interp, args: []const Value) Error!Value {
    const n = try countArg(it, args[0]);
    try it.checkLen(n);
    const out = try it.a.alloc(u8, n);
    @memset(out, ' ');
    return .{ .string = out };
}

fn fStr(it: *Interp, args: []const Value) Error!Value {
    const x = (try numOrNull(it, args[0])) orelse return .null;
    var width: usize = 10;
    var prec: usize = 0;
    if (args.len > 1) width = try countArg(it, args[1]);
    if (args.len > 2) prec = @min(try countArg(it, args[2]), 15);
    try it.checkLen(width);
    if (!std.math.isFinite(x)) return .{ .string = "" };
    var d = picture.Dec.fromFloat(x, 15);
    d.roundFrac(@intCast(prec));
    var buf: [600]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    d.write(&w, prec) catch return .{ .string = "" };
    var text = w.buffered();
    // Exactly `prec` fraction digits.
    if (std.mem.indexOfScalar(u8, text, '.')) |dot| {
        if (prec == 0) text = text[0..dot] else if (text.len - dot - 1 > prec) text = text[0 .. dot + 1 + prec];
    }
    const out = try it.a.alloc(u8, width);
    if (text.len > width) {
        @memset(out, '*');
    } else {
        @memset(out[0 .. width - text.len], ' ');
        @memcpy(out[width - text.len ..], text);
    }
    return .{ .string = out };
}

fn fStuff(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const at_f = try it.num(args[1]);
    const del = try countArg(it, args[2]);
    const ins = if (args.len > 3) (try it.str(args[3])) orelse "" else "";
    const at: usize = if (at_f > 1) @intFromFloat(@min(@trunc(at_f), 1e9)) else 1;
    const total = charCount(s);
    if (at > total + 1) return .{ .string = s };
    const from = charOffset(s, at - 1);
    const to = charOffset(s, at - 1 + del);
    try it.checkLen(s.len + ins.len);
    return .{ .string = try std.mem.concat(it.a, u8, &.{ s[0..from], ins, s[to..] }) };
}

fn fSubstr(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const start_f = try it.num(args[1]);
    const n = try countArg(it, args[2]);
    const start: usize = if (start_f > 1) @intFromFloat(@min(@trunc(start_f), 1e9)) else 1;
    const from = charOffset(s, start - 1);
    const to = from + charOffset(s[from..], n);
    return .{ .string = s[from..to] };
}

fn fUuid(it: *Interp, args: []const Value) Error!Value {
    var dashes = false;
    if (args.len > 0) dashes = (try it.num(args[0])) == 1;
    // Deterministic: the same script gives the same identifiers, so
    // filling a form twice gives the same file.
    it.uuids += 1;
    var h: std.hash.Wyhash = .init(0x7866615f75756964);
    h.update(std.mem.asBytes(&it.uuids));
    const x = h.final();
    var h2: std.hash.Wyhash = .init(x);
    h2.update("uuid");
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], x, .big);
    std.mem.writeInt(u64, bytes[8..16], h2.final(), .big);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    if (!dashes) return .{ .string = try it.a.dupe(u8, &hex) };
    return .{ .string = try std.fmt.allocPrint(it.a, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] }) };
}

fn fFormat(it: *Interp, args: []const Value) Error!Value {
    const pat = (try it.str(args[0])) orelse return .null;
    const v = try it.valueOf(args[1]);
    const loc = picture.locale(null);
    const value: picture.Value = switch (v) {
        .number => |x| .{ .number = x },
        .null, .undefined => .{ .text = "" },
        else => .{ .text = (try it.str(v)) orelse "" },
    };
    return .{ .string = (try picture.format(it.a, pat, value, loc)) orelse "" };
}

fn fParse(it: *Interp, args: []const Value) Error!Value {
    const pat = (try it.str(args[0])) orelse return .null;
    const s = (try it.str(args[1])) orelse return .null;
    const loc = picture.locale(null);
    const out = (try picture.parse(it.a, pat, s, loc)) orelse return .{ .string = "" };
    return .{ .string = out };
}

fn fEncode(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const kind = if (args.len > 1) (try it.str(args[1])) orelse "url" else "url";
    try it.checkLen(s.len * 10);
    var out: std.ArrayList(u8) = .empty;
    if (std.ascii.eqlIgnoreCase(kind, "url")) {
        for (s) |c| {
            if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.!~*'(),;/?:@&=+$#", c) != null) {
                try out.append(it.a, c);
            } else try out.print(it.a, "%{X:0>2}", .{c});
        }
    } else {
        const xml_kind = std.ascii.eqlIgnoreCase(kind, "xml");
        var i: usize = 0;
        while (i < s.len) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            if (n > 1 and i + n <= s.len) {
                const cp = std.unicode.utf8Decode(s[i .. i + n]) catch s[i];
                try out.print(it.a, "&#x{x};", .{cp});
                i += n;
                continue;
            }
            const c = s[i];
            switch (c) {
                '<' => try out.appendSlice(it.a, "&lt;"),
                '>' => try out.appendSlice(it.a, "&gt;"),
                '&' => try out.appendSlice(it.a, "&amp;"),
                '"' => try out.appendSlice(it.a, "&quot;"),
                '\'' => try out.appendSlice(it.a, if (xml_kind) "&apos;" else "&#x27;"),
                else => try out.append(it.a, c),
            }
            i += 1;
        }
    }
    return .{ .string = out.items };
}

const entities = [_]struct { []const u8, u21 }{
    .{ "quot", '"' },    .{ "amp", '&' },     .{ "apos", '\'' },   .{ "lt", '<' },      .{ "gt", '>' },
    .{ "nbsp", 0xA0 },   .{ "iexcl", 0xA1 },  .{ "cent", 0xA2 },   .{ "pound", 0xA3 },  .{ "curren", 0xA4 },
    .{ "yen", 0xA5 },    .{ "brvbar", 0xA6 }, .{ "sect", 0xA7 },   .{ "uml", 0xA8 },    .{ "copy", 0xA9 },
    .{ "ordf", 0xAA },   .{ "laquo", 0xAB },  .{ "not", 0xAC },    .{ "shy", 0xAD },    .{ "reg", 0xAE },
    .{ "macr", 0xAF },   .{ "deg", 0xB0 },    .{ "plusmn", 0xB1 }, .{ "sup2", 0xB2 },   .{ "sup3", 0xB3 },
    .{ "acute", 0xB4 },  .{ "micro", 0xB5 },  .{ "para", 0xB6 },   .{ "middot", 0xB7 }, .{ "cedil", 0xB8 },
    .{ "sup1", 0xB9 },   .{ "ordm", 0xBA },   .{ "raquo", 0xBB },  .{ "frac14", 0xBC }, .{ "frac12", 0xBD },
    .{ "frac34", 0xBE }, .{ "iquest", 0xBF }, .{ "Agrave", 0xC0 }, .{ "Aacute", 0xC1 }, .{ "Acirc", 0xC2 },
    .{ "Atilde", 0xC3 }, .{ "Auml", 0xC4 },   .{ "Aring", 0xC5 },  .{ "AElig", 0xC6 },  .{ "Ccedil", 0xC7 },
    .{ "Egrave", 0xC8 }, .{ "Eacute", 0xC9 }, .{ "Ecirc", 0xCA },  .{ "Euml", 0xCB },   .{ "Igrave", 0xCC },
    .{ "Iacute", 0xCD }, .{ "Icirc", 0xCE },  .{ "Iuml", 0xCF },   .{ "ETH", 0xD0 },    .{ "Ntilde", 0xD1 },
    .{ "Ograve", 0xD2 }, .{ "Oacute", 0xD3 }, .{ "Ocirc", 0xD4 },  .{ "Otilde", 0xD5 }, .{ "Ouml", 0xD6 },
    .{ "times", 0xD7 },  .{ "Oslash", 0xD8 }, .{ "Ugrave", 0xD9 }, .{ "Uacute", 0xDA }, .{ "Ucirc", 0xDB },
    .{ "Uuml", 0xDC },   .{ "Yacute", 0xDD }, .{ "THORN", 0xDE },  .{ "szlig", 0xDF },  .{ "agrave", 0xE0 },
    .{ "aacute", 0xE1 }, .{ "acirc", 0xE2 },  .{ "atilde", 0xE3 }, .{ "auml", 0xE4 },   .{ "aring", 0xE5 },
    .{ "aelig", 0xE6 },  .{ "ccedil", 0xE7 }, .{ "egrave", 0xE8 }, .{ "eacute", 0xE9 }, .{ "ecirc", 0xEA },
    .{ "euml", 0xEB },   .{ "igrave", 0xEC }, .{ "iacute", 0xED }, .{ "icirc", 0xEE },  .{ "iuml", 0xEF },
    .{ "eth", 0xF0 },    .{ "ntilde", 0xF1 }, .{ "ograve", 0xF2 }, .{ "oacute", 0xF3 }, .{ "ocirc", 0xF4 },
    .{ "otilde", 0xF5 }, .{ "ouml", 0xF6 },   .{ "divide", 0xF7 }, .{ "oslash", 0xF8 }, .{ "ugrave", 0xF9 },
    .{ "uacute", 0xFA }, .{ "ucirc", 0xFB },  .{ "uuml", 0xFC },   .{ "yacute", 0xFD }, .{ "thorn", 0xFE },
    .{ "yuml", 0xFF },   .{ "euro", 0x20AC },
};

fn fDecode(it: *Interp, args: []const Value) Error!Value {
    const s = (try it.str(args[0])) orelse return .null;
    const kind = if (args.len > 1) (try it.str(args[1])) orelse "url" else "url";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    if (std.ascii.eqlIgnoreCase(kind, "url")) {
        while (i < s.len) {
            if (s[i] == '%' and i + 2 < s.len + 0 and i + 3 <= s.len) {
                if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                    try out.append(it.a, b);
                    i += 3;
                    continue;
                } else |_| {}
            }
            try out.append(it.a, s[i]);
            i += 1;
        }
        return .{ .string = out.items };
    }
    const html = std.ascii.eqlIgnoreCase(kind, "html");
    while (i < s.len) {
        if (s[i] == '&') if (std.mem.indexOfScalarPos(u8, s, i, ';')) |semi| if (semi - i <= 10) {
            const name = s[i + 1 .. semi];
            var cp: ?u21 = null;
            if (name.len > 1 and name[0] == '#') {
                cp = if (name[1] == 'x' or name[1] == 'X')
                    std.fmt.parseInt(u21, name[2..], 16) catch null
                else
                    std.fmt.parseInt(u21, name[1..], 10) catch null;
            } else for (entities, 0..) |e, k| {
                if (!html and k >= 5) break;
                if (std.mem.eql(u8, e[0], name)) {
                    cp = e[1];
                    break;
                }
            }
            if (cp) |c| {
                var ub: [4]u8 = undefined;
                if (std.unicode.utf8Encode(c, &ub)) |n| {
                    try out.appendSlice(it.a, ub[0..n]);
                    i = semi + 1;
                    continue;
                } else |_| {}
            }
        };
        try out.append(it.a, s[i]);
        i += 1;
    }
    return .{ .string = out.items };
}

const ones = [_][]const u8{ "Zero", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine", "Ten", "Eleven", "Twelve", "Thirteen", "Fourteen", "Fifteen", "Sixteen", "Seventeen", "Eighteen", "Nineteen" };
const tens = [_][]const u8{ "", "", "Twenty", "Thirty", "Forty", "Fifty", "Sixty", "Seventy", "Eighty", "Ninety" };
const scales = [_][]const u8{ "", "Thousand", "Million", "Billion", "Trillion" };

/// English words for 0 <= n < 10^15.
fn words(a: Allocator, n: u64) ![]const u8 {
    if (n == 0) return "Zero";
    var groups: [5]u64 = undefined;
    var x = n;
    for (&groups) |*g| {
        g.* = x % 1000;
        x /= 1000;
    }
    var out: std.ArrayList(u8) = .empty;
    var k: usize = groups.len;
    while (k > 0) {
        k -= 1;
        const g = groups[k];
        if (g == 0) continue;
        if (out.items.len > 0) try out.append(a, ' ');
        if (g >= 100) {
            try out.print(a, "{s} Hundred", .{ones[g / 100]});
            if (g % 100 != 0) try out.append(a, ' ');
        }
        const r = g % 100;
        if (r >= 20) {
            try out.appendSlice(a, tens[r / 10]);
            if (r % 10 != 0) try out.print(a, "-{c}{s}", .{ std.ascii.toLower(ones[r % 10][0]), ones[r % 10][1..] });
        } else if (r > 0) try out.appendSlice(a, ones[r]);
        if (k > 0) try out.print(a, " {s}", .{scales[k]});
    }
    return out.items;
}

fn fWordNum(it: *Interp, args: []const Value) Error!Value {
    const x = (try numOrNull(it, args[0])) orelse return .null;
    var f: f64 = 0;
    if (args.len > 1) f = try it.num(args[1]);
    if (!(x >= 0 and x < 1e15)) return .{ .string = "*" };
    const whole: u64 = @intFromFloat(@trunc(x));
    const w = try words(it.a, whole);
    if (f == 1) return .{ .string = try std.mem.concat(it.a, u8, &.{ w, " Dollars" }) };
    if (f == 2) {
        const cents: u64 = @intFromFloat(@min(99, @round((x - @trunc(x)) * 100)));
        return .{ .string = try std.fmt.allocPrint(it.a, "{s} Dollars And {s} Cents", .{ w, try words(it.a, cents) }) };
    }
    return .{ .string = w };
}

// Tests

const testing = std.testing;

const TestRun = struct {
    arena: std.heap.ArenaAllocator,
    nh: sandbox.NullHost = .{},
    budget: sandbox.Budget = .{},
    d: Diag = .{},

    fn init() TestRun {
        return .{ .arena = .init(testing.allocator) };
    }

    fn deinit(t: *TestRun) void {
        t.arena.deinit();
    }

    fn eval(t: *TestRun, src: []const u8) !Value {
        const a = t.arena.allocator();
        t.d = .{};
        const s = try parse(a, src, &t.d);
        t.budget.begin();
        return run(a, s, t.nh.host(), &t.budget, &t.d);
    }

    fn expectNum(t: *TestRun, want: f64, src: []const u8) !void {
        const v = t.eval(src) catch |err| {
            std.debug.print("{s}: {s} ({s})\n", .{ src, @errorName(err), t.d.message });
            return err;
        };
        if (v != .number) {
            std.debug.print("{s}: not a number: {any}\n", .{ src, v });
            return error.TestExpectedEqual;
        }
        testing.expectApproxEqRel(want, v.number, 1e-9) catch |err| {
            std.debug.print("{s}\n", .{src});
            return err;
        };
    }

    fn expectStr(t: *TestRun, want: []const u8, src: []const u8) !void {
        const v = t.eval(src) catch |err| {
            std.debug.print("{s}: {s} ({s})\n", .{ src, @errorName(err), t.d.message });
            return err;
        };
        const got: []const u8 = switch (v) {
            .string => |s| s,
            .number => |x| try picture.numberText(t.arena.allocator(), x),
            .null => "<null>",
            else => "<other>",
        };
        testing.expectEqualStrings(want, got) catch |err| {
            std.debug.print("{s}\n", .{src});
            return err;
        };
    }

    fn expectNull(t: *TestRun, src: []const u8) !void {
        const v = try t.eval(src);
        testing.expect(v == .null) catch |err| {
            std.debug.print("{s}: {any}\n", .{ src, v });
            return err;
        };
    }

    fn expectError(t: *TestRun, src: []const u8, needle: []const u8) !void {
        if (t.eval(src)) |v| {
            std.debug.print("{s}: expected an error, got {any}\n", .{ src, v });
            return error.TestUnexpectedResult;
        } else |err| {
            if (err != error.ScriptError) return err;
            testing.expect(std.mem.indexOf(u8, t.d.message, needle) != null) catch |e| {
                std.debug.print("{s}: message '{s}'\n", .{ src, t.d.message });
                return e;
            };
        }
    }
};

test "operators and precedence" {
    var t = TestRun.init();
    defer t.deinit();
    try t.expectNum(7, "1 + 2 * 3");
    try t.expectNum(9, "(1 + 2) * 3");
    try t.expectNum(-1, "2 - 3");
    try t.expectNum(2.5, "5 / 2");
    try t.expectNum(1, "1 + 1 == 2");
    try t.expectNum(1, "3 gt 2 and 2 ge 2");
    try t.expectNum(0, "3 lt 2 or 2 ne 2");
    try t.expectNum(1, "1 | 0 & 0");
    try t.expectNum(1, "not 0");
    try t.expectNum(-4, "-(2 + 2)");
    try t.expectNum(1, "\"abc\" < \"abd\"");
    try t.expectNum(1, "\"abc\" == \"abc\"");
    try t.expectNum(1, "\"10\" == 10");
    try t.expectNum(1, "1 <> 2");
    try t.expectNum(5, "2 + \"3\"");
    try t.expectNum(2, "2 + \"abc\"");
    try t.expectNum(12, "\"12abc\" + 0");
    try t.expectNum(0.5, ".5");
    try t.expectNum(1500, "1.5e3");
    try t.expectError("1 / 0", "divide by zero");
}

test "null semantics" {
    var t = TestRun.init();
    defer t.deinit();
    try t.expectNull("null + null");
    try t.expectNum(5, "null + 5");
    try t.expectNum(-5, "null - 5");
    try t.expectNum(0, "null * 5");
    try t.expectNull("-null");
    try t.expectNull("not null");
    try t.expectNull("null and null");
    try t.expectNum(1, "null or 1");
    try t.expectNum(1, "null == null");
    try t.expectNum(1, "null == \"\"");
    try t.expectNum(0, "null == 0");
    try t.expectNum(1, "null <> 0");
    try t.expectNum(0, "null < 1");
    try t.expectNum(0, "null > -1");
    try t.expectNum(1, "null <= null");
    try t.expectNum(0, "null < null");
    try t.expectStr("", "var x\nx");
    try t.expectNull("if (0) then 1 endif");
}

test "control flow, variables and functions" {
    var t = TestRun.init();
    defer t.deinit();
    try t.expectNum(55, "var s = 0\nfor i = 1 upto 10 do s = s + i endfor\ns");
    try t.expectNum(25, "var s = 0 for i = 1 upto 10 step 2 do s = s + i endfor s");
    try t.expectNum(10, "var s = 0\nfor var i = 4 downto 1 do s = s + i endfor\ns");
    try t.expectNum(6, "var s = 0\nforeach v in (1, 2, 3) do s = s + v endfor\ns");
    try t.expectNum(15, "var s = 0 var i = 0 while (i < 10) do i = i + 1 if (i > 5) then break endif s = s + i endwhile s");
    try t.expectNum(25, "var s = 0 for i = 1 upto 10 do if (Mod(i, 2) == 0) then continue endif s = s + i endfor s");
    try t.expectStr("b", "var x = 2\nif (x == 1) then \"a\" elseif (x == 2) then \"b\" else \"c\" endif");
    try t.expectStr("c", "if (0) then \"a\" elseif (0) then \"b\" else \"c\" endif");
    try t.expectNum(120, "func fact(n) do if (n <= 1) then return 1 endif\n n * fact(n - 1) endfunc\nfact(5)");
    try t.expectNum(7, "func add(a, b) do a + b endfunc add(3, 4)");
    try t.expectNum(3, "do var y = 3 y end");
    try t.expectNum(5, "; a comment\nvar a = 5 // another\na");
    try t.expectStr("say \"hi\"", "\"say \"\"hi\"\"\"");
    try t.expectStr("A\u{e9}", "\"\\u0041\\u00e9\"");
    try t.expectError("undefinedName + 1", "not defined");
    try t.expectError("Foo(1)", "unknown function");
    try t.expectError("if (1) then", "syntax error");
    try t.expectError("var x = (1 + ", "syntax error");
    try t.expectError("func f(a) do a endfunc f(1, 2)", "argument");
}

test "Eval" {
    var t = TestRun.init();
    defer t.deinit();
    try t.expectNum(50, "Eval(\"10*3+5*4\")");
    try t.expectNum(7, "var x = 3 Eval(\"x + 4\")");
    try t.expectNum(9, "var x = 3 Eval(\"x = 9\") x");
    try t.expectNum(6, "func f(a) do a * 2 endfunc Eval(\"f(3)\")");
    try t.expectNull("Eval(null)");
    try t.expectError("Eval(\"1 +\")", "Eval:");
    // Eval of itself runs out of calls, not of stack.
    try testing.expectError(error.TooDeep, t.eval("var s = \"Eval(s)\" Eval(s)"));
}

test "refused functions" {
    var t = TestRun.init();
    defer t.deinit();
    try t.expectError("Get(\"http://example.com\")", "not allowed");
    try t.expectError("Post(\"http://example.com\", \"x\")", "not allowed");
    try t.expectError("Put(\"http://example.com\", \"x\")", "not allowed");
}

test "arithmetic functions (XFA spec examples)" {
    var t = TestRun.init();
    defer t.deinit();
    try t.expectNum(1.03, "Abs(1.03)");
    try t.expectNum(1.03, "Abs(-1.03)");
    try t.expectNull("Abs(null)");
    try t.expectNum(0.5, "Avg(0, 32, 5, -35)");
    try t.expectNum(3, "Ceil(2.5875)");
    try t.expectNum(-22, "Ceil(-22.3)");
    try t.expectNum(3, "Count(\"Tony\", \"Blue\", 41)");
    try t.expectNum(2, "Count(1, null, 2)");
    try t.expectNum(21, "Floor(21.3409873)");
    try t.expectNum(-6, "Floor(-5.1)");
    try t.expectNum(97, "Max(234 * 1.5, 97)" ++ " - 254");
    try t.expectNum(-6, "Min(-6, 0, 22)");
    try t.expectNum(2, "Mod(64, -3) + 1");
    try t.expectNum(-1, "Mod(-13, 3)");
    try t.expectNum(-1, "Mod(-13, -3)");
    try t.expectNum(1.2, "Mod(9.6, 2.1)");
    try t.expectNum(12.3898, "Round(12.389764537, 4)");
    try t.expectNum(6.67, "Round(20/3, 2)");
    try t.expectNum(9, "Round(8.9897, \"abc\")");
    try t.expectNum(904195.17, "Round(FV(400, 0.10/12, 30*12), 2)");
    try t.expectNum(9, "Sum(2, 4, 3)");
    try t.expectNull("Sum(null, null)");
}

test "date and time functions (XFA spec examples)" {
    var t = TestRun.init();
    defer t.deinit();
    try t.expectNum(35138, "Date2Num(\"Mar 15, 1996\")");
    try t.expectNum(1, "Date2Num(\"1/1/1900\", \"D/M/YYYY\")");
    try t.expectNum(35138, "Date2Num(\"03/15/96\", \"MM/DD/YY\")");
    try t.expectNum(35277, "Date2Num(\"Aug 1,1996\", \"MMM D,YYYY\")");
    try t.expectNum(35296, "Date2Num(\"96-08-20\", \"YY-MM-DD\", \"fr_FR\")");
    try t.expectNum(29, "Date2Num(\"1/3/00\", \"D/M/YY\") - Date2Num(\"1/2/00\", \"D/M/YY\")");
    try t.expectNum(0, "Date2Num(\"not a date\")");
    try t.expectStr("M/D/YY", "DateFmt(1)");
    try t.expectStr("MMM D, YYYY", "DateFmt()");
    try t.expectStr("EEEE, MMMM D, YYYY", "DateFmt(4)");
    try t.expectNum(1, "IsoDate2Num(\"1900\")");
    try t.expectNum(1, "IsoDate2Num(\"1900-01\")");
    try t.expectNum(1, "IsoDate2Num(\"1900-01-01\")");
    try t.expectNum(35138, "IsoDate2Num(\"19960315T20:20:20\")");
    try t.expectNum(29, "IsoDate2Num(\"2000-03-01\") - IsoDate2Num(\"20000201\")");
    try t.expectNum(1, "IsoTime2Num(\"00:00:00Z\")");
    try t.expectNum(47593001, "IsoTime2Num(\"13:13:13\")");
    try t.expectNum(43993001, "IsoTime2Num(\"19111111T131313+01\")");
    try t.expectStr("01/01/1900", "Num2Date(1, \"DD/MM/YYYY\")");
    try t.expectStr("16-Mar-1996", "Num2Date(35139, \"DD-MMM-YYYY\")");
    try t.expectStr("Jan 1, 1902", "Num2Date(Date2Num(\"Mar 15, 2000\") - Date2Num(\"98-03-15\", \"YY-MM-DD\", \"fr_CA\"))");
    try t.expectStr("00:00:00", "Num2GMTime(1, \"HH:MM:SS\")");
    try t.expectStr("18:13:13 GMT", "Num2GMTime(65593001, \"HH:MM:SS Z\")");
    try t.expectStr("18:13:13", "Num2Time(65593001, \"HH:MM:SS\")");
    try t.expectNum(1, "Time2Num(\"00:00:00 GMT\", \"HH:MM:SS Z\")");
    try t.expectNum(47593001, "Time2Num(\"1:13:13 PM\")");
    try t.expectNum(-3600000, "Time2Num(\"13:13:13 GMT+01:00\", \"HH:MM:SS Z\") - Time2Num(\"13:13:13\", \"HH:MM:SS\")");
    try t.expectStr("h:MM A", "TimeFmt(1)");
    try t.expectStr("h:MM:SS A", "TimeFmt()");
    // The host's clock: 2024-02-29 12:00:00 UTC.
    t.nh.time = 1709208000000;
    try t.expectStr("2024-02-29", "Num2Date(Date(), \"YYYY-MM-DD\")");
    try t.expectStr("12:00:00", "Num2Time(Time(), \"HH:MM:SS\")");
}

test "financial functions (XFA spec examples)" {
    var t = TestRun.init();
    defer t.deinit();
    try t.expectNum(0.08515, "Round(Apr(35000, 269.50, 360), 5)");
    // The specification gives 0.0741 here, which does not repay the loan
    // with 960 a month; 0.0716 does.
    try t.expectNum(960, "Round(Pmt(210000 * 0.75, Apr(210000 * 0.75, 850 + 110, 25 * 26) / 12, 25 * 26), 2)");
    try t.expectNum(116.2767474515, "CTerm(0.02, 1000, 100)");
    try t.expectNum(39.13224648502, "CTerm(0.10, 500000, 12000)");
    try t.expectNum(176.02226044975, "CTerm(0.0275 + 0.0025, 1000000, 55000 * 0.10)");
    try t.expectNum(904195.16991842445, "FV(400, 0.10 / 12, 30 * 12)");
    try t.expectNum(58791.96145535981, "FV(1000, 0.075 / 4, 10 * 4)");
    try t.expectNum(624.8839283142, "IPmt(30000, 0.085, 295.50, 7, 3)");
    try t.expectNum(4694.84, "Round(NPV(0.065, 5000), 2)");
    try t.expectNum(11529.60863329007, "NPV(0.10, 500, 1500, 4000, 10000)");
    try t.expectNum(273.14193838457, "NPV(0.0275 / 12, 50, 60, 40, 100, 25)");
    try t.expectNum(855.17604207164, "Pmt(150000, 0.0475 / 12, 25 * 12)");
    try t.expectNum(3403.82145169876, "Pmt(25000, 0.085, 12)");
    try t.expectNum(261.6160716858, "PPmt(30000, 0.085, 295.50, 7, 3)");
    // The specification's second example (4071.99) does not match its
    // first; the principal and the interest add up to the payments.
    try t.expectNum(12 * 980, "PPmt(160000, 0.0475, 980, 24, 12) + IPmt(160000, 0.0475, 980, 24, 12)");
    try t.expectNum(45580.32799074439, "PV(400, 0.10 / 12, 30 * 12)");
    try t.expectNum(1000 * 40, "Round(PV(1000, 0, 40), 2)");
    try t.expectNum(0.0844717712, "Rate(12000, 8000, 5)");
    try t.expectNum(0.04427378243, "Rate(10000, 0.25 * 5000, 4 * 12)");
    try t.expectNum(3.00477517728, "Term(475, .05, 1500)");
    try t.expectNum(1.97128786369, "Term(2500, 0.0275 + 0.0025, 5000)");
    try t.expectNull("Pmt(null, 0.1, 12)");
}

test "logical and miscellaneous functions (XFA spec examples)" {
    var t = TestRun.init();
    defer t.deinit();
    try t.expectStr("Person", "Choose(3, \"Taxes\", \"Price\", \"Person\", \"Teller\")");
    try t.expectNum(123, "Choose(2, 24, 123, 456, 789)");
    try t.expectStr("F", "Choose(20/3, \"A\", \"B\", \"C\", \"D\", \"E\", \"F\", \"G\", \"H\")");
    try t.expectStr("", "Choose(9, \"A\")");
    try t.expectNum(0, "Exists(\"hello world\")");
    try t.expectNum(0, "Exists(NoSuchObject)");
    try t.expectNum(1, "HasValue(2)");
    try t.expectNum(0, "HasValue(\" \")");
    try t.expectNum(0, "HasValue(null)");
    try t.expectNum(1, "Oneof(\"John\", \"Bill\", \"Gary\", \"Joan\", \"John\", \"Lisa\")");
    try t.expectNum(0, "Oneof(3, 1, 25)");
    try t.expectNum(1, "Oneof(3, 1, 3)");
    try t.expectNum(1, "Within(\"C\", \"A\", \"D\")");
    try t.expectNum(1, "Within(1.5, 0, 2)");
    try t.expectNum(0, "Within(-1, 0, 2)");
    try t.expectNull("Within(null, 0, 2)");
    try t.expectNull("Null()");
    try t.expectStr("in", "UnitType(\"36 in\")");
    try t.expectStr("cm", "UnitType(\"2.54centimeters\")");
    try t.expectStr("pt", "UnitType(\"picas\")");
    try t.expectStr("cm", "UnitType(\"2.cm\")");
    try t.expectStr("in", "UnitType(\"kilometers\")");
    try t.expectNum(2, "UnitValue(\"2in\")");
    try t.expectNum(5.08, "UnitValue(\"2in\", \"cm\")");
    try t.expectNum(432, "UnitValue(\"6\", \"pt\")");
    try t.expectNum(0.1464566929, "Round(UnitValue(\"3.72mm\", \"in\"), 10)");
    try t.expectNum(2, "UnitValue(\"5.08cm\", \"kilograms\")");
}

test "string functions (XFA spec examples)" {
    var t = TestRun.init();
    defer t.deinit();
    try t.expectNum(1, "At(\"ABCDEFGH\", \"AB\")");
    try t.expectNum(6, "At(\"ABCDEFGH\", \"F\")");
    try t.expectNum(0, "At(\"ABCDEFGH\", \"Z\")");
    try t.expectStr("ABCDEF", "Concat(\"ABC\", \"DEF\")");
    try t.expectStr("Tony Blue", "Concat(\"Tony\", Space(1), \"Blue\")");
    try t.expectStr("You owe One Thousand One Hundred Fifty-four Dollars And Sixty-seven Cents.", "Concat(\"You owe \", WordNum(1154.67, 2), \".\")");
    try t.expectStr("ab", "Concat(\"a\", null, \"b\")");
    try t.expectNull("Concat(null, null)");
    try t.expectStr("\u{c6}\u{c1}\u{c2}\u{c1}\u{c2}", "Decode(\"&AElig;&Aacute;&Acirc;&Aacute;&Acirc;\", \"html\")");
    try t.expectStr("~!@#$%%^&*()_+|`{\"}[]<>?,./;':", "Decode(\"~!@#$%%^&amp;*()_+|`{&quot;}[]&lt;&gt;?,./;&apos;:\", \"xml\")");
    try t.expectStr("\"hello, world!\"", "Decode(\"%22hello,%20world!%22\", \"url\")");
    try t.expectStr("%22hello,%20world!%22", "Encode(\"\"\"hello, world!\"\"\", \"url\")");
    try t.expectStr("&#xc1;&#xc2;&#xc3;&#xc4;&#xc5;&#xc6;", "Encode(\"\\u00C1\\u00C2\\u00C3\\u00C4\\u00C5\\u00C6\", \"html\")");
    try t.expectStr("Sep 1, 2002", "Format(\"MMM D, YYYY\", \"20020901\")");
    try t.expectStr("$1,234,567.89", "Format(\"$9,999,999.99\", 1234567.89)");
    try t.expectStr("ABC", "Left(\"ABCDEFGH\", 3)");
    try t.expectStr("", "Left(\"ABC\", 0)");
    try t.expectNum(8, "Len(\"ABCDEFGH\")");
    try t.expectNum(5, "Len(4.532)");
    try t.expectNum(3, "Len(\"\\u00e9t\\u00e9\")");
    try t.expectStr("abc", "Lower(\"ABC\")");
    try t.expectStr("21 main st.", "Lower(\"21 Main St.\")");
    try t.expectStr("\u{e9}t\u{e9}", "Lower(\"\\u00C9T\\u00C9\")");
    try t.expectStr("Main Street", "Ltrim(\"   Main Street\")");
    try t.expectStr("2002-09-01", "Parse(\"MMM D, YYYY\", \"Sep 1, 2002\")");
    try t.expectStr("1234567.89", "Parse(\"$9,999,999.99\", \"$1,234,567.89\")");
    try t.expectStr("Bobmy Bobpson", "Replace(\"Tommy Tompson\", \"Tom\", \"Bob\")");
    try t.expectStr("utomobile", "Replace(\"automobile\", \"a\")");
    try t.expectStr("GH", "Right(\"ABCDEFGH\", 2)");
    try t.expectStr("Main Street", "Rtrim(\"Main Street   \")");
    try t.expectStr("     ", "Space(5)");
    try t.expectStr("         2", "Str(2.456)");
    try t.expectStr("4.5320", "Str(4.532, 6, 4)");
    try t.expectStr(" 234", "Str(234.458, 4)");
    try t.expectStr("****", "Str(31.2345, 4, 2)");
    try t.expectStr("TCAA", "Stuff(\"TCCP\", 3, 2, \"AA\")");
    try t.expectStr("ABCFGH", "Stuff(\"ABCDEFGH\", 4, 2)");
    try t.expectStr("cc:members-list@myweb.com", "Stuff(\"members-list@myweb.com\", 0, 0, \"cc:\")");
    try t.expectStr("CDEF", "Substr(\"ABCDEFG\", 3, 4)");
    try t.expectStr("2", "Substr(3214, 2, 1)");
    try t.expectStr("Water", "Substr(\"21 Waterloo St.\", 4, 5)");
    try t.expectStr("ABC", "Upper(\"abc\")");
    try t.expectStr("One Hundred Twenty-three", "WordNum(123.45)");
    try t.expectStr("One Hundred Twenty-three Dollars", "WordNum(123.45, 1)");
    try t.expectStr("Forty-three Dollars And Zero Cents", "WordNum(43, 2)");
    try t.expectStr("*", "WordNum(-5)");
    try t.expectNull("Upper(null)");
    try t.expectNum(0, "Len(null)");
    const with = try t.eval("Uuid(1)");
    try testing.expectEqual(@as(usize, 36), with.string.len);
    try testing.expectEqual(@as(u8, '4'), with.string[14]);
    const plain = try t.eval("Uuid()");
    try testing.expectEqual(@as(usize, 32), plain.string.len);
}

test "text functions take linear time, and their work is counted" {
    var t = TestRun.init();
    defer t.deinit();
    t.budget.limits.steps_per_run = 2_000_000;
    // A search that once took the needle's length for each place.
    try t.expectNum(948001, "At(Concat(Space(1048000), \"b\"), Concat(Space(100000), \"b\"))");
    try t.expectNum(0, "At(Space(1048000), Concat(Space(100000), \"b\"))");
    try t.expectNum(1048000, "Len(Replace(Space(1048000), Concat(Space(100000), \"b\"), \"x\"))");
    try t.expectStr("xbxbx", "Replace(\"xaaxaax\", \"aa\", \"b\")");
    try t.expectStr("b-b-", "Replace(\"aaaa\", \"aa\", \"b-\")");
    try t.expectError("Replace(Space(1000000), \" \", Space(10))", "too long");
    // Many passes over a long text: the budget ends them.
    try testing.expectError(error.StepLimit, t.eval("var a = Space(1000000) var b = Space(1000000) var n = 0 while (n < 5000) do if (a == b) then n = n + 1 endif endwhile n"));
    try testing.expectError(error.StepLimit, t.eval("var a = Concat(Space(1000000), \"1\") var n = 0 while (n < 5000) do n = n + Len(a) * 0 + 1 + a * 0 endwhile n"));
    // Many variables and functions: found by name.
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    for (0..300) |i| try src.print(testing.allocator, "var v{d} = {d}\nfunc f{d}(x) do x + {d} endfunc\n", .{ i, i, i, i });
    try src.appendSlice(testing.allocator, "var v5 = 50\nv0 + v5 + v299 + f150(1) + f299(v1)");
    try t.expectNum(0 + 50 + 299 + 151 + 300, src.items);
    // A name longer than any a form needs is refused.
    src.clearRetainingCapacity();
    try src.appendSlice(testing.allocator, "var ");
    try src.appendNTimes(testing.allocator, 'v', 300);
    try src.appendSlice(testing.allocator, " = 1");
    try t.expectError(src.items, "too long");
}

test "budgets stop hostile scripts" {
    var t = TestRun.init();
    defer t.deinit();
    t.budget.limits.steps_per_run = 100_000;
    try testing.expectError(error.StepLimit, t.eval("while (1) do endwhile"));
    try testing.expectError(error.StepLimit, t.eval("for i = 1 upto 1e12 do endfor"));
    try testing.expectError(error.TooDeep, t.eval("func f(n) do f(n + 1) endfunc f(1)"));
    t.budget.limits.steps_per_run = 10_000_000;
    try t.expectError("var s = \"x\" while (1) do s = Concat(s, s) endwhile", "too long");
    try t.expectError("Space(1e12)", "too long");
    // Nesting that would exhaust the parser's stack.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    for (0..100_000) |_| try deep.append(testing.allocator, '(');
    try t.expectError(deep.items, "nests too deeply");
    deep.clearRetainingCapacity();
    for (0..100_000) |_| try deep.appendSlice(testing.allocator, "-");
    try deep.append(testing.allocator, '1');
    try t.expectError(deep.items, "nests too deeply");
    deep.clearRetainingCapacity();
    for (0..10_000) |_| try deep.appendSlice(testing.allocator, "if (1) then ");
    try t.expectError(deep.items, "nests too deeply");
}
