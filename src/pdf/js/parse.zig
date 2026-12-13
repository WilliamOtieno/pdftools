//! The parser of the JavaScript interpreter: the script goal of
//! ECMAScript 2015 (classes, super and new.target, arrow functions,
//! template literals, let and const, for-of, default, rest and spread,
//! destructuring, computed and shorthand properties and methods,
//! generators) with the early errors of the specification. Modules are
//! not a goal of form scripts: import and export are syntax errors.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sandbox = @import("../sandbox.zig");
const ast = @import("ast.zig");
const lex = @import("lex.zig");
const num = @import("num.zig");
const regex = @import("regex.zig");
const ustr = @import("str.zig");

const Diag = sandbox.Diag;
const Tag = lex.Tag;
const Token = lex.Token;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Func = ast.Func;
const Pattern = ast.Pattern;
const LexName = ast.LexName;

/// Longest script text parsed.
pub const max_source = 1 << 18;
/// Deepest nesting of the source.
const max_nesting = 200;

/// TooDeep: the native stack ran short (with a budget only).
pub const Error = error{ ScriptError, OutOfMemory, TooDeep };

pub const Options = struct {
    /// Code that starts strict (eval in strict code).
    strict: bool = false,
    /// Eval code: no `return`.
    eval: bool = false,
    /// Checks the native stack while parsing (parsing during a run).
    budget: ?*const sandbox.Budget = null,
    /// Eval code in a method (`super.x`), a derived constructor
    /// (`super()`) or a function (`new.target`).
    super_prop: bool = false,
    super_call: bool = false,
    new_target: bool = false,
    /// Keep every function made in Script.funcs (see there).
    name_funcs: bool = false,
};

const Label = struct { name: []const u8, loop: bool };

/// The names of a list by content, once there are more than a few: a
/// scan of the list for each name declared would take time in proportion
/// to the square of their number (a script may declare tens of
/// thousands). The list only grows; what was added since is indexed when
/// next asked.
const NameIndex = struct {
    map: std.StringHashMapUnmanaged(u32) = .empty,
    /// The first `n` of the list are indexed.
    n: u32 = 0,

    const scan_max = 8;

    fn nameOf(x: anytype) []const u8 {
        return if (@TypeOf(x) == LexName) x.name else x;
    }

    /// The position of the first of `list` named `name`.
    fn find(ix: *NameIndex, a: Allocator, list: anytype, name: []const u8) Error!?usize {
        if (list.len <= scan_max) {
            for (list, 0..) |x, i| if (std.mem.eql(u8, nameOf(x), name)) return i;
            return null;
        }
        while (ix.n < list.len) : (ix.n += 1) {
            const gop = try ix.map.getOrPut(a, nameOf(list[ix.n]));
            if (!gop.found_existing) gop.value_ptr.* = ix.n;
        }
        return if (ix.map.get(name)) |k| k else null;
    }
};

const FnCtx = struct {
    parent: ?*FnCtx,
    strict: bool,
    arrow: bool = false,
    is_fn: bool,
    vars: std.ArrayList([]const u8) = .empty,
    vars_ix: NameIndex = .{},
    params_ix: NameIndex = .{},
    funcs: std.ArrayList(*Func) = .empty,
    uses_args: bool = false,
    has_eval: bool = false,
    labels: std.ArrayList(Label) = .empty,
    breakable: u32 = 0,
    loops: u32 = 0,
    top: *BlockCtx,
    params: []const []const u8 = &.{},
    /// `yield` is an operator here, not a name: the parameters and body
    /// of a generator, and the parameters of an arrow function there.
    yield_kw: bool = false,
    /// ... and an error as an operator too (parameters).
    no_yield: bool = false,
    /// `super.x` is allowed (methods and what is inside them), `super()`
    /// (derived constructors), `new.target` (functions).
    super_prop: bool = false,
    super_call: bool = false,
    new_target: bool = false,
};

const BlockCtx = struct {
    parent: ?*BlockCtx,
    lex: std.ArrayList(LexName) = .empty,
    lex_ix: NameIndex = .{},
    funcs: std.ArrayList(*Func) = .empty,
    /// var names declared in this block or blocks inside it.
    vars: std.ArrayList([]const u8) = .empty,
    vars_ix: NameIndex = .{},
    catch_ix: NameIndex = .{},
    /// The body of a function or the script.
    top: bool = false,
    /// The parameter of a catch block (whose own block this is).
    catch_names: []const []const u8 = &.{},
    catch_simple: bool = true,
};

pub const Parser = struct {
    a: Allocator,
    lx: lex.Lexer,
    tok: Token,
    /// The end of the previous token.
    prev_end: u32 = 0,
    prev_line: u32 = 1,
    d: *Diag,
    depth: usize = 0,
    budget: ?*const sandbox.Budget,
    fc: *FnCtx,
    bc: *BlockCtx,
    /// Object literals with `{a = 1}` not yet used as a pattern.
    cover_init: u32 = 0,
    /// The functions made, in order (Options.name_funcs).
    funcs: ?std.ArrayList(*Func) = null,
    /// A tagged template was met (Script.tagged).
    tagged: bool = false,
    /// What the last cover-only construct was.
    cover_msg: []const u8 = "invalid shorthand property initializer",
    /// The constructor about to be parsed is a derived class's.
    derived_ctor: bool = false,

    // Tokens

    fn advance(p: *Parser) Error!void {
        p.prev_end = p.tok.end;
        p.prev_line = p.tok.line;
        p.tok = p.lx.next() catch |e| return p.lexError(e);
    }

    fn lexError(p: *Parser, e: Error) Error {
        if (e == error.OutOfMemory) return e;
        return p.failAt(p.lx.err_line, p.lx.msg);
    }

    const Saved = struct { lx: lex.Lexer.State, tok: Token, prev_end: u32, prev_line: u32, cover: u32 };

    fn save(p: *const Parser) Saved {
        return .{ .lx = p.lx.save(), .tok = p.tok, .prev_end = p.prev_end, .prev_line = p.prev_line, .cover = p.cover_init };
    }

    fn restore(p: *Parser, s: Saved) void {
        p.lx.restore(s.lx);
        p.tok = s.tok;
        p.prev_end = s.prev_end;
        p.prev_line = s.prev_line;
        p.cover_init = s.cover;
    }

    /// The token after the current one.
    fn peek2(p: *Parser) Error!Token {
        const s = p.lx.save();
        defer p.lx.restore(s);
        return p.lx.next() catch |e| return p.lexError(e);
    }

    fn is(p: *const Parser, tag: Tag) bool {
        return p.tok.tag == tag;
    }

    fn isName(p: *const Parser, name: []const u8) bool {
        return p.tok.tag == .ident and !p.tok.escaped and std.mem.eql(u8, p.tok.name(), name);
    }

    fn eat(p: *Parser, tag: Tag) Error!bool {
        if (p.tok.tag != tag) return false;
        try p.advance();
        return true;
    }

    fn expect(p: *Parser, tag: Tag, what: []const u8) Error!Token {
        if (p.tok.tag != tag) return p.err(what);
        const t = p.tok;
        try p.advance();
        return t;
    }

    fn failAt(p: *Parser, line: u32, msg: []const u8) Error {
        p.d.message = msg;
        p.d.line = line;
        return error.ScriptError;
    }

    fn fail(p: *Parser, comptime f: []const u8, args: anytype) Error {
        const msg = try std.fmt.allocPrint(p.a, "syntax error: " ++ f, args);
        return p.failAt(p.tok.line, msg);
    }

    fn err(p: *Parser, what: []const u8) Error {
        const t = p.tok;
        const found: []const u8 = switch (t.tag) {
            .eof => "end of script",
            .str => "a string",
            .num => "a number",
            .template_full, .template_head => "a template",
            else => p.lx.src[t.start..t.end],
        };
        return p.fail("expected {s}, found {s}", .{ what, found[0..@min(found.len, 40)] });
    }

    fn enter(p: *Parser) Error!void {
        p.depth += 1;
        if (p.depth > max_nesting) return p.failAt(p.tok.line, "the script nests too deeply");
        if (p.budget) |b| b.checkStack() catch {
            p.d.message = "the script nests too deeply";
            p.d.line = p.tok.line;
            return error.TooDeep;
        };
    }

    fn leave(p: *Parser) void {
        p.depth -= 1;
    }

    fn newExpr(p: *Parser, line: u32, data: Expr.Data) Error!*Expr {
        const e = try p.a.create(Expr);
        e.* = .{ .line = line, .data = data };
        return e;
    }

    fn newStmt(p: *Parser, line: u32, data: Stmt.Data) Error!*Stmt {
        const s = try p.a.create(Stmt);
        s.* = .{ .line = line, .data = data };
        return s;
    }

    fn newPat(p: *Parser, v: Pattern) Error!*Pattern {
        const x = try p.a.create(Pattern);
        x.* = v;
        return x;
    }

    /// End of a statement: `;`, or one inserted before `}`, the end, or
    /// a token on a new line.
    fn semicolon(p: *Parser) Error!void {
        if (try p.eat(.semi)) return;
        if (p.tok.tag == .rbrace or p.tok.tag == .eof or p.tok.nl) return;
        return p.err(";");
    }

    // Names

    fn strict(p: *const Parser) bool {
        return p.fc.strict;
    }

    /// Check a name used as an identifier reference or binding.
    fn checkIdent(p: *Parser, name: []const u8, line: u32) Error!void {
        return p.checkIdentIn(name, line, p.fc.yield_kw);
    }

    /// `yield_kw`: in a generator, where `yield` is no name.
    fn checkIdentIn(p: *Parser, name: []const u8, line: u32, yield_kw: bool) Error!void {
        if (lex.keyword(name)) |_| return p.failAt(line, try std.fmt.allocPrint(p.a, "syntax error: '{s}' is a reserved word", .{name}));
        if (p.strict() and lex.strictReserved(name)) return p.failAt(line, try std.fmt.allocPrint(p.a, "syntax error: '{s}' is reserved in strict mode", .{name}));
        if (yield_kw and std.mem.eql(u8, name, "yield")) return p.failAt(line, "syntax error: 'yield' is reserved in a generator");
    }

    fn checkBinding(p: *Parser, name: []const u8, line: u32) Error!void {
        try p.checkIdent(name, line);
        if (p.strict() and (std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "arguments")))
            return p.failAt(line, try std.fmt.allocPrint(p.a, "syntax error: '{s}' cannot be bound in strict mode", .{name}));
    }

    /// An identifier token as a name (not a keyword).
    fn identName(p: *Parser) Error![]const u8 {
        if (p.tok.tag != .ident) return p.err("a name");
        const name = p.tok.name();
        try p.checkIdent(name, p.tok.line);
        try p.advance();
        return name;
    }

    fn noteName(p: *Parser, name: []const u8) void {
        if (std.mem.eql(u8, name, "arguments")) p.fc.uses_args = true;
    }

    // Declarations and scopes

    // (A name declared twice in one list has the same kind each time,
    // and in a block a function's generator flag too: the first one met
    // stands for them all.)

    fn declareVar(p: *Parser, name: []const u8, line: u32) Error!void {
        var b: ?*BlockCtx = p.bc;
        while (b) |x| : (b = x.parent) {
            if (try x.lex_ix.find(p.a, x.lex.items, name)) |k| {
                if (!(x.top and x.lex.items[k].kind == .func))
                    return p.failAt(line, try std.fmt.allocPrint(p.a, "syntax error: redeclaration of '{s}'", .{name}));
            }
            if (!x.catch_simple and try x.catch_ix.find(p.a, x.catch_names, name) != null)
                return p.failAt(line, try std.fmt.allocPrint(p.a, "syntax error: redeclaration of '{s}'", .{name}));
            if (try x.vars_ix.find(p.a, x.vars.items, name) == null) try x.vars.append(p.a, name);
            if (x.top) break;
        }
        try p.addVar(name);
    }

    /// A var of the function (once).
    fn addVar(p: *Parser, name: []const u8) Error!void {
        if (try p.fc.vars_ix.find(p.a, p.fc.vars.items, name) != null) return;
        try p.fc.vars.append(p.a, name);
    }

    fn declareLex(p: *Parser, name: []const u8, kind: ast.LexKind, line: u32) Error!void {
        return p.declareLexGen(name, kind, line, false);
    }

    fn declareLexGen(p: *Parser, name: []const u8, kind: ast.LexKind, line: u32, generator: bool) Error!void {
        const b = p.bc;
        if (kind != .func and std.mem.eql(u8, name, "let")) return p.failAt(line, "syntax error: 'let' cannot be a lexically bound name");
        if (try b.lex_ix.find(p.a, b.lex.items, name)) |k| {
            const l = b.lex.items[k];
            // Annex B: duplicate function declarations in sloppy blocks
            // (not generators).
            const twice_ok = b.top or (!p.strict() and !generator and !l.generator);
            if (!(kind == .func and l.kind == .func and twice_ok))
                return p.failAt(line, try std.fmt.allocPrint(p.a, "syntax error: redeclaration of '{s}'", .{name}));
        }
        if (try b.vars_ix.find(p.a, b.vars.items, name) != null) {
            if (!(b.top and kind == .func))
                return p.failAt(line, try std.fmt.allocPrint(p.a, "syntax error: redeclaration of '{s}'", .{name}));
        }
        if (try b.catch_ix.find(p.a, b.catch_names, name) != null)
            return p.failAt(line, try std.fmt.allocPrint(p.a, "syntax error: redeclaration of '{s}'", .{name}));
        if (b.top and kind != .func and try p.fc.params_ix.find(p.a, p.fc.params, name) != null)
            return p.failAt(line, try std.fmt.allocPrint(p.a, "syntax error: redeclaration of '{s}'", .{name}));
        try b.lex.append(p.a, .{ .name = name, .kind = kind, .generator = generator });
    }

    fn pushBlock(p: *Parser) Error!*BlockCtx {
        const b = try p.a.create(BlockCtx);
        b.* = .{ .parent = p.bc };
        p.bc = b;
        return b;
    }

    fn popBlock(p: *Parser, b: *BlockCtx) Error!?*const ast.Scope {
        p.bc = b.parent.?;
        if (b.lex.items.len == 0 and b.funcs.items.len == 0) return null;
        const s = try p.a.create(ast.Scope);
        s.* = .{ .names = b.lex.items, .funcs = b.funcs.items };
        return s;
    }

    // Statements

    fn statementList(p: *Parser, end: Tag) Error!std.ArrayList(*Stmt) {
        var out: std.ArrayList(*Stmt) = .empty;
        while (p.tok.tag != end and p.tok.tag != .eof) try out.append(p.a, try p.statementItem());
        return out;
    }

    /// A statement or a declaration.
    fn statementItem(p: *Parser) Error!*Stmt {
        switch (p.tok.tag) {
            .kw_function => return p.functionDeclaration(false),
            .kw_const => return p.lexicalDeclaration(),
            .ident => if (p.isName("let") and try p.letStartsDeclaration()) return p.lexicalDeclaration(),
            .kw_class => return p.classDeclaration(),
            else => {},
        }
        return p.statement(&.{});
    }

    fn classDeclaration(p: *Parser) Error!*Stmt {
        const t = p.tok;
        try p.advance();
        if (p.tok.tag != .ident) return p.err("a class name");
        const name = p.tok.name();
        try p.checkClassName(name, p.tok.line);
        try p.advance();
        try p.declareLex(name, .class, t.line);
        return p.newStmt(t.line, .{ .class_ = try p.classTail(t, name) });
    }

    /// A class's name binds in strict code.
    fn checkClassName(p: *Parser, name: []const u8, line: u32) Error!void {
        const was = p.fc.strict;
        p.fc.strict = true;
        defer p.fc.strict = was;
        try p.checkBinding(name, line);
    }

    /// The heritage and body of a class (after its name), all strict.
    fn classTail(p: *Parser, t: Token, name: ?[]const u8) Error!*const ast.Class {
        const was_strict = p.fc.strict;
        p.fc.strict = true;
        defer p.fc.strict = was_strict;
        var heritage: ?*Expr = null;
        if (try p.eat(.kw_extends)) {
            const before = p.cover_init;
            var e = if (p.tok.tag == .kw_new) try p.newExpression() else try p.primary();
            e = try p.callTail(e, true, before);
            try p.checkCoverSince(before);
            heritage = e;
        }
        _ = try p.expect(.lbrace, "{");
        var members: std.ArrayList(ast.Class.Member) = .empty;
        var ctor: ?*Func = null;
        while (p.tok.tag != .rbrace) {
            if (try p.eat(.semi)) continue;
            var static = false;
            if (p.tok.tag == .ident and !p.tok.escaped and std.mem.eql(u8, p.tok.name(), "static") and (try p.peek2()).tag != .lparen) {
                try p.advance();
                static = true;
            }
            const kt = p.tok;
            var kind: ast.PropKind = .init;
            var generator = false;
            if (kt.tag == .ident and !kt.escaped and (std.mem.eql(u8, kt.name(), "get") or std.mem.eql(u8, kt.name(), "set")) and (try p.peek2()).tag != .lparen) {
                try p.advance();
                kind = if (std.mem.eql(u8, kt.name(), "get")) .get else .set;
            } else if (kt.tag == .star) {
                try p.advance();
                generator = true;
            }
            const key = try p.propertyName();
            if (p.tok.tag != .lparen) return p.err("(");
            if (!static and key == .name and std.mem.eql(u8, key.name, "constructor")) {
                if (kind != .init or generator) return p.fail("a class constructor that is an accessor or a generator", .{});
                if (ctor != null) return p.fail("a second class constructor", .{});
                p.derived_ctor = heritage != null;
                const f = p.functionRest(kt.start, kt.line, name, .ctor, false, false) catch |e| {
                    p.derived_ctor = false;
                    return e;
                };
                p.derived_ctor = false;
                f.derived = heritage != null;
                ctor = f;
                continue;
            }
            if (static and key == .name and std.mem.eql(u8, key.name, "prototype")) return p.fail("a static method named prototype", .{});
            const fkind: ast.FuncKind = switch (kind) {
                .get => .getter,
                .set => .setter,
                else => .method,
            };
            const f = try p.functionRest(kt.start, kt.line, keyName(key), fkind, false, generator);
            try members.append(p.a, .{ .key = key, .static = static, .kind = kind, .f = f });
        }
        const close = try p.expect(.rbrace, "}");
        const src = p.lx.src[t.start..close.end];
        const f = ctor orelse blk: {
            const d = try p.a.create(Func);
            // Named like the functions written (Options.name_funcs).
            if (p.funcs) |*list| try list.append(p.a, d);
            d.* = .{ .name = name, .kind = .ctor, .params = &.{}, .body = &.{}, .strict = true, .simple = true, .param_names = &.{}, .vars = &.{}, .funcs = &.{}, .lex = &.{}, .uses_args = false, .has_eval = false, .line = t.line, .src = src, .length = 0, .derived = heritage != null, .implicit = true };
            break :blk d;
        };
        f.src = src;
        const c = try p.a.create(ast.Class);
        c.* = .{ .name = name, .heritage = heritage, .ctor = f, .members = try members.toOwnedSlice(p.a), .line = t.line };
        return c;
    }

    fn letStartsDeclaration(p: *Parser) Error!bool {
        const n = try p.peek2();
        if (n.tag == .lbracket or n.tag == .lbrace) return true;
        if (n.tag == .ident) return true;
        // `let yield`, `let let` ... are errors reported by the declaration.
        return p.strict() and n.tag != .assign and n.tag != .dot and n.tag != .lparen and n.tag != .semi;
    }

    fn lexicalDeclaration(p: *Parser) Error!*Stmt {
        const s = try p.varDeclaration(false);
        try p.semicolon();
        return s;
    }

    fn statement(p: *Parser, labels: []const []const u8) Error!*Stmt {
        try p.enter();
        defer p.leave();
        const t = p.tok;
        switch (t.tag) {
            .lbrace => return p.blockStatement(),
            .semi => {
                try p.advance();
                return p.newStmt(t.line, .empty);
            },
            .kw_var => {
                const s = try p.varDeclaration(false);
                try p.semicolon();
                return s;
            },
            .kw_if => {
                try p.advance();
                _ = try p.expect(.lparen, "(");
                const cond = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                const yes = try p.subStatement(true);
                var no: ?*Stmt = null;
                if (try p.eat(.kw_else)) no = try p.subStatement(true);
                return p.newStmt(t.line, .{ .if_ = .{ .t = cond, .y = yes, .n = no } });
            },
            .kw_for => return p.forStatement(labels),
            .kw_while => {
                try p.advance();
                _ = try p.expect(.lparen, "(");
                const cond = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                const body = try p.loopBody();
                return p.newStmt(t.line, .{ .while_ = .{ .t = cond, .body = body, .labels = labels } });
            },
            .kw_do => {
                try p.advance();
                const body = try p.loopBody();
                _ = try p.expect(.kw_while, "while");
                _ = try p.expect(.lparen, "(");
                const cond = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                _ = try p.eat(.semi);
                return p.newStmt(t.line, .{ .do_while = .{ .body = body, .t = cond, .labels = labels } });
            },
            .kw_break, .kw_continue => {
                try p.advance();
                const brk = t.tag == .kw_break;
                var label: ?[]const u8 = null;
                if (p.tok.tag == .ident and !p.tok.nl) {
                    const name = p.tok.name();
                    var found: ?Label = null;
                    for (p.fc.labels.items) |l| if (std.mem.eql(u8, l.name, name)) {
                        found = l;
                    };
                    const l = found orelse return p.fail("undefined label '{s}'", .{name});
                    if (!brk and !l.loop) return p.fail("'{s}' does not label a loop", .{name});
                    label = name;
                    try p.advance();
                } else if (brk and p.fc.breakable == 0) {
                    return p.fail("break outside a loop or switch", .{});
                } else if (!brk and p.fc.loops == 0) return p.fail("continue outside a loop", .{});
                try p.semicolon();
                return p.newStmt(t.line, if (brk) .{ .break_ = label } else .{ .continue_ = label });
            },
            .kw_return => {
                if (!p.fc.is_fn) return p.fail("return outside a function", .{});
                try p.advance();
                var v: ?*Expr = null;
                if (!p.tok.nl and p.tok.tag != .semi and p.tok.tag != .rbrace and p.tok.tag != .eof) v = try p.expression(false);
                try p.semicolon();
                return p.newStmt(t.line, .{ .return_ = v });
            },
            .kw_throw => {
                try p.advance();
                if (p.tok.nl) return p.fail("a line break after throw", .{});
                const v = try p.expression(false);
                try p.semicolon();
                return p.newStmt(t.line, .{ .throw_ = v });
            },
            .kw_try => return p.tryStatement(),
            .kw_switch => return p.switchStatement(labels),
            .kw_with => {
                if (p.strict()) return p.fail("with in strict mode", .{});
                try p.advance();
                _ = try p.expect(.lparen, "(");
                const obj = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                const body = try p.subStatement(false);
                return p.newStmt(t.line, .{ .with = .{ .obj = obj, .body = body } });
            },
            .kw_debugger => {
                try p.advance();
                try p.semicolon();
                return p.newStmt(t.line, .debugger);
            },
            .kw_function => return p.fail("a function declaration here", .{}),
            .kw_class, .kw_const => return p.fail("a declaration here", .{}),
            .kw_enum, .kw_export, .kw_import, .kw_extends => return p.fail("'{s}' is reserved", .{p.lx.src[t.start..t.end]}),
            .ident => {
                if (p.isName("let")) {
                    const n = try p.peek2();
                    if (n.tag == .lbracket) return p.fail("a lexical declaration here", .{});
                    if (n.tag == .ident or n.tag == .lbrace) {
                        if (!n.nl or p.strict()) return p.fail("a lexical declaration here", .{});
                    }
                }
                const n = try p.peek2();
                if (n.tag == .colon) return p.labelled(labels);
            },
            else => {},
        }
        const e = try p.expression(false);
        try p.semicolon();
        return p.newStmt(t.line, .{ .expr = e });
    }

    /// The body of if/else, with/labels: a statement; in sloppy code a
    /// function declaration too (as if in a block, Annex B).
    fn subStatement(p: *Parser, allow_fn: bool) Error!*Stmt {
        if (p.tok.tag == .kw_function and allow_fn and !p.strict()) {
            if ((try p.peek2()).tag == .star) return p.fail("a generator declaration here", .{});
            const line = p.tok.line;
            const b = try p.pushBlock();
            const s = try p.functionDeclaration(false);
            const scope = try p.popBlock(b);
            const body = try p.a.alloc(*Stmt, 1);
            body[0] = s;
            return p.newStmt(line, .{ .block = .{ .body = body, .scope = scope } });
        }
        return p.notLabelledFunction(try p.statement(&.{}));
    }

    fn loopBody(p: *Parser) Error!*Stmt {
        p.fc.loops += 1;
        p.fc.breakable += 1;
        defer {
            p.fc.loops -= 1;
            p.fc.breakable -= 1;
        }
        return p.notLabelledFunction(try p.statement(&.{}));
    }

    /// A labelled function is no body of if, with or a loop.
    fn notLabelledFunction(p: *Parser, s: *Stmt) Error!*Stmt {
        var x = s;
        while (x.data == .labeled) x = x.data.labeled.body;
        if (x != s and x.data == .func) return p.failAt(s.line, "syntax error: a labelled function as the body of a statement");
        return s;
    }

    fn labelled(p: *Parser, outer: []const []const u8) Error!*Stmt {
        const t = p.tok;
        const name = t.name();
        try p.checkIdent(name, t.line);
        try p.advance();
        try p.advance(); // :
        for (p.fc.labels.items) |l| if (std.mem.eql(u8, l.name, name)) return p.fail("duplicate label '{s}'", .{name});
        const more = try p.a.alloc([]const u8, outer.len + 1);
        @memcpy(more[0..outer.len], outer);
        more[outer.len] = name;
        const loop = switch (p.tok.tag) {
            .kw_for, .kw_while, .kw_do => true,
            else => false,
        };
        // Labels chained onto a loop label it too.
        if (loop) for (p.fc.labels.items[p.fc.labels.items.len - outer.len ..]) |*l| {
            l.loop = true;
        };
        try p.fc.labels.append(p.a, .{ .name = name, .loop = loop });
        defer _ = p.fc.labels.pop();
        var body: *Stmt = undefined;
        if (p.tok.tag == .kw_function) {
            if (p.strict()) return p.fail("a labelled function in strict mode", .{});
            if ((try p.peek2()).tag == .star) return p.fail("a labelled generator", .{});
            body = try p.functionDeclaration(false);
        } else body = try p.statement(more);
        return p.newStmt(t.line, .{ .labeled = .{ .label = name, .body = body } });
    }

    fn blockStatement(p: *Parser) Error!*Stmt {
        const line = p.tok.line;
        return p.newStmt(line, .{ .block = try p.block() });
    }

    fn block(p: *Parser) Error!ast.Block {
        _ = try p.expect(.lbrace, "{");
        const b = try p.pushBlock();
        var body = try p.statementList(.rbrace);
        _ = try p.expect(.rbrace, "}");
        return .{ .body = try body.toOwnedSlice(p.a), .scope = try p.popBlock(b) };
    }

    fn varDeclaration(p: *Parser, no_in: bool) Error!*Stmt {
        const t = p.tok;
        const kind: ast.DeclKind = switch (t.tag) {
            .kw_var => .var_,
            .kw_const => .const_,
            else => .let,
        };
        try p.advance();
        var decls: std.ArrayList(ast.Decl) = .empty;
        while (true) {
            const line = p.tok.line;
            const target = try p.bindingTarget(kind);
            var init: ?*Expr = null;
            if (try p.eat(.assign)) init = try p.assignmentValue(no_in);
            const in_for = no_in and (p.tok.tag == .kw_in or p.isName("of"));
            if (init == null and !in_for) {
                if (kind == .const_) return p.fail("= after const", .{});
                if (target.* != .ident) return p.fail("= after a destructuring declaration", .{});
            }
            _ = line;
            try decls.append(p.a, .{ .target = target, .init = init });
            if (!try p.eat(.comma)) break;
        }
        return p.newStmt(t.line, .{ .vars = .{ .kind = kind, .decls = try decls.toOwnedSlice(p.a) } });
    }

    /// A binding name or pattern of a declaration; declares its names.
    fn bindingTarget(p: *Parser, kind: ast.DeclKind) Error!*Pattern {
        const pat = try p.bindingPattern();
        try p.declarePattern(pat, kind);
        return pat;
    }

    fn declarePattern(p: *Parser, pat: *const Pattern, kind: ast.DeclKind) Error!void {
        var names: std.ArrayList([]const u8) = .empty;
        try boundNames(p.a, pat, &names);
        for (names.items) |n| {
            if (kind == .var_) {
                try p.declareVar(n, p.tok.line);
            } else try p.declareLex(n, if (kind == .let) .let else .const_, p.tok.line);
        }
    }

    /// BindingIdentifier or BindingPattern.
    fn bindingPattern(p: *Parser) Error!*Pattern {
        try p.enter();
        defer p.leave();
        switch (p.tok.tag) {
            .ident => {
                const line = p.tok.line;
                const name = p.tok.name();
                try p.checkBinding(name, line);
                try p.advance();
                return p.newPat(.{ .ident = name });
            },
            .lbracket => {
                try p.advance();
                var elems: std.ArrayList(?Pattern.Elem) = .empty;
                var rest: ?*Pattern = null;
                while (!try p.eat(.rbracket)) {
                    if (try p.eat(.comma)) {
                        try elems.append(p.a, null);
                        continue;
                    }
                    if (try p.eat(.ellipsis)) {
                        rest = try p.bindingPattern();
                        _ = try p.expect(.rbracket, "] after a rest element");
                        break;
                    }
                    const target = try p.bindingPattern();
                    var def: ?*Expr = null;
                    if (try p.eat(.assign)) def = try p.assignmentValue(false);
                    try elems.append(p.a, .{ .target = target, .default = def });
                    if (p.tok.tag != .rbracket) _ = try p.expect(.comma, ", or ]");
                }
                return p.newPat(.{ .array = .{ .elems = try elems.toOwnedSlice(p.a), .rest = rest } });
            },
            .lbrace => {
                try p.advance();
                var props: std.ArrayList(Pattern.PatProp) = .empty;
                while (!try p.eat(.rbrace)) {
                    const kt = p.tok;
                    const key = try p.propertyName();
                    var target: *Pattern = undefined;
                    if (try p.eat(.colon)) {
                        target = try p.bindingPattern();
                    } else {
                        if (kt.tag != .ident or key != .name) return p.err(":");
                        try p.checkBinding(key.name, kt.line);
                        target = try p.newPat(.{ .ident = key.name });
                    }
                    var def: ?*Expr = null;
                    if (try p.eat(.assign)) def = try p.assignmentValue(false);
                    try props.append(p.a, .{ .key = key, .target = target, .default = def });
                    if (p.tok.tag != .rbrace) _ = try p.expect(.comma, ", or }");
                }
                return p.newPat(.{ .object = .{ .props = try props.toOwnedSlice(p.a), .rest = null } });
            },
            else => return p.err("a name"),
        }
    }

    fn forStatement(p: *Parser, labels: []const []const u8) Error!*Stmt {
        const t = p.tok;
        try p.advance();
        _ = try p.expect(.lparen, "(");
        const head = try p.pushBlock();
        var init: ?*Stmt = null;
        const is_let = p.isName("let") and blk: {
            const n = try p.peek2();
            break :blk n.tag == .ident or n.tag == .lbracket or n.tag == .lbrace;
        };
        if (p.tok.tag == .kw_var or p.tok.tag == .kw_const or is_let) {
            const decl = try p.varDeclaration(true);
            const v = decl.data.vars;
            const of = p.isName("of");
            if (p.tok.tag == .kw_in or of) {
                if (v.decls.len != 1) return p.fail("one variable in a for-{s} head", .{if (of) "of" else "in"});
                const d = v.decls[0];
                if (d.init != null and (of or p.strict() or v.kind != .var_ or d.target.* != .ident))
                    return p.fail("an initializer in a for-{s} head", .{if (of) "of" else "in"});
                return p.forInRest(t.line, v.kind, d.target, d.init, labels, head, of);
            }
            init = decl;
        } else if (p.tok.tag != .semi) {
            const start_tok = p.tok;
            const before = p.cover_init;
            const e = try p.expressionOrTarget(true);
            const of = p.isName("of") and !(start_tok.tag == .ident and !start_tok.escaped and std.mem.eql(u8, start_tok.name(), "let"));
            if (p.tok.tag == .kw_in or of) {
                const target = try p.toAssignTarget(e, true);
                p.cover_init = before;
                return p.forInRest(t.line, null, target, null, labels, head, of);
            }
            try p.checkCoverSince(before);
            init = try p.newStmt(t.line, .{ .expr = e });
        }
        _ = try p.expect(.semi, ";");
        var cond: ?*Expr = null;
        if (p.tok.tag != .semi) cond = try p.expression(false);
        _ = try p.expect(.semi, ";");
        var update: ?*Expr = null;
        if (p.tok.tag != .rparen) update = try p.expression(false);
        _ = try p.expect(.rparen, ")");
        const body = try p.loopBody();
        const scope = try p.popBlock(head);
        return p.newStmt(t.line, .{ .for_ = .{ .init = init, .t = cond, .update = update, .body = body, .labels = labels, .scope = scope } });
    }

    fn forInRest(p: *Parser, line: u32, kind: ?ast.DeclKind, target: *Pattern, init: ?*Expr, labels: []const []const u8, head: *BlockCtx, of: bool) Error!*Stmt {
        try p.advance(); // in / of
        const obj = if (of) try p.assignmentValue(false) else try p.expression(false);
        _ = try p.expect(.rparen, ")");
        // The names of a let/const head may not be redeclared by var in
        // the body: they stay in the head's block.
        const body = try p.loopBody();
        _ = try p.popBlock(head);
        return p.newStmt(line, .{ .for_in = .{ .kind = kind, .target = target, .init = init, .obj = obj, .body = body, .labels = labels, .of = of } });
    }

    fn tryStatement(p: *Parser) Error!*Stmt {
        const t = p.tok;
        try p.advance();
        const body = try p.block();
        var param: ?*Pattern = null;
        var handler: ?ast.Block = null;
        var finalizer: ?ast.Block = null;
        if (try p.eat(.kw_catch)) {
            const cb = try p.pushBlock();
            if (try p.eat(.lparen)) {
                const pat = try p.bindingPattern();
                var names: std.ArrayList([]const u8) = .empty;
                try boundNames(p.a, pat, &names);
                if (try firstDuplicate(p.a, names.items)) |n| return p.fail("duplicate name '{s}' in catch", .{n});
                cb.catch_names = names.items;
                cb.catch_simple = pat.* == .ident;
                param = pat;
                _ = try p.expect(.rparen, ")");
            }
            // The catch block shares the parameter's scope for the
            // conflict checks.
            _ = try p.expect(.lbrace, "{");
            var list = try p.statementList(.rbrace);
            _ = try p.expect(.rbrace, "}");
            cb.catch_names = &.{};
            handler = .{ .body = try list.toOwnedSlice(p.a), .scope = try p.popBlock(cb) };
        }
        if (try p.eat(.kw_finally)) finalizer = try p.block();
        if (handler == null and finalizer == null) return p.err("catch or finally");
        return p.newStmt(t.line, .{ .try_ = .{ .body = body, .param = param, .handler = handler, .finalizer = finalizer } });
    }

    fn switchStatement(p: *Parser, labels: []const []const u8) Error!*Stmt {
        const t = p.tok;
        try p.advance();
        _ = try p.expect(.lparen, "(");
        const disc = try p.expression(false);
        _ = try p.expect(.rparen, ")");
        _ = try p.expect(.lbrace, "{");
        const b = try p.pushBlock();
        p.fc.breakable += 1;
        defer p.fc.breakable -= 1;
        var cases: std.ArrayList(ast.Case) = .empty;
        var seen_default = false;
        while (!try p.eat(.rbrace)) {
            var test_: ?*Expr = null;
            if (try p.eat(.kw_case)) {
                test_ = try p.expression(false);
            } else if (try p.eat(.kw_default)) {
                if (seen_default) return p.fail("more than one default in a switch", .{});
                seen_default = true;
            } else return p.err("case or default");
            _ = try p.expect(.colon, ":");
            var body: std.ArrayList(*Stmt) = .empty;
            while (p.tok.tag != .kw_case and p.tok.tag != .kw_default and p.tok.tag != .rbrace and p.tok.tag != .eof)
                try body.append(p.a, try p.statementItem());
            try cases.append(p.a, .{ .t = test_, .body = try body.toOwnedSlice(p.a) });
        }
        const scope = try p.popBlock(b);
        return p.newStmt(t.line, .{ .switch_ = .{ .disc = disc, .cases = try cases.toOwnedSlice(p.a), .labels = labels, .scope = scope } });
    }

    // Functions

    fn functionDeclaration(p: *Parser, _: bool) Error!*Stmt {
        const t = p.tok;
        try p.advance();
        const generator = try p.eat(.star);
        if (p.tok.tag != .ident) return p.err("a function name");
        const name_tok = p.tok;
        const name = p.tok.name();
        try p.checkIdent(name, name_tok.line);
        try p.advance();
        const f = try p.functionRest(t.start, t.line, name, .normal, false, generator);
        if (f.strict and (std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "arguments")))
            return p.failAt(name_tok.line, "syntax error: a strict function cannot be named eval or arguments");
        // Where it is declared: the top of a function or script binds it
        // like a var; a block binds it in the block.
        const b = p.bc;
        var annex_b = false;
        if (b.top) {
            try p.declareLexGen(name, .func, t.line, generator);
            try p.addVar(name);
            try p.fc.funcs.append(p.a, f);
        } else {
            try p.declareLexGen(name, .func, t.line, generator);
            try b.funcs.append(p.a, f);
            if (!p.strict() and !generator) annex_b = try p.annexBVar(name);
        }
        return p.newStmt(t.line, .{ .func = .{ .f = f, .annex_b = annex_b } });
    }

    /// Annex B.3.3: a function declared in a block of sloppy code also
    /// gets a var of the function, unless that would clash with a
    /// lexical declaration around it or a parameter.
    fn annexBVar(p: *Parser, name: []const u8) Error!bool {
        var b: ?*BlockCtx = p.bc.parent;
        while (b) |x| : (b = x.parent) {
            if (try x.lex_ix.find(p.a, x.lex.items, name)) |k| if (!(x.top and x.lex.items[k].kind == .func)) return false;
            if (!x.catch_simple and try x.catch_ix.find(p.a, x.catch_names, name) != null) return false;
            if (x.top) break;
        }
        if (try p.fc.params_ix.find(p.a, p.fc.params, name) != null) return false;
        if (std.mem.eql(u8, name, "arguments") and p.fc.is_fn) return false;
        b = p.bc.parent;
        while (b) |x| : (b = x.parent) {
            if (try x.vars_ix.find(p.a, x.vars.items, name) == null) try x.vars.append(p.a, name);
            if (x.top) break;
        }
        try p.addVar(name);
        return true;
    }

    /// Parameters and body (at `(`).
    fn functionRest(p: *Parser, start: u32, line: u32, name: ?[]const u8, kind: ast.FuncKind, is_expr: bool, generator: bool) Error!*Func {
        _ = try p.expect(.lparen, "(");
        const outer_cover = p.cover_init;
        p.cover_init = 0;
        defer p.cover_init = outer_cover;
        const top = try p.a.create(BlockCtx);
        top.* = .{ .parent = null, .top = true };
        var ctx: FnCtx = .{ .parent = p.fc, .strict = p.fc.strict, .is_fn = true, .top = top, .yield_kw = generator, .no_yield = generator, .new_target = true };
        ctx.super_prop = switch (kind) {
            .method, .getter, .setter, .ctor => true,
            .normal, .arrow => false,
        };
        ctx.super_call = kind == .ctor and p.derived_ctor;
        const saved_fc = p.fc;
        const saved_bc = p.bc;
        p.fc = &ctx;
        p.bc = top;
        defer {
            p.fc = saved_fc;
            p.bc = saved_bc;
        }
        const params = try p.formalParameters(.rparen);
        _ = try p.expect(.rparen, ")");
        ctx.no_yield = false;
        const f = try p.functionBody(start, line, name, kind, is_expr, params);
        f.generator = generator;
        return f;
    }

    const Params = struct {
        list: []const ast.Param,
        rest: ?*Pattern,
        names: []const []const u8,
        simple: bool,
        length: u32,
        line: u32,
    };

    fn formalParameters(p: *Parser, end: Tag) Error!Params {
        const line = p.tok.line;
        var list: std.ArrayList(ast.Param) = .empty;
        var rest: ?*Pattern = null;
        var simple = true;
        var length: u32 = 0;
        var seen_default = false;
        while (p.tok.tag != end) {
            if (try p.eat(.ellipsis)) {
                rest = try p.bindingPattern();
                simple = false;
                break;
            }
            const target = try p.bindingPattern();
            if (target.* != .ident) simple = false;
            var def: ?*Expr = null;
            if (try p.eat(.assign)) {
                def = try p.assignmentValue(false);
                simple = false;
                seen_default = true;
            }
            if (!seen_default) length += 1;
            try list.append(p.a, .{ .target = target, .default = def });
            if (p.tok.tag == end) break;
            _ = try p.expect(.comma, ", or )");
        }
        var names: std.ArrayList([]const u8) = .empty;
        for (list.items) |x| try boundNames(p.a, x.target, &names);
        if (rest) |r| try boundNames(p.a, r, &names);
        p.fc.params = names.items;
        return .{ .list = list.items, .rest = rest, .names = names.items, .simple = simple, .length = length, .line = line };
    }

    /// `{ body }` of a function whose parameters are parsed (p.fc is its
    /// context).
    fn functionBody(p: *Parser, start: u32, line: u32, name: ?[]const u8, kind: ast.FuncKind, is_expr: bool, params: Params) Error!*Func {
        _ = try p.expect(.lbrace, "{");
        const was_strict = p.fc.strict;
        const prologue = try p.directives();
        if (prologue.use_strict and !params.simple) return p.fail("'use strict' in a function with non-simple parameters", .{});
        var body = prologue.stmts;
        var more = try p.statementList(.rbrace);
        try body.appendSlice(p.a, more.items);
        more.clearRetainingCapacity();
        const end_tok = try p.expect(.rbrace, "}");
        try p.checkParams(params, kind, was_strict);
        return p.makeFunc(start, end_tok.end, line, name, kind, is_expr, params, body.items);
    }

    fn checkParams(p: *Parser, params: Params, kind: ast.FuncKind, was_strict: bool) Error!void {
        const strict_now = p.fc.strict;
        const unique = strict_now or !params.simple or kind == .arrow or kind == .method or kind == .getter or kind == .setter;
        var seen: NameIndex = .{};
        for (params.names, 0..) |n, i| {
            if (strict_now and !was_strict) {
                // Retroactively strict: names checked again.
                if (lex.strictReserved(n) or std.mem.eql(u8, n, "eval") or std.mem.eql(u8, n, "arguments"))
                    return p.failAt(params.line, try std.fmt.allocPrint(p.a, "syntax error: '{s}' cannot be a parameter in strict mode", .{n}));
            }
            if (unique and try seen.find(p.a, params.names[0..i], n) != null)
                return p.failAt(params.line, try std.fmt.allocPrint(p.a, "syntax error: duplicate parameter '{s}'", .{n}));
        }
        if (kind == .getter and (params.list.len != 0 or params.rest != null)) return p.failAt(params.line, "syntax error: a getter takes no parameters");
        if (kind == .setter and (params.list.len != 1 or params.rest != null)) return p.failAt(params.line, "syntax error: a setter takes one parameter");
    }

    fn makeFunc(p: *Parser, start: u32, end: u32, line: u32, name: ?[]const u8, kind: ast.FuncKind, is_expr: bool, params: Params, body: []const *Stmt) Error!*Func {
        const ctx = p.fc;
        const f = try p.a.create(Func);
        if (p.funcs) |*list| try list.append(p.a, f);
        f.* = .{
            .name = name,
            .kind = kind,
            .is_expr = is_expr,
            .params = params.list,
            .rest = params.rest,
            .body = body,
            .strict = ctx.strict,
            .simple = params.simple,
            .param_names = params.names,
            .vars = ctx.vars.items,
            .funcs = ctx.funcs.items,
            .lex = ctx.top.lex.items,
            .uses_args = ctx.uses_args or ctx.has_eval,
            .has_eval = ctx.has_eval,
            .line = line,
            .src = p.lx.src[start..end],
            .length = params.length,
        };
        // An arrow's use of `arguments` and eval is its parent's.
        if (kind == .arrow) {
            if (ctx.parent) |parent| {
                if (ctx.uses_args) parent.uses_args = true;
                if (ctx.has_eval) parent.has_eval = true;
            }
        }
        // Only names declared outside blocks count as the body's lexical
        // declarations; function declarations of the body are vars.
        var lexs: std.ArrayList(LexName) = .empty;
        for (ctx.top.lex.items) |l| if (l.kind != .func) try lexs.append(p.a, l);
        f.lex = lexs.items;
        return f;
    }

    const Prologue = struct {
        stmts: std.ArrayList(*Stmt),
        /// Made strict here.
        strict: bool,
        /// Has a "use strict" directive.
        use_strict: bool,
    };

    /// The directive prologue of a body: "use strict" makes the code
    /// strict from here on.
    fn directives(p: *Parser) Error!Prologue {
        var out: std.ArrayList(*Stmt) = .empty;
        var octal_before = false;
        var made_strict = false;
        var use_strict = false;
        while (p.tok.tag == .str) {
            const t = p.tok;
            const raw = p.lx.src[t.start..t.end];
            const n = try p.peek2();
            // A directive is a whole expression statement of one string.
            const ends = n.tag == .semi or n.tag == .rbrace or n.tag == .eof or n.nl;
            const continues = switch (n.tag) {
                .dot, .lbracket, .lparen, .comma, .question, .template_full, .template_head => true,
                .plus, .minus, .star, .slash, .percent, .eq2, .ne, .eq3, .ne2, .lt, .gt, .le, .ge, .and2, .or2 => true,
                .amp, .pipe, .caret, .kw_in, .kw_instanceof, .shl, .shr, .ushr, .star2 => true,
                .assign, .plus_eq, .minus_eq => true,
                else => false,
            };
            if (!ends or continues) break;
            if (std.mem.eql(u8, raw[1 .. raw.len - 1], "use strict")) {
                if (octal_before) return p.failAt(t.line, "syntax error: an octal escape before 'use strict'");
                if (!p.fc.strict) made_strict = true;
                p.fc.strict = true;
                use_strict = true;
            }
            if (t.octal) {
                if (p.fc.strict) return p.failAt(t.line, "syntax error: octal escapes are not allowed in strict mode");
                octal_before = true;
            }
            const e = try p.expression(false);
            try p.semicolon();
            try out.append(p.a, try p.newStmt(t.line, .{ .expr = e }));
        }
        return .{ .stmts = out, .strict = made_strict, .use_strict = use_strict };
    }

    // Expressions

    pub fn expression(p: *Parser, no_in: bool) Error!*Expr {
        const before = p.cover_init;
        const first = try p.assignment(no_in);
        if (p.tok.tag != .comma) {
            try p.checkCoverSince(before);
            return first;
        }
        var list: std.ArrayList(*Expr) = .empty;
        try list.append(p.a, first);
        while (try p.eat(.comma)) try list.append(p.a, try p.assignment(no_in));
        try p.checkCoverSince(before);
        return p.newExpr(first.line, .{ .seq = try list.toOwnedSlice(p.a) });
    }

    /// An expression whose value may yet become an assignment target
    /// (the head of for-in/of): no cover check.
    fn expressionOrTarget(p: *Parser, no_in: bool) Error!*Expr {
        const first = try p.assignment(no_in);
        if (p.tok.tag != .comma) return first;
        var list: std.ArrayList(*Expr) = .empty;
        try list.append(p.a, first);
        while (try p.eat(.comma)) try list.append(p.a, try p.assignment(no_in));
        return p.newExpr(first.line, .{ .seq = try list.toOwnedSlice(p.a) });
    }

    /// An object literal with `{a = 1}` used as a value is an error.
    fn checkCoverSince(p: *Parser, before: u32) Error!void {
        if (p.cover_init > before) return p.fail("{s}", .{p.cover_msg});
    }

    /// An assignment expression used as a value (not a pattern).
    fn assignmentValue(p: *Parser, no_in: bool) Error!*Expr {
        const before = p.cover_init;
        const e = try p.assignment(no_in);
        try p.checkCoverSince(before);
        return e;
    }

    fn assignment(p: *Parser, no_in: bool) Error!*Expr {
        try p.enter();
        defer p.leave();
        if (p.fc.yield_kw and p.tok.tag == .ident and !p.tok.escaped and std.mem.eql(u8, p.tok.name(), "yield"))
            return p.yieldExpression(no_in);
        // Arrow functions.
        if (p.tok.tag == .ident) {
            const n = try p.peek2();
            if (n.tag == .arrow and !n.nl) return p.arrowFunction(no_in);
        }
        if (p.tok.tag == .lparen) {
            if (try p.tryArrow(no_in)) |e| return e;
        }
        const cover_before = p.cover_init;
        const lhs = try p.conditional(no_in);
        const t = p.tok;
        const op: ?ast.BinOp = switch (t.tag) {
            .assign => null,
            .plus_eq => .add,
            .minus_eq => .sub,
            .star_eq => .mul,
            .star2_eq => .exp,
            .slash_eq => .div,
            .percent_eq => .mod,
            .shl_eq => .shl,
            .shr_eq => .shr,
            .ushr_eq => .ushr,
            .amp_eq => .band,
            .pipe_eq => .bor,
            .caret_eq => .bxor,
            else => return lhs,
        };
        try p.advance();
        var target = lhs;
        if (op == null and (lhs.data == .object or lhs.data == .array) and !lhs.paren) {
            const pat = try p.toAssignTarget(lhs, false);
            target = try p.newExpr(lhs.line, .{ .pattern = pat });
            p.cover_init = cover_before;
        } else {
            try p.checkCoverSince(cover_before);
            try p.checkSimpleTarget(lhs, t.line);
        }
        const rhs = try p.assignment(no_in);
        return p.newExpr(t.line, .{ .assign = .{ .op = op, .target = target, .value = rhs } });
    }

    /// `yield`, `yield x` or `yield* x` (at `yield`, in a generator).
    fn yieldExpression(p: *Parser, no_in: bool) Error!*Expr {
        const t = p.tok;
        if (p.fc.no_yield) return p.fail("yield in parameters", .{});
        try p.advance();
        var arg: ?*Expr = null;
        var delegate = false;
        if (p.tok.tag == .star and !p.tok.nl) {
            try p.advance();
            delegate = true;
            arg = try p.assignmentValue(no_in);
        } else if (!p.tok.nl and startsExpression(p.tok.tag)) {
            arg = try p.assignmentValue(no_in);
        }
        return p.newExpr(t.line, .{ .yield_ = .{ .arg = arg, .delegate = delegate } });
    }

    /// Whether a token may begin an expression (the operand of `yield`).
    fn startsExpression(tag: Tag) bool {
        return switch (tag) {
            .ident, .num, .str, .template_full, .template_head, .slash, .slash_eq, .lparen, .lbracket, .lbrace => true,
            .plus, .minus, .bang, .tilde, .inc, .dec => true,
            .kw_function, .kw_new, .kw_this, .kw_null, .kw_true, .kw_false, .kw_typeof, .kw_void, .kw_delete => true,
            .kw_class, .kw_super, .kw_import => true,
            else => false,
        };
    }

    fn checkSimpleTarget(p: *Parser, e: *const Expr, line: u32) Error!void {
        switch (e.data) {
            .ident => |name| {
                if (p.strict() and (std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "arguments")))
                    return p.failAt(line, "syntax error: cannot assign to eval or arguments in strict mode");
            },
            .member, .index, .super_member, .super_index => {},
            .call => if (p.strict()) return p.failAt(line, "syntax error: invalid assignment target"),
            else => return p.failAt(line, "syntax error: invalid assignment target"),
        }
    }

    /// An expression parsed as a value turned into an assignment target
    /// (a pattern for literals).
    fn toAssignTarget(p: *Parser, e: *Expr, for_head: bool) Error!*Pattern {
        try p.enter();
        defer p.leave();
        switch (e.data) {
            .ident => |name| {
                try p.checkSimpleTarget(e, e.line);
                return p.newPat(.{ .ident = name });
            },
            .member, .index, .super_member, .super_index => return p.newPat(.{ .expr = e }),
            .call => {
                if (p.strict() or !for_head) return p.failAt(e.line, "syntax error: invalid assignment target");
                return p.newPat(.{ .expr = e });
            },
            .array => |items| {
                if (e.paren) return p.failAt(e.line, "syntax error: invalid destructuring target");
                if (e.rest_comma) return p.failAt(e.line, "syntax error: a rest element must be last");
                var elems: std.ArrayList(?Pattern.Elem) = .empty;
                var rest: ?*Pattern = null;
                for (items, 0..) |item, i| {
                    const x = item orelse {
                        try elems.append(p.a, null);
                        continue;
                    };
                    if (x.data == .spread) {
                        if (i + 1 != items.len) return p.failAt(x.line, "syntax error: a rest element must be last");
                        if (x.data.spread.data == .assign) return p.failAt(x.line, "syntax error: a rest element cannot have a default");
                        rest = try p.toAssignTarget(x.data.spread, false);
                        break;
                    }
                    try elems.append(p.a, try p.toElem(x));
                }
                return p.newPat(.{ .array = .{ .elems = try elems.toOwnedSlice(p.a), .rest = rest } });
            },
            .object => |props| {
                if (e.paren) return p.failAt(e.line, "syntax error: invalid destructuring target");
                var out: std.ArrayList(Pattern.PatProp) = .empty;
                for (props) |prop| {
                    if (prop.kind != .init or prop.method) return p.failAt(e.line, "syntax error: invalid destructuring target");
                    const el = try p.toElem(prop.value);
                    try out.append(p.a, .{ .key = prop.key, .target = el.target, .default = el.default });
                }
                return p.newPat(.{ .object = .{ .props = try out.toOwnedSlice(p.a), .rest = null } });
            },
            .pattern => |pat| return pat,
            else => return p.failAt(e.line, "syntax error: invalid assignment target"),
        }
    }

    fn toElem(p: *Parser, x: *Expr) Error!Pattern.Elem {
        if (x.data == .assign and x.data.assign.op == null and !x.paren) {
            const tgt = x.data.assign.target;
            const pat = if (tgt.data == .pattern) tgt.data.pattern else try p.toAssignTarget(tgt, false);
            return .{ .target = pat, .default = x.data.assign.value };
        }
        return .{ .target = try p.toAssignTarget(x, false), .default = null };
    }

    /// At `(`: an arrow function if that is what follows (else null,
    /// nothing consumed). Scans to the matching `)` and looks at the
    /// token after it.
    fn tryArrow(p: *Parser, no_in: bool) Error!?*Expr {
        const s = p.save();
        const saved_d = p.d.*;
        const is_arrow = p.scanToArrow() catch |e| blk: {
            if (e == error.OutOfMemory) return e;
            break :blk false;
        };
        p.restore(s);
        p.d.* = saved_d;
        if (!is_arrow) return null;
        return try p.arrowFunction(no_in);
    }

    fn scanToArrow(p: *Parser) Error!bool {
        // Open brackets: '(' '[' '{' and 'T' for a template substitution.
        var stack: [max_nesting]u8 = undefined;
        var n: usize = 0;
        var prev: Tag = .eof;
        while (true) {
            switch (p.tok.tag) {
                .lparen, .lbracket, .lbrace, .template_head, .template_middle => {
                    if (n == stack.len) return false;
                    stack[n] = if (p.tok.tag == .template_head or p.tok.tag == .template_middle) 'T' else '(';
                    n += 1;
                },
                .rparen, .rbracket => {
                    if (n == 0) return false;
                    n -= 1;
                    if (n == 0) break;
                },
                .rbrace => {
                    if (n == 0) return false;
                    if (stack[n - 1] == 'T') {
                        // The end of a substitution: the template goes on.
                        p.tok = try p.lx.templateContinue(p.tok.start, p.tok.line);
                        if (p.tok.tag == .template_tail) n -= 1;
                    } else n -= 1;
                },
                .slash, .slash_eq => if (regexMayFollow(prev)) {
                    p.tok = try p.lx.regex(p.tok.start, p.tok.line);
                },
                .eof => return false,
                else => {},
            }
            prev = p.tok.tag;
            try p.advance();
        }
        prev = p.tok.tag;
        try p.advance();
        return p.tok.tag == .arrow and !p.tok.nl;
    }

    /// Whether a `/` after this token starts a regular expression.
    fn regexMayFollow(prev: Tag) bool {
        return switch (prev) {
            .ident, .num, .str, .regex, .rparen, .rbracket, .rbrace, .kw_this, .kw_null, .kw_true, .kw_false, .template_full, .template_tail => false,
            else => true,
        };
    }

    fn arrowFunction(p: *Parser, no_in: bool) Error!*Expr {
        const t = p.tok;
        const top = try p.a.create(BlockCtx);
        top.* = .{ .parent = null, .top = true };
        // `yield` in the parameters of an arrow function in a generator
        // is an error; its body is no generator.
        var ctx: FnCtx = .{ .parent = p.fc, .strict = p.fc.strict, .is_fn = true, .arrow = true, .top = top, .yield_kw = p.fc.yield_kw, .no_yield = p.fc.yield_kw, .super_prop = p.fc.super_prop, .super_call = p.fc.super_call, .new_target = p.fc.new_target };
        const saved_fc = p.fc;
        const saved_bc = p.bc;
        p.fc = &ctx;
        p.bc = top;
        defer {
            p.fc = saved_fc;
            p.bc = saved_bc;
        }
        var params: Params = undefined;
        if (p.tok.tag == .ident) {
            const name = p.tok.name();
            try p.checkBinding(name, t.line);
            try p.advance();
            const list = try p.a.alloc(ast.Param, 1);
            list[0] = .{ .target = try p.newPat(.{ .ident = name }), .default = null };
            const names = try p.a.alloc([]const u8, 1);
            names[0] = name;
            ctx.params = names;
            params = .{ .list = list, .rest = null, .names = names, .simple = true, .length = 1, .line = t.line };
        } else {
            _ = try p.expect(.lparen, "(");
            params = try p.formalParameters(.rparen);
            _ = try p.expect(.rparen, ")");
        }
        if (p.tok.nl) return p.fail("a line break before =>", .{});
        _ = try p.expect(.arrow, "=>");
        ctx.yield_kw = false;
        ctx.no_yield = false;
        if (p.tok.tag == .lbrace) {
            return p.newExpr(t.line, .{ .func = try p.functionBody(t.start, t.line, null, .arrow, false, params) });
        }
        // A concise body: return the expression.
        const e = try p.assignmentValue(no_in);
        try p.checkParams(params, .arrow, ctx.strict);
        const ret = try p.newStmt(e.line, .{ .return_ = e });
        const body = try p.a.alloc(*Stmt, 1);
        body[0] = ret;
        return p.newExpr(t.line, .{ .func = try p.makeFunc(t.start, p.prev_end, t.line, null, .arrow, false, params, body) });
    }

    fn conditional(p: *Parser, no_in: bool) Error!*Expr {
        const before = p.cover_init;
        const c = try p.binary(1, no_in);
        if (!try p.eat(.question)) return c;
        try p.checkCoverSince(before);
        const y = try p.assignmentValue(false);
        _ = try p.expect(.colon, ":");
        const n = try p.assignmentValue(no_in);
        return p.newExpr(c.line, .{ .cond = .{ .t = c, .y = y, .n = n } });
    }

    const Kind = union(enum) { bin: ast.BinOp, log: ast.LogOp };

    /// The precedence (1 = lowest) and operator of a binary token.
    fn binOp(tag: Tag, no_in: bool) ?struct { u8, Kind } {
        return switch (tag) {
            .or2 => .{ 1, .{ .log = .or_ } },
            .and2 => .{ 2, .{ .log = .and_ } },
            .pipe => .{ 3, .{ .bin = .bor } },
            .caret => .{ 4, .{ .bin = .bxor } },
            .amp => .{ 5, .{ .bin = .band } },
            .eq2 => .{ 6, .{ .bin = .eq } },
            .ne => .{ 6, .{ .bin = .ne } },
            .eq3 => .{ 6, .{ .bin = .seq } },
            .ne2 => .{ 6, .{ .bin = .sne } },
            .lt => .{ 7, .{ .bin = .lt } },
            .gt => .{ 7, .{ .bin = .gt } },
            .le => .{ 7, .{ .bin = .le } },
            .ge => .{ 7, .{ .bin = .ge } },
            .kw_instanceof => .{ 7, .{ .bin = .instanceof } },
            .kw_in => if (no_in) null else .{ 7, .{ .bin = .in_ } },
            .shl => .{ 8, .{ .bin = .shl } },
            .shr => .{ 8, .{ .bin = .shr } },
            .ushr => .{ 8, .{ .bin = .ushr } },
            .plus => .{ 9, .{ .bin = .add } },
            .minus => .{ 9, .{ .bin = .sub } },
            .star => .{ 10, .{ .bin = .mul } },
            .slash => .{ 10, .{ .bin = .div } },
            .percent => .{ 10, .{ .bin = .mod } },
            else => null,
        };
    }

    fn binary(p: *Parser, min: u8, no_in: bool) Error!*Expr {
        const before = p.cover_init;
        var lhs = try p.exponent();
        while (true) {
            const t = p.tok;
            const prec, const kind = binOp(t.tag, no_in) orelse break;
            if (prec < min) break;
            try p.checkCoverSince(before);
            try p.advance();
            try p.enter();
            defer p.leave();
            const rhs = try p.binary(prec + 1, no_in);
            lhs = switch (kind) {
                .bin => |op| try p.newExpr(t.line, .{ .binary = .{ .op = op, .l = lhs, .r = rhs } }),
                .log => |op| try p.newExpr(t.line, .{ .logical = .{ .op = op, .l = lhs, .r = rhs } }),
            };
        }
        return lhs;
    }

    /// `**` (right-associative; a unary operand must be parenthesized).
    fn exponent(p: *Parser) Error!*Expr {
        const start_tag = p.tok.tag;
        const base = try p.unary();
        if (p.tok.tag != .star2) return base;
        switch (start_tag) {
            .minus, .plus, .bang, .tilde, .kw_typeof, .kw_void, .kw_delete => if (!base.paren and base.data == .unary)
                return p.fail("a unary operand of ** must be parenthesized", .{}),
            else => {},
        }
        const t = p.tok;
        try p.advance();
        try p.enter();
        defer p.leave();
        const rhs = try p.exponent();
        return p.newExpr(t.line, .{ .binary = .{ .op = .exp, .l = base, .r = rhs } });
    }

    fn unary(p: *Parser) Error!*Expr {
        const t = p.tok;
        const op: ?ast.UnOp = switch (t.tag) {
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
        defer p.leave();
        if (op) |o| {
            try p.advance();
            const before = p.cover_init;
            const x = try p.unary();
            try p.checkCoverSince(before);
            if (o == .delete and p.strict() and x.data == .ident) return p.failAt(t.line, "syntax error: delete of a name in strict mode");
            return p.newExpr(t.line, .{ .unary = .{ .op = o, .x = x } });
        }
        if (t.tag == .inc or t.tag == .dec) {
            try p.advance();
            const target = try p.unary();
            try p.checkUpdateTarget(target, t.line);
            return p.newExpr(t.line, .{ .update = .{ .inc = t.tag == .inc, .prefix = true, .target = target } });
        }
        const e = try p.postfix();
        const n = p.tok;
        if ((n.tag == .inc or n.tag == .dec) and !n.nl) {
            try p.advance();
            try p.checkUpdateTarget(e, n.line);
            return p.newExpr(n.line, .{ .update = .{ .inc = n.tag == .inc, .prefix = false, .target = e } });
        }
        return e;
    }

    fn checkUpdateTarget(p: *Parser, e: *const Expr, line: u32) Error!void {
        switch (e.data) {
            .ident => |name| if (p.strict() and (std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "arguments")))
                return p.failAt(line, "syntax error: cannot modify eval or arguments in strict mode"),
            .member, .index, .super_member, .super_index => {},
            .call => if (p.strict()) return p.failAt(line, "syntax error: invalid increment target"),
            else => return p.failAt(line, "syntax error: invalid increment target"),
        }
    }

    fn arguments(p: *Parser) Error![]const *Expr {
        _ = try p.expect(.lparen, "(");
        var out: std.ArrayList(*Expr) = .empty;
        while (p.tok.tag != .rparen) {
            if (p.tok.tag == .ellipsis) {
                const t = p.tok;
                try p.advance();
                try out.append(p.a, try p.newExpr(t.line, .{ .spread = try p.assignmentValue(false) }));
            } else try out.append(p.a, try p.assignmentValue(false));
            if (p.tok.tag == .rparen) break;
            _ = try p.expect(.comma, ", or )");
        }
        _ = try p.expect(.rparen, ")");
        return out.toOwnedSlice(p.a);
    }

    fn memberName(p: *Parser) Error![]const u8 {
        // After `.`: any IdentifierName, keywords included.
        const n = p.tok;
        if (n.tag == .ident) {
            try p.advance();
            return n.name();
        }
        if (lex.keyword(p.lx.src[n.start..n.end]) != null) {
            try p.advance();
            return p.lx.src[n.start..n.end];
        }
        return p.err("a property name");
    }

    fn postfix(p: *Parser) Error!*Expr {
        const before = p.cover_init;
        var e: *Expr = undefined;
        if (p.tok.tag == .kw_new) {
            e = try p.newExpression();
        } else e = try p.primary();
        return p.callTail(e, true, before);
    }

    fn newExpression(p: *Parser) Error!*Expr {
        const t = p.tok;
        try p.advance();
        try p.enter();
        defer p.leave();
        if (p.tok.tag == .dot) {
            try p.advance();
            if (p.tok.tag != .ident or p.tok.escaped or !std.mem.eql(u8, p.tok.name(), "target")) return p.err("target");
            if (!p.fc.new_target) return p.fail("new.target outside a function", .{});
            try p.advance();
            return p.newExpr(t.line, .new_target);
        }
        // The callee: a member expression, itself possibly `new X()`.
        const before = p.cover_init;
        var callee: *Expr = undefined;
        if (p.tok.tag == .kw_new) {
            callee = try p.newExpression();
        } else callee = try p.primary();
        callee = try p.callTail(callee, false, before);
        const args: []const *Expr = if (p.tok.tag == .lparen) try p.arguments() else &.{};
        return p.newExpr(t.line, .{ .new = .{ .callee = callee, .args = args } });
    }

    /// Member accesses, calls and tagged templates after `e`.
    fn callTail(p: *Parser, e0: *Expr, calls: bool, before: u32) Error!*Expr {
        var e = e0;
        while (true) {
            const t = p.tok;
            switch (t.tag) {
                .dot => {
                    try p.checkCoverSince(before);
                    try p.advance();
                    const name = try p.memberName();
                    e = try p.newExpr(t.line, .{ .member = .{ .obj = e, .name = name } });
                },
                .lbracket => {
                    try p.checkCoverSince(before);
                    try p.advance();
                    const k = try p.expression(false);
                    _ = try p.expect(.rbracket, "]");
                    e = try p.newExpr(t.line, .{ .index = .{ .obj = e, .key = k } });
                },
                .lparen => {
                    if (!calls) break;
                    try p.checkCoverSince(before);
                    const args = try p.arguments();
                    if (e.data == .ident and std.mem.eql(u8, e.data.ident, "eval")) {
                        p.fc.has_eval = true;
                        p.fc.uses_args = true;
                    }
                    e = try p.newExpr(t.line, .{ .call = .{ .callee = e, .args = args } });
                },
                .template_full, .template_head => {
                    try p.checkCoverSince(before);
                    const tpl = try p.template(true);
                    p.tagged = true;
                    e = try p.newExpr(t.line, .{ .tagged = .{ .tag = e, .tpl = tpl } });
                },
                else => break,
            }
        }
        return e;
    }

    fn propertyName(p: *Parser) Error!ast.PropKey {
        const t = p.tok;
        switch (t.tag) {
            .ident => {
                try p.advance();
                return .{ .name = t.name() };
            },
            .str => {
                if (t.octal and p.strict()) return p.fail("octal escapes are not allowed in strict mode", .{});
                try p.advance();
                return .{ .name = t.name() };
            },
            .num => {
                if (t.octal and p.strict()) return p.fail("octal literals are not allowed in strict mode", .{});
                try p.advance();
                return .{ .name = try num.toString(p.a, t.num) };
            },
            .lbracket => {
                try p.advance();
                const e = try p.assignmentValue(false);
                _ = try p.expect(.rbracket, "]");
                return .{ .computed = e };
            },
            else => {
                if (lex.keyword(p.lx.src[t.start..t.end]) != null) {
                    try p.advance();
                    return .{ .name = p.lx.src[t.start..t.end] };
                }
                return p.err("a property name");
            },
        }
    }

    fn primary(p: *Parser) Error!*Expr {
        const t = p.tok;
        switch (t.tag) {
            .num => {
                if (t.octal and p.strict()) return p.fail("octal literals are not allowed in strict mode", .{});
                try p.advance();
                return p.newExpr(t.line, .{ .num = t.num });
            },
            .str => {
                if (t.octal and p.strict()) return p.fail("octal escapes are not allowed in strict mode", .{});
                try p.advance();
                return p.newExpr(t.line, .{ .str = t.name() });
            },
            .template_full, .template_head => {
                const line = p.tok.line;
                return p.newExpr(line, .{ .template = try p.template(false) });
            },
            .slash, .slash_eq => {
                const rt = p.lx.regex(t.start, t.line) catch |e| return p.lexError(e);
                const pattern = rt.name();
                const flags = rt.raw;
                var msg: []const u8 = "";
                const re = (try regex.compile(p.a, pattern, flags, &msg)) orelse
                    return p.failAt(t.line, try std.fmt.allocPrint(p.a, "syntax error: invalid regular expression: {s}", .{msg}));
                const lit = try p.a.create(ast.RegexLit);
                lit.* = .{ .pattern = pattern, .flags = flags, .re = re };
                p.tok = rt;
                try p.advance();
                return p.newExpr(t.line, .{ .regex = lit });
            },
            .ident => {
                const name = t.name();
                try p.checkIdent(name, t.line);
                p.noteName(name);
                try p.advance();
                return p.newExpr(t.line, .{ .ident = name });
            },
            .kw_this => {
                try p.advance();
                return p.newExpr(t.line, .this);
            },
            .kw_null => {
                try p.advance();
                return p.newExpr(t.line, .null_);
            },
            .kw_true => {
                try p.advance();
                return p.newExpr(t.line, .true_);
            },
            .kw_false => {
                try p.advance();
                return p.newExpr(t.line, .false_);
            },
            .kw_function => {
                try p.advance();
                const generator = try p.eat(.star);
                var name: ?[]const u8 = null;
                if (p.tok.tag == .ident) {
                    name = p.tok.name();
                    // The name is bound inside: `yield` names no
                    // generator expression, and any other function.
                    try p.checkIdentIn(name.?, p.tok.line, generator);
                    try p.advance();
                }
                const f = try p.functionRest(t.start, t.line, name, .normal, name != null, generator);
                if (name) |n| if (f.strict and (std.mem.eql(u8, n, "eval") or std.mem.eql(u8, n, "arguments")))
                    return p.failAt(t.line, "syntax error: a strict function cannot be named eval or arguments");
                return p.newExpr(t.line, .{ .func = f });
            },
            .lparen => {
                try p.advance();
                const e = try p.expression(false);
                _ = try p.expect(.rparen, ")");
                e.paren = true;
                return e;
            },
            .lbracket => return p.arrayLiteral(),
            .lbrace => return p.objectLiteral(),
            .kw_class => {
                try p.advance();
                var name: ?[]const u8 = null;
                if (p.tok.tag == .ident) {
                    name = p.tok.name();
                    try p.checkClassName(name.?, p.tok.line);
                    try p.advance();
                }
                return p.newExpr(t.line, .{ .class_ = try p.classTail(t, name) });
            },
            .kw_super => {
                try p.advance();
                switch (p.tok.tag) {
                    .dot => {
                        if (!p.fc.super_prop) return p.fail("'super' outside a method", .{});
                        try p.advance();
                        return p.newExpr(t.line, .{ .super_member = try p.memberName() });
                    },
                    .lbracket => {
                        if (!p.fc.super_prop) return p.fail("'super' outside a method", .{});
                        try p.advance();
                        const k = try p.expression(false);
                        _ = try p.expect(.rbracket, "]");
                        return p.newExpr(t.line, .{ .super_index = k });
                    },
                    .lparen => {
                        if (!p.fc.super_call) return p.fail("'super()' outside a derived class's constructor", .{});
                        return p.newExpr(t.line, .{ .super_call = try p.arguments() });
                    },
                    else => return p.err(". [ or ( after super"),
                }
            },
            .kw_import => return p.fail("modules are not supported", .{}),
            else => return p.err("an expression"),
        }
    }

    fn arrayLiteral(p: *Parser) Error!*Expr {
        const t = p.tok;
        try p.advance();
        var items: std.ArrayList(?*Expr) = .empty;
        var rest_comma = false;
        while (true) {
            if (try p.eat(.rbracket)) break;
            if (p.tok.tag == .comma) {
                try p.advance();
                try items.append(p.a, null);
                continue;
            }
            const spread = p.tok.tag == .ellipsis;
            if (spread) {
                const st = p.tok;
                try p.advance();
                try items.append(p.a, try p.newExpr(st.line, .{ .spread = try p.assignment(false) }));
            } else try items.append(p.a, try p.assignment(false));
            if (try p.eat(.rbracket)) break;
            _ = try p.expect(.comma, ", or ]");
            rest_comma = spread;
        }
        const e = try p.newExpr(t.line, .{ .array = try items.toOwnedSlice(p.a) });
        e.rest_comma = rest_comma;
        return e;
    }

    fn objectLiteral(p: *Parser) Error!*Expr {
        const t = p.tok;
        try p.advance();
        var props: std.ArrayList(ast.Prop) = .empty;
        var protos: usize = 0;
        while (!try p.eat(.rbrace)) {
            const kt = p.tok;
            // get/set accessors (not `get: ...`, `get() {}`, `get,` ...).
            if (kt.tag == .ident and !kt.escaped and (std.mem.eql(u8, kt.name(), "get") or std.mem.eql(u8, kt.name(), "set"))) {
                const n = try p.peek2();
                switch (n.tag) {
                    .colon, .comma, .rbrace, .lparen, .assign => {},
                    else => {
                        try p.advance();
                        const key = try p.propertyName();
                        const getter = std.mem.eql(u8, kt.name(), "get");
                        const f = try p.functionRest(kt.start, kt.line, keyName(key), if (getter) .getter else .setter, false, false);
                        try props.append(p.a, .{ .kind = if (getter) .get else .set, .key = key, .value = try p.newExpr(kt.line, .{ .func = f }) });
                        if (p.tok.tag != .rbrace) _ = try p.expect(.comma, ", or }");
                        continue;
                    },
                }
            }
            if (kt.tag == .ellipsis) return p.fail("object spread is not supported", .{});
            if (kt.tag == .star) {
                // A generator method.
                try p.advance();
                const key = try p.propertyName();
                if (p.tok.tag != .lparen) return p.err("(");
                const f = try p.functionRest(kt.start, kt.line, keyName(key), .method, false, true);
                try props.append(p.a, .{ .kind = .init, .key = key, .value = try p.newExpr(kt.line, .{ .func = f }), .method = true });
                if (p.tok.tag != .rbrace) _ = try p.expect(.comma, ", or }");
                continue;
            }
            const key = try p.propertyName();
            if (try p.eat(.colon)) {
                const v = try p.assignment(false);
                try props.append(p.a, .{ .kind = .init, .key = key, .value = v });
                if (key == .name and std.mem.eql(u8, key.name, "__proto__")) {
                    protos += 1;
                    // An error unless the literal is a pattern.
                    if (protos == 2) {
                        p.cover_init += 1;
                        p.cover_msg = "duplicate __proto__ property";
                    }
                }
            } else if (p.tok.tag == .lparen) {
                const f = try p.functionRest(kt.start, kt.line, keyName(key), .method, false, false);
                try props.append(p.a, .{ .kind = .init, .key = key, .value = try p.newExpr(kt.line, .{ .func = f }), .method = true });
            } else {
                // Shorthand `{a}` or a cover `{a = 1}`.
                if (kt.tag != .ident or key != .name) return p.err(":");
                const name = key.name;
                try p.checkIdent(name, kt.line);
                p.noteName(name);
                const ref = try p.newExpr(kt.line, .{ .ident = name });
                if (p.tok.tag == .assign) {
                    try p.advance();
                    const def = try p.assignment(false);
                    p.cover_init += 1;
                    p.cover_msg = "invalid shorthand property initializer";
                    const as = try p.newExpr(kt.line, .{ .assign = .{ .op = null, .target = ref, .value = def } });
                    try props.append(p.a, .{ .kind = .init, .key = key, .value = as, .shorthand = true });
                } else try props.append(p.a, .{ .kind = .init, .key = key, .value = ref, .shorthand = true });
            }
            if (p.tok.tag != .rbrace) _ = try p.expect(.comma, ", or }");
        }
        return p.newExpr(t.line, .{ .object = try props.toOwnedSlice(p.a) });
    }

    fn keyName(k: ast.PropKey) ?[]const u8 {
        return switch (k) {
            .name => |n| n,
            .computed => null,
        };
    }

    fn template(p: *Parser, tagged: bool) Error!*const ast.Template {
        var strings: std.ArrayList(?[]const u8) = .empty;
        var raws: std.ArrayList([]const u8) = .empty;
        var exprs: std.ArrayList(*Expr) = .empty;
        var cur = p.tok;
        while (true) {
            if (cur.text == null and !tagged) return p.failAt(cur.line, "syntax error: invalid escape in a template");
            try strings.append(p.a, cur.text);
            try raws.append(p.a, cur.raw);
            if (cur.tag == .template_full or cur.tag == .template_tail) break;
            try p.advance();
            try exprs.append(p.a, try p.expression(false));
            if (p.tok.tag != .rbrace) return p.err("} in a template");
            cur = p.lx.templateContinue(p.tok.start, p.tok.line) catch |e| return p.lexError(e);
            p.tok = cur;
        }
        try p.advance();
        const tpl = try p.a.create(ast.Template);
        tpl.* = .{ .strings = try strings.toOwnedSlice(p.a), .raws = try raws.toOwnedSlice(p.a), .exprs = try exprs.toOwnedSlice(p.a) };
        return tpl;
    }
};

/// The first name of `names` that one before it has (with a set for
/// many).
fn firstDuplicate(a: Allocator, names: []const []const u8) Error!?[]const u8 {
    var ix: NameIndex = .{};
    for (names, 0..) |n, i| if (try ix.find(a, names[0..i], n) != null) return n;
    return null;
}

/// The names a pattern binds.
pub fn boundNames(a: Allocator, pat: *const Pattern, out: *std.ArrayList([]const u8)) Error!void {
    switch (pat.*) {
        .ident => |n| try out.append(a, n),
        .expr => {},
        .array => |x| {
            for (x.elems) |e| if (e) |el| try boundNames(a, el.target, out);
            if (x.rest) |r| try boundNames(a, r, out);
        },
        .object => |x| {
            for (x.props) |pp| try boundNames(a, pp.target, out);
            if (x.rest) |r| try boundNames(a, r, out);
        },
    }
}

fn newParser(a: Allocator, src: []const u8, d: *Diag, fc: *FnCtx, opts: Options) Parser {
    return .{
        .a = a,
        .lx = .{ .a = a, .src = src },
        .tok = .{ .tag = .eof, .start = 0, .end = 0, .line = 1 },
        .d = d,
        .budget = opts.budget,
        .fc = fc,
        .bc = fc.top,
        .funcs = if (opts.name_funcs) .empty else null,
    };
}

/// Parse a script (or eval code); error.ScriptError (described in `d`)
/// when it is not valid.
pub fn parse(a: Allocator, src: []const u8, d: *Diag, opts: Options) Error!ast.Script {
    if (src.len > max_source) {
        d.message = "the script is too long";
        d.line = 0;
        return error.ScriptError;
    }
    const top = try a.create(BlockCtx);
    top.* = .{ .parent = null, .top = true };
    var fc: FnCtx = .{ .parent = null, .strict = opts.strict, .is_fn = false, .top = top, .super_prop = opts.super_prop, .super_call = opts.super_call, .new_target = opts.new_target };
    var p = newParser(a, src, d, &fc, opts);
    try p.advance();
    const prologue = try p.directives();
    var body = prologue.stmts;
    var rest = try p.statementList(.eof);
    try body.appendSlice(a, rest.items);
    rest.clearRetainingCapacity();
    if (p.tok.tag != .eof) return p.err("a statement");
    const params: Parser.Params = .{ .list = &.{}, .rest = null, .names = &.{}, .simple = true, .length = 0, .line = 1 };
    const f = try p.makeFunc(0, @intCast(src.len), 1, null, .normal, false, params, body.items);
    f.uses_args = fc.uses_args;
    return .{ .top = f, .funcs = if (p.funcs) |list| list.items else &.{}, .source = src, .tagged = p.tagged };
}

/// The Function constructor (and GeneratorFunction's): parameters and
/// body, each parsed on its own, then the whole as one function. With
/// `funcs`, every function made (Options.name_funcs).
pub fn parseFunction(a: Allocator, params_src: []const u8, body_src: []const u8, d: *Diag, budget: ?*const sandbox.Budget, generator: bool, funcs: ?*[]const *Func) Error!*Func {
    if (params_src.len + body_src.len > max_source) {
        d.message = "the function is too long";
        return error.ScriptError;
    }
    {
        // The parameters alone.
        const top = try a.create(BlockCtx);
        top.* = .{ .parent = null, .top = true };
        var fc: FnCtx = .{ .parent = null, .strict = false, .is_fn = true, .top = top, .yield_kw = generator, .no_yield = generator, .new_target = true };
        var p = newParser(a, params_src, d, &fc, .{ .budget = budget });
        try p.advance();
        _ = try p.formalParameters(.eof);
        if (p.tok.tag != .eof) return p.err("a parameter");
    }
    {
        // The body alone.
        const top = try a.create(BlockCtx);
        top.* = .{ .parent = null, .top = true };
        var fc: FnCtx = .{ .parent = null, .strict = false, .is_fn = true, .top = top, .yield_kw = generator, .new_target = true };
        var p = newParser(a, body_src, d, &fc, .{ .budget = budget });
        try p.advance();
        _ = try p.directives();
        _ = try p.statementList(.eof);
        if (p.tok.tag != .eof) return p.err("a statement");
    }
    const src = try std.mem.concat(a, u8, &.{ if (generator) "function* anonymous(" else "function anonymous(", params_src, "\n) {\n", body_src, "\n}" });
    const top = try a.create(BlockCtx);
    top.* = .{ .parent = null, .top = true };
    var fc: FnCtx = .{ .parent = null, .strict = false, .is_fn = false, .top = top };
    var p = newParser(a, src, d, &fc, .{ .budget = budget, .name_funcs = funcs != null });
    try p.advance();
    const t = p.tok;
    try p.advance();
    if (generator) try p.advance(); // *
    try p.advance(); // anonymous
    const f = try p.functionRest(t.start, 1, "anonymous", .normal, false, generator);
    if (p.tok.tag != .eof) return p.err("the end");
    if (funcs) |out| out.* = p.funcs.?.items;
    return f;
}

test "parser smoke" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var d: Diag = .{};
    _ = try parse(arena.allocator(), "var a = 1; function f(x, y) { return x + y; } a = f(1, 2);", &d, .{});
}
