//! Statements and expressions of the JavaScript interpreter: a tree
//! walker over the syntax tree of parse.zig, with completion values,
//! references and declaration instantiation as the specification has
//! them (eval and the Function constructor included).

const std = @import("std");
const sandbox = @import("../sandbox.zig");
const ast = @import("ast.zig");
const num = @import("num.zig");
const parse = @import("parse.zig");
const ustr = @import("str.zig");
const I = @import("interp.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Env = I.Env;
const Binding = I.Binding;
const Key = I.Key;
const Err = I.Err;
const Attrs = I.Attrs;
const Desc = I.Desc;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Pattern = ast.Pattern;

// Running code

/// Run global code (a script).
pub fn runScript(it: *Interp, script: ast.Script) Err!Value {
    const f = script.top;
    it.strict = f.strict;
    it.var_env = it.global_obj_env;
    try globalDeclarations(it, f.vars, f.funcs, f.lex, it.global_env, false);
    const r = try execList(it, it.global_env, f.body);
    it.flow = .normal;
    return r orelse .undefined;
}

fn globalDeclarations(it: *Interp, vars: []const []const u8, funcs: []const *ast.Func, lex: []const ast.LexName, fenv: *Env, from_eval: bool) Err!void {
    const g = it.global;
    const f: struct { vars: @TypeOf(vars), funcs: @TypeOf(funcs), lex: @TypeOf(lex) } = .{ .vars = vars, .funcs = funcs, .lex = lex };
    for (f.lex) |l| {
        if (it.global_env.find(l.name) != null and !it.redeclare) return it.throwError(.syntax_error, "redeclaration of '{s}'", .{l.name});
        if (try it.getOwn(g, Key.of(l.name))) |p| if (!p.attrs.configurable)
            return it.throwError(.syntax_error, "redeclaration of '{s}'", .{l.name});
    }
    for (f.vars) |n| if (it.global_env.find(n)) |_| return it.throwError(.syntax_error, "redeclaration of '{s}'", .{n});
    // Every declaration is checked before any is made.
    for (f.funcs) |fd| {
        const name = fd.name.?;
        const cur = try it.getOwn(g, Key.of(name));
        const ok = if (cur) |c|
            c.attrs.configurable or (!c.attrs.accessor and c.attrs.writable and c.attrs.enumerable)
        else
            g.extensible;
        if (!ok) return it.throwError(.type_error, "cannot declare global function '{s}'", .{name});
    }
    for (f.vars) |n| {
        if (!g.extensible and !try it.hasOwn(g, Key.of(n))) return it.throwError(.type_error, "cannot declare global variable '{s}'", .{n});
    }
    for (f.funcs) |fd| {
        const fo = try it.newClosure(fd, fenv, null);
        const key = Key.of(fd.name.?);
        const cur = try it.getOwn(g, key);
        if (cur == null or cur.?.attrs.configurable) {
            _ = try it.defineOwn(g, key, Desc.data(.{ .object = fo }, .{ .writable = true, .enumerable = true, .configurable = from_eval }), true);
        } else {
            _ = try it.defineOwn(g, key, .{ .value = .{ .object = fo } }, true);
        }
    }
    for (f.vars) |n| {
        const key = Key.of(n);
        if (try it.hasOwn(g, key)) continue;
        _ = try it.defineOwn(g, key, Desc.data(.undefined, .{ .writable = true, .enumerable = true, .configurable = from_eval }), true);
    }
    for (f.lex) |l| {
        const b: Binding = .{ .name = l.name, .init = false, .mutable = l.kind != .const_, .lexical = true };
        // Declared again (Interp.redeclare): the binding starts over.
        if (it.global_env.find(l.name)) |i| {
            it.global_env.binds.items[i] = b;
        } else _ = try it.global_env.add(it.a, b);
    }
}

const Saved = struct { this: Value, strict: bool, var_env: *Env, in_params: bool };

fn save(it: *Interp) Saved {
    return .{ .this = it.this_val, .strict = it.strict, .var_env = it.var_env, .in_params = it.in_params };
}

fn restore(it: *Interp, s: Saved) void {
    it.this_val = s.this;
    it.strict = s.strict;
    it.var_env = s.var_env;
    it.in_params = s.in_params;
}

/// Call a script function (ES5 10.4.3 and the declaration binding
/// instantiation of 10.5, with ES2015 parameters).
pub fn callScript(it: *Interp, fo: *Object, f: *const ast.Func, parent: *Env, this: Value, args: []const Value) Err!Value {
    const saved = save(it);
    defer restore(it, saved);
    it.strict = f.strict;
    it.in_params = false;
    if (f.kind == .arrow) {
        it.this_val = this;
    } else if (f.strict) {
        it.this_val = this;
    } else it.this_val = switch (this) {
        .undefined, .null => .{ .object = it.global },
        .object => this,
        else => .{ .object = try it.toObject(this) },
    };
    const env = try it.a.create(Env);
    env.* = .{ .parent = parent };
    const with_args = needsArguments(f);
    try env.binds.ensureTotalCapacityPrecise(it.a, f.param_names.len + @intFromBool(with_args) + f.vars.len + f.funcs.len + f.lex.len);
    it.var_env = env;
    var var_env = env;
    if (f.simple) {
        for (f.param_names, 0..) |name, i| {
            const v = if (i < args.len) args[i] else .undefined;
            if (env.find(name)) |bi| {
                env.binds.items[bi].value = v;
            } else _ = try env.add(it.a, .{ .name = name, .value = v });
        }
        if (with_args) {
            const ao = try makeArguments(it, fo, f, env, args, !f.strict);
            _ = try env.add(it.a, .{ .name = "arguments", .value = .{ .object = ao }, .mutable = !f.strict });
        }
    } else {
        for (f.param_names) |name| if (env.find(name) == null) {
            _ = try env.add(it.a, .{ .name = name, .init = false });
        };
        if (with_args) {
            const ao = try makeArguments(it, fo, f, env, args, false);
            _ = try env.add(it.a, .{ .name = "arguments", .value = .{ .object = ao }, .mutable = !f.strict });
        }
        it.in_params = true;
        for (f.params, 0..) |p, i| {
            var v = if (i < args.len) args[i] else .undefined;
            if (p.default) |d| {
                if (v == .undefined) v = try evalNamed(it, env, d, patternName(p.target));
            }
            try bindPattern(it, env, p.target, v, .init);
        }
        if (f.rest) |r| {
            const rest = if (args.len > f.params.len) args[f.params.len..] else &.{};
            try bindPattern(it, env, r, .{ .object = try it.newArray(rest) }, .init);
        }
        it.in_params = false;
        if (paramExpressions(f)) {
            // Closures in parameter defaults do not see the body's vars.
            var_env = try it.a.create(Env);
            var_env.* = .{ .parent = env };
            it.var_env = var_env;
            for (f.vars) |name| {
                const v = if (env.find(name)) |bi| env.binds.items[bi].value else Value.undefined;
                _ = try var_env.add(it.a, .{ .name = name, .value = v });
            }
        }
    }
    for (f.vars) |name| if (var_env.find(name) == null) {
        _ = try var_env.add(it.a, .{ .name = name });
    };
    for (f.funcs) |fd| {
        const v: Value = .{ .object = try it.newClosure(fd, var_env, null) };
        if (var_env.find(fd.name.?)) |bi| {
            var_env.binds.items[bi].value = v;
            var_env.binds.items[bi].init = true;
        } else _ = try var_env.add(it.a, .{ .name = fd.name.?, .value = v });
    }
    for (f.lex) |l| _ = try var_env.add(it.a, .{ .name = l.name, .init = false, .mutable = l.kind != .const_, .lexical = true });
    for (f.body) |s| {
        _ = try execStmt(it, var_env, s);
        if (it.flow != .normal) {
            const ret = it.flow == .return_;
            it.flow = .normal;
            it.label = null;
            if (ret) {
                const v = it.ret;
                it.ret = .undefined;
                return v;
            }
            break;
        }
    }
    return .undefined;
}

fn needsArguments(f: *const ast.Func) bool {
    if (f.kind == .arrow or !f.uses_args) return false;
    for (f.param_names) |n| if (std.mem.eql(u8, n, "arguments")) return false;
    // A function or lexical `arguments` in the body hides the object,
    // unless the parameters have expressions that may see it.
    if (!paramExpressions(f)) {
        for (f.funcs) |g| if (std.mem.eql(u8, g.name.?, "arguments")) return false;
        for (f.lex) |l| if (std.mem.eql(u8, l.name, "arguments")) return false;
    }
    return true;
}

fn paramExpressions(f: *const ast.Func) bool {
    if (f.simple) return false;
    for (f.params) |p| if (p.default != null or patternExpressions(p.target)) return true;
    if (f.rest) |r| return patternExpressions(r);
    return false;
}

fn patternExpressions(p: *const Pattern) bool {
    return switch (p.*) {
        .ident, .expr => false,
        .array => |arr| blk: {
            for (arr.elems) |el| if (el) |e| if (e.default != null or patternExpressions(e.target)) break :blk true;
            break :blk if (arr.rest) |r| patternExpressions(r) else false;
        },
        .object => |o| blk: {
            for (o.props) |pp| if (pp.key == .computed or pp.default != null or patternExpressions(pp.target)) break :blk true;
            break :blk if (o.rest) |r| patternExpressions(r) else false;
        },
    };
}

/// The arguments object (ES5 10.6): mapped to the parameters in sloppy
/// functions with simple parameters.
fn makeArguments(it: *Interp, fo: *Object, f: *const ast.Func, env: *Env, args: []const Value, mapped: bool) Err!*Object {
    const o = try it.newPlain();
    o.class = .arguments;
    var map: []?u32 = &.{};
    if (mapped and args.len > 0) {
        map = try it.a.alloc(?u32, args.len);
        @memset(map, null);
        var i = @min(f.param_names.len, args.len);
        while (i > 0) {
            i -= 1;
            const name = f.param_names[i];
            // A later parameter of the same name takes the binding.
            var later = false;
            for (f.param_names[i + 1 ..]) |m| if (std.mem.eql(u8, m, name)) {
                later = true;
            };
            if (!later) map[i] = env.find(name);
        }
    }
    o.data = .{ .arguments = .{ .env = env, .map = map } };
    for (args, 0..) |v, i| {
        _ = try o.props.add(it.a, .{ .key = try std.fmt.allocPrint(it.a, "{d}", .{i}), .value = v, .attrs = Attrs.all });
    }
    if (args.len > 0) o.index_props = true;
    _ = try o.props.add(it.a, .{ .key = "length", .value = Value.num(@floatFromInt(args.len)), .attrs = Attrs.hidden });
    if (mapped) {
        _ = try o.props.add(it.a, .{ .key = "callee", .value = .{ .object = fo }, .attrs = Attrs.hidden });
    } else {
        const thrower = try it.intrinsic(.throw_type_error);
        _ = try o.props.add(it.a, .{ .key = "callee", .getter = thrower, .setter = thrower, .attrs = .{ .accessor = true } });
    }
    return o;
}

/// Source text run as a script of its own in the realm, from within a
/// run (a host's way for scripts to run more scripts, as test262's
/// $262.evalScript): its declarations are global ones, as a script's.
pub fn evalScript(it: *Interp, src: []const u8) Err!Value {
    var d: sandbox.Diag = .{};
    try it.step(src.len / 32 + 1);
    const script = parse.parse(it.a, src, &d, .{ .budget = it.budget, .name_funcs = it.code_log != null }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooDeep => return error.TooDeep,
        error.ScriptError => return it.throwError(.syntax_error, "{s}", .{stripPrefix(d.message)}),
    };
    try logCode(it, .script, src, "", script.funcs);
    const saved = save(it);
    defer restore(it, saved);
    it.this_val = .{ .object = it.global };
    return runScript(it, script);
}

/// Eval code (ES5 10.4.2): `direct` runs in the caller's scope.
pub fn evalCode(it: *Interp, env0: *Env, src: []const u8, direct: bool) Err!Value {
    var d: sandbox.Diag = .{};
    try it.step(src.len / 32 + 1);
    const strict = direct and it.strict;
    const script = parse.parse(it.a, src, &d, .{ .strict = strict, .budget = it.budget, .name_funcs = it.code_log != null }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooDeep => return error.TooDeep,
        error.ScriptError => return it.throwError(.syntax_error, "{s}", .{stripPrefix(d.message)}),
    };
    try logCode(it, if (strict) .strict_eval else .eval, src, "", script.funcs);
    const f = script.top;
    const saved = save(it);
    defer restore(it, saved);
    const env = if (direct) env0 else it.global_env;
    if (!direct) {
        it.this_val = .{ .object = it.global };
        it.var_env = it.global_obj_env;
    }
    const lex_env = try it.a.create(Env);
    lex_env.* = .{ .parent = env };
    const var_env = if (f.strict) lex_env else it.var_env;
    it.strict = f.strict;
    if (!f.strict) {
        // A var may not hoist over a let of the same name.
        for (f.vars) |name| {
            var e: ?*Env = env;
            while (e) |x| : (e = x.parent) {
                if (x == var_env) break;
                if (x.obj == null) if (x.find(name)) |bi| if (x.binds.items[bi].lexical)
                    return it.throwError(.syntax_error, "redeclaration of '{s}'", .{name});
            }
            if (var_env.obj != null and it.global_env.find(name) != null)
                return it.throwError(.syntax_error, "redeclaration of '{s}'", .{name});
        }
    }
    if (!f.strict and direct and it.in_params) {
        // The vars of eval in parameter expressions belong outside the
        // parameters: one may not have the name of a parameter (or of
        // `arguments`).
        for (f.vars) |name| if (it.var_env.find(name) != null)
            return it.throwError(.syntax_error, "eval in parameters cannot redeclare '{s}'", .{name});
        for (f.funcs) |fd| if (it.var_env.find(fd.name.?) != null)
            return it.throwError(.syntax_error, "eval in parameters cannot redeclare '{s}'", .{fd.name.?});
    }
    if (var_env.obj != null) {
        try globalDeclarations(it, f.vars, f.funcs, &.{}, lex_env, true);
    } else {
        for (f.funcs) |fd| {
            const v: Value = .{ .object = try it.newClosure(fd, lex_env, null) };
            if (var_env.find(fd.name.?)) |bi| {
                var_env.binds.items[bi].value = v;
            } else _ = try var_env.add(it.a, .{ .name = fd.name.?, .value = v, .deletable = true });
        }
        for (f.vars) |name| if (var_env.find(name) == null) {
            _ = try var_env.add(it.a, .{ .name = name, .deletable = true });
        };
    }
    for (f.lex) |l| _ = try lex_env.add(it.a, .{ .name = l.name, .init = false, .mutable = l.kind != .const_, .lexical = true });
    it.var_env = var_env;
    const r = try execList(it, lex_env, f.body);
    it.flow = .normal;
    return r orelse .undefined;
}

/// Code parsed in a Context, for it to name the functions (only code
/// with functions other than its top level).
pub fn logCode(it: *Interp, kind: ast.Code.Kind, text: []const u8, params: []const u8, funcs: []const *ast.Func) error{OutOfMemory}!void {
    const log = it.code_log orelse return;
    if (funcs.len < 2 and kind != .function) return;
    try log.append(it.a, .{ .kind = kind, .text = text, .params = params, .funcs = funcs });
}

fn stripPrefix(msg: []const u8) []const u8 {
    const p = "syntax error: ";
    return if (std.mem.startsWith(u8, msg, p)) msg[p.len..] else msg;
}

/// A script object (XFA `<variables>`): its source run once per run in
/// a scope of its own, as an object of its top-level names.
pub fn scriptObject(it: *Interp, key: *const anyopaque, text: []const u8, javascript: bool) Err!*Object {
    if (it.script_objects.get(@intFromPtr(key))) |o| return o;
    if (!javascript) return it.throwError(.type_error, "script objects in FormCalc are not supported", .{});
    var d: sandbox.Diag = .{};
    const script = parse.parse(it.a, text, &d, .{ .budget = it.budget }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooDeep => error.TooDeep,
        error.ScriptError => it.throwError(.syntax_error, "in a script object, line {d}: {s}", .{ d.line, stripPrefix(d.message) }),
    };
    const o = try it.newPlain();
    try it.script_objects.put(it.a, @intFromPtr(key), o);
    const f = script.top;
    const env = try it.a.create(Env);
    env.* = .{ .parent = it.global_env };
    for (f.vars) |name| if (env.find(name) == null) {
        _ = try env.add(it.a, .{ .name = name });
    };
    for (f.funcs) |g| {
        const v: Value = .{ .object = try it.newClosure(g, env, null) };
        if (env.find(g.name.?)) |bi| env.binds.items[bi].value = v else _ = try env.add(it.a, .{ .name = g.name.?, .value = v });
    }
    for (f.lex) |l| _ = try env.add(it.a, .{ .name = l.name, .init = false, .mutable = l.kind != .const_, .lexical = true });
    const saved = save(it);
    defer restore(it, saved);
    const line = it.line;
    defer it.line = line;
    it.strict = f.strict;
    it.var_env = env;
    try it.budget.enterCall();
    defer it.budget.leaveCall();
    _ = try execList(it, env, f.body);
    it.flow = .normal;
    for (env.binds.items) |b| if (!b.dead and b.init) try it.put(o, Key.of(b.name), b.value, false);
    return o;
}

// Statements

fn execList(it: *Interp, env: *Env, body: []const *Stmt) Err!?Value {
    var v: ?Value = null;
    for (body) |s| {
        const r = try execStmt(it, env, s);
        if (r) |x| v = x;
        if (it.flow != .normal) return v;
    }
    return v;
}

fn blockEnv(it: *Interp, env: *Env, sc: *const ast.Scope) Err!*Env {
    const e = try it.a.create(Env);
    e.* = .{ .parent = env };
    try e.binds.ensureTotalCapacityPrecise(it.a, sc.names.len + sc.funcs.len);
    for (sc.names) |l| {
        if (l.kind == .func) continue;
        _ = try e.add(it.a, .{ .name = l.name, .init = false, .mutable = l.kind != .const_, .lexical = true });
    }
    for (sc.funcs) |fd| {
        const v: Value = .{ .object = try it.newClosure(fd, e, null) };
        if (e.find(fd.name.?)) |bi| {
            e.binds.items[bi].value = v;
        } else _ = try e.add(it.a, .{ .name = fd.name.?, .value = v, .lexical = true });
    }
    return e;
}

fn execBlock(it: *Interp, env: *Env, b: ast.Block) Err!?Value {
    const e = if (b.scope) |sc| try blockEnv(it, env, sc) else env;
    return execList(it, e, b.body);
}

fn hasLabel(labels: []const []const u8, l: []const u8) bool {
    for (labels) |x| if (std.mem.eql(u8, x, l)) return true;
    return false;
}

/// After a loop body: whether the loop goes on (a `continue` for it is
/// consumed).
fn loopContinues(it: *Interp, labels: []const []const u8) bool {
    switch (it.flow) {
        .normal => return true,
        .continue_ => if (it.label == null or hasLabel(labels, it.label.?)) {
            it.flow = .normal;
            it.label = null;
            return true;
        },
        else => {},
    }
    return false;
}

/// Leaving a loop or switch: an unlabelled break ends there.
fn exitBreakable(it: *Interp) void {
    if (it.flow == .break_ and it.label == null) it.flow = .normal;
}

pub fn execStmt(it: *Interp, env: *Env, s: *const Stmt) Err!?Value {
    try it.budget.step(1);
    try it.budget.checkStack();
    it.line = s.line;
    switch (s.data) {
        .empty, .debugger => return null,
        .expr => |e| return try evalExpr(it, env, e),
        .vars => |v| {
            for (v.decls) |d| {
                if (v.kind == .var_) {
                    const init = d.init orelse continue;
                    if (d.target.* == .ident) {
                        const name = d.target.ident;
                        // The reference first (`with` may change).
                        const ref = try resolve(it, env, name);
                        const val = try evalNamed(it, env, init, name);
                        try putRef(it, ref, name, val);
                    } else try bindPattern(it, env, d.target, try evalExpr(it, env, init), .assign);
                } else {
                    const val: Value = if (d.init) |init| try evalNamed(it, env, init, patternName(d.target)) else .undefined;
                    try bindPattern(it, env, d.target, val, .init);
                }
            }
            return null;
        },
        .func => |fd| {
            if (fd.annex_b) {
                const name = fd.f.name.?;
                const bi = env.find(name) orelse return null;
                const v = env.binds.items[bi].value;
                const ve = it.var_env;
                if (ve.obj) |g| {
                    try it.put(g, Key.of(name), v, false);
                } else if (ve.find(name)) |vi| ve.binds.items[vi].value = v;
            }
            return null;
        },
        .block => |b| return execBlock(it, env, b),
        .if_ => |x| {
            if (I.Interp.toBoolean(try evalExpr(it, env, x.t))) return (try execStmt(it, env, x.y)) orelse .undefined;
            if (x.n) |n| return (try execStmt(it, env, n)) orelse .undefined;
            return .undefined;
        },
        .while_ => |w| {
            var v: Value = .undefined;
            while (true) {
                try it.step(1);
                if (!I.Interp.toBoolean(try evalExpr(it, env, w.t))) break;
                if (try execStmt(it, env, w.body)) |x| v = x;
                if (!loopContinues(it, w.labels)) {
                    exitBreakable(it);
                    return v;
                }
            }
            return v;
        },
        .do_while => |w| {
            var v: Value = .undefined;
            while (true) {
                try it.step(1);
                if (try execStmt(it, env, w.body)) |x| v = x;
                if (!loopContinues(it, w.labels)) {
                    exitBreakable(it);
                    return v;
                }
                if (!I.Interp.toBoolean(try evalExpr(it, env, w.t))) break;
            }
            return v;
        },
        .for_ => |f| return execFor(it, env, f),
        .for_in => |f| return execForIn(it, env, f),
        .break_ => |l| {
            it.flow = .break_;
            it.label = l;
            return null;
        },
        .continue_ => |l| {
            it.flow = .continue_;
            it.label = l;
            return null;
        },
        .return_ => |e| {
            it.ret = if (e) |x| try evalExpr(it, env, x) else .undefined;
            it.flow = .return_;
            return null;
        },
        .throw_ => |e| {
            const v = try evalExpr(it, env, e);
            it.line = s.line;
            return it.throwValue(v);
        },
        .try_ => |t| return execTry(it, env, t.body, t.param, t.handler, t.finalizer),
        .switch_ => |sw| return execSwitch(it, env, sw.disc, sw.cases, sw.scope),
        .labeled => |l| {
            const r = try execStmt(it, env, l.body);
            if (it.flow == .break_ and it.label != null and std.mem.eql(u8, it.label.?, l.label)) {
                it.flow = .normal;
                it.label = null;
            }
            return r;
        },
        .with => |w| {
            const o = try it.toObject(try evalExpr(it, env, w.obj));
            const e = try it.a.create(Env);
            e.* = .{ .parent = env, .obj = o, .with = true };
            return (try execStmt(it, e, w.body)) orelse .undefined;
        },
    }
}

fn copyEnv(it: *Interp, e: *Env) Err!*Env {
    const n = try it.a.create(Env);
    n.* = .{ .parent = e.parent };
    n.binds = .fromOwnedSlice(try it.a.dupe(Binding, e.binds.items));
    return n;
}

fn execFor(it: *Interp, env: *Env, f: anytype) Err!?Value {
    var loop_env = env;
    var per_iteration = false;
    if (f.scope) |sc| {
        loop_env = try blockEnv(it, env, sc);
        for (sc.names) |l| if (l.kind == .let) {
            per_iteration = true;
        };
    }
    if (f.init) |i| _ = try execStmt(it, loop_env, i);
    if (per_iteration) loop_env = try copyEnv(it, loop_env);
    var v: Value = .undefined;
    while (true) {
        try it.step(1);
        if (f.t) |t| if (!I.Interp.toBoolean(try evalExpr(it, loop_env, t))) break;
        if (try execStmt(it, loop_env, f.body)) |x| v = x;
        if (!loopContinues(it, f.labels)) {
            exitBreakable(it);
            return v;
        }
        if (per_iteration) loop_env = try copyEnv(it, loop_env);
        if (f.update) |u| _ = try evalExpr(it, loop_env, u);
    }
    return v;
}

/// Iteration over what for-of, spread and array patterns accept:
/// arrays, strings, arguments, host lists and other array-likes of the
/// built-in kinds.
const Iter = struct {
    obj: ?*Object = null,
    str: []const u8 = "",
    /// An iterator object (an array iterator) and its next method.
    iter: ?*Object = null,
    next_fn: Value = .undefined,
    i: usize = 0,
    done: bool = false,

    fn next(self: *Iter, it: *Interp) Err!?Value {
        if (self.done) return null;
        try it.step(1);
        if (self.iter) |o| {
            // Done also when next throws.
            self.done = true;
            const r = try it.call(self.next_fn, .{ .object = o }, &.{});
            if (r != .object) return it.throwError(.type_error, "the iterator result is not an object", .{});
            if (Interp.toBoolean(try it.get(r.object, .{ .str = "done" }))) return null;
            const v = try it.get(r.object, .{ .str = "value" });
            self.done = false;
            return v;
        }
        if (self.obj) |o| {
            const n = try it.lengthOf(o);
            if (self.i >= n) {
                self.done = true;
                return null;
            }
            const v = try it.get(o, .{ .idx = @intCast(self.i) });
            self.i += 1;
            return v;
        }
        if (self.i >= self.str.len) {
            self.done = true;
            return null;
        }
        _, const n = ustr.cpAt(self.str, self.i);
        const v = Value.str(self.str[self.i .. self.i + n]);
        self.i += n;
        return v;
    }

    /// IteratorClose, for a loop or pattern left before the end.
    fn close(self: *Iter, it: *Interp) Err!void {
        const o = self.iter orelse return;
        if (self.done) return;
        self.done = true;
        const f = try it.get(o, .{ .str = "return" });
        if (f == .undefined or f == .null) return;
        const r = try it.call(f, .{ .object = o }, &.{});
        if (r != .object) return it.throwError(.type_error, "the iterator result is not an object", .{});
    }

    /// IteratorClose on the way out of an exception, which stays the
    /// exception.
    fn closeQuiet(self: *Iter, it: *Interp, e: Err) void {
        if (e != error.Throw or self.iter == null or self.done) return;
        const thrown = it.thrown;
        const line = it.throw_line;
        self.close(it) catch {};
        it.thrown = thrown;
        it.throw_line = line;
    }
};

pub fn iterate(it: *Interp, v: Value) Err!Iter {
    switch (v) {
        .string => |s| return .{ .str = s },
        .object => |o| switch (o.class) {
            .array, .arguments, .list => return .{ .obj = o },
            .string => return .{ .str = o.data.prim.string },
            else => if (o.data == .array_iter) {
                const f = try it.get(o, .{ .str = "next" });
                return .{ .iter = o, .next_fn = f };
            },
        },
        else => {},
    }
    return it.throwError(.type_error, "{s} is not iterable", .{if (v == .object) "object" else I.Interp.typeOf(v)});
}

fn execForIn(it: *Interp, env: *Env, f: anytype) Err!?Value {
    // let/const names are in their temporal dead zone while the object
    // is evaluated.
    var head_env = env;
    if (f.kind) |k| if (k != .var_) {
        head_env = try it.a.create(Env);
        head_env.* = .{ .parent = env };
        var names: std.ArrayList([]const u8) = .empty;
        try parse.boundNames(it.a, f.target, &names);
        for (names.items) |n| _ = try head_env.add(it.a, .{ .name = n, .init = false, .lexical = true });
    };
    if (f.init) |init| {
        const v = try evalNamed(it, env, init, patternName(f.target));
        try bindPattern(it, env, f.target, v, .assign);
    }
    const obj = try evalExpr(it, head_env, f.obj);
    var result: Value = .undefined;
    if (f.of) {
        var iter = try iterate(it, obj);
        return forOf(it, env, f, &iter) catch |e| {
            iter.closeQuiet(it, e);
            return e;
        };
    }
    if (obj == .undefined or obj == .null) return .undefined;
    const o = try it.toObject(obj);
    const keys = try enumerate(it, o);
    for (keys) |k| {
        // Deleted before its turn: skipped.
        if (!try it.hasProperty(o, k)) continue;
        const r = try forBody(it, env, f, try it.keyValue(k)) orelse continue;
        if (r.stop) return r.v orelse result;
        if (r.v) |y| result = y;
    }
    return result;
}

fn forOf(it: *Interp, env: *Env, f: anytype, iter: *Iter) Err!?Value {
    var result: Value = .undefined;
    while (try iter.next(it)) |x| {
        const r = try forBody(it, env, f, x) orelse continue;
        if (r.stop) {
            try iter.close(it);
            return r.v orelse result;
        }
        if (r.v) |y| result = y;
    }
    return result;
}

const BodyResult = struct { v: ?Value, stop: bool };

fn forBody(it: *Interp, env: *Env, f: anytype, x: Value) Err!?BodyResult {
    try it.step(1);
    var iter_env = env;
    if (f.kind) |k| if (k != .var_) {
        iter_env = try it.a.create(Env);
        iter_env.* = .{ .parent = env };
        var names: std.ArrayList([]const u8) = .empty;
        try parse.boundNames(it.a, f.target, &names);
        for (names.items) |n| _ = try iter_env.add(it.a, .{ .name = n, .init = false, .mutable = k != .const_, .lexical = true });
    };
    const mode: BindMode = if (f.kind != null and f.kind.? != .var_) .init else .assign;
    try bindPattern(it, iter_env, f.target, x, mode);
    const r = try execStmt(it, iter_env, f.body);
    if (!loopContinues(it, f.labels)) {
        exitBreakable(it);
        return .{ .v = r, .stop = true };
    }
    return .{ .v = r, .stop = false };
}

/// The keys for-in visits: enumerable string keys of the object and its
/// prototypes, each once, the nearest object's first.
pub fn enumerate(it: *Interp, o0: *Object) Err![]Key {
    var out: std.ArrayList(Key) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var o: ?*Object = o0;
    var depth: usize = 0;
    while (o) |x| : (o = x.proto) {
        depth += 1;
        if (depth > 100_000) break;
        const keys = try it.ownKeys(x, false);
        try it.step(keys.len / 8 + 1);
        for (keys) |k| {
            var buf: [10]u8 = undefined;
            const t = k.text(&buf);
            if (seen.contains(t)) continue;
            const owned = if (k == .idx) try it.a.dupe(u8, t) else t;
            try seen.put(it.a, owned, {});
            const p = (try it.getOwn(x, k)) orelse continue;
            if (p.attrs.enumerable) try out.append(it.a, k);
        }
    }
    return out.items;
}

fn execTry(it: *Interp, env: *Env, body: ast.Block, param: ?*Pattern, handler: ?ast.Block, finalizer: ?ast.Block) Err!?Value {
    var result: ?Value = null;
    var pending = false;
    var pending_val: Value = .undefined;
    var pending_line: u32 = 0;
    result = execBlock(it, env, body) catch |e| blk: {
        if (e != error.Throw) return e;
        if (handler) |h| {
            const ex = it.thrown;
            it.thrown = .undefined;
            break :blk execCatch(it, env, param, h, ex) catch |e2| {
                if (e2 != error.Throw) return e2;
                pending = true;
                pending_val = it.thrown;
                pending_line = it.throw_line;
                break :blk null;
            };
        }
        pending = true;
        pending_val = it.thrown;
        pending_line = it.throw_line;
        break :blk null;
    };
    if (finalizer) |fin| {
        const flow = it.flow;
        const label = it.label;
        const ret = it.ret;
        it.flow = .normal;
        it.label = null;
        const fr = try execBlock(it, env, fin);
        if (it.flow != .normal) return fr orelse .undefined;
        it.flow = flow;
        it.label = label;
        it.ret = ret;
    }
    if (pending) {
        it.thrown = pending_val;
        it.throw_line = pending_line;
        return error.Throw;
    }
    return result orelse .undefined;
}

fn execCatch(it: *Interp, env: *Env, param: ?*Pattern, h: ast.Block, ex: Value) Err!?Value {
    var e = env;
    if (param) |p| {
        e = try it.a.create(Env);
        e.* = .{ .parent = env };
        var names: std.ArrayList([]const u8) = .empty;
        try parse.boundNames(it.a, p, &names);
        for (names.items) |n| _ = try e.add(it.a, .{ .name = n, .init = false });
        try bindPattern(it, e, p, ex, .init);
    }
    return (try execBlock(it, e, h)) orelse .undefined;
}

fn execSwitch(it: *Interp, env: *Env, disc: *Expr, cases: []const ast.Case, scope: ?*const ast.Scope) Err!?Value {
    const d = try evalExpr(it, env, disc);
    const e = if (scope) |sc| try blockEnv(it, env, sc) else env;
    var start: ?usize = null;
    var default: ?usize = null;
    for (cases, 0..) |c, i| {
        const t = c.t orelse {
            default = i;
            continue;
        };
        try it.step(1);
        if (I.strictEquals(d, try evalExpr(it, e, t))) {
            start = i;
            break;
        }
    }
    const from = start orelse default orelse return .undefined;
    var v: Value = .undefined;
    for (cases[from..]) |c| {
        for (c.body) |s| {
            if (try execStmt(it, e, s)) |x| v = x;
            if (it.flow != .normal) {
                exitBreakable(it);
                return v;
            }
        }
    }
    return v;
}

// References

pub const Ref = union(enum) {
    binding: struct { env: *Env, i: u32 },
    object: struct { obj: *Object, with: bool },
    unresolved,
};

pub fn resolve(it: *Interp, env: *Env, name: []const u8) Err!Ref {
    var e: ?*Env = env;
    while (e) |x| : (e = x.parent) {
        if (x.obj) |o| {
            if (try it.hasProperty(o, Key.of(name))) return .{ .object = .{ .obj = o, .with = x.with } };
        } else if (x.find(name)) |i| return .{ .binding = .{ .env = x, .i = i } };
    }
    return .unresolved;
}

fn getRef(it: *Interp, ref: Ref, name: []const u8) Err!Value {
    switch (ref) {
        .binding => |b| {
            const x = &b.env.binds.items[b.i];
            if (!x.init) return it.throwError(.reference_error, "cannot access '{s}' before initialization", .{name});
            return x.value;
        },
        .object => |o| return it.get(o.obj, Key.of(name)),
        .unresolved => {
            if (it.host.lookup(it.a, try ustr.toUtf8(it.a, name), .none) catch |e| return it.hostError(e)) |hv| return it.fromHost(hv);
            return it.throwError(.reference_error, "{s} is not defined", .{name});
        },
    }
}

fn putRef(it: *Interp, ref: Ref, name: []const u8, v: Value) Err!void {
    switch (ref) {
        .binding => |b| {
            const x = &b.env.binds.items[b.i];
            if (!x.init) return it.throwError(.reference_error, "cannot access '{s}' before initialization", .{name});
            if (!x.mutable) {
                if (x.silent and !it.strict) return;
                return it.throwError(.type_error, "assignment to constant variable '{s}'", .{name});
            }
            x.value = v;
        },
        .object => |o| {
            // Strict code may not recreate a binding deleted meanwhile.
            if (it.strict and !try it.hasProperty(o.obj, Key.of(name)))
                return it.throwError(.reference_error, "{s} is not defined", .{name});
            try it.put(o.obj, Key.of(name), v, it.strict);
        },
        .unresolved => {
            if (it.strict) return it.throwError(.reference_error, "{s} is not defined", .{name});
            try it.put(it.global, Key.of(name), v, false);
        },
    }
}

pub fn getIdent(it: *Interp, env: *Env, name: []const u8) Err!Value {
    return getRef(it, try resolve(it, env, name), name);
}

// Patterns

const BindMode = enum { assign, init };

fn patternName(p: *const Pattern) ?[]const u8 {
    return if (p.* == .ident) p.ident else null;
}

fn initBinding(it: *Interp, env: *Env, name: []const u8, v: Value) Err!void {
    var e: ?*Env = env;
    while (e) |x| : (e = x.parent) {
        if (x.obj == null) if (x.find(name)) |bi| {
            x.binds.items[bi].value = v;
            x.binds.items[bi].init = true;
            return;
        };
    }
    return it.throwError(.reference_error, "{s} is not defined", .{name});
}

fn bindArray(it: *Interp, env: *Env, arr: anytype, iter: *Iter, mode: BindMode) Err!void {
    for (arr.elems) |el| {
        const elem = el orelse {
            _ = try iter.next(it);
            continue;
        };
        const ref = try patLRef(it, env, elem.target, mode);
        var x = (try iter.next(it)) orelse .undefined;
        if (x == .undefined) if (elem.default) |d| {
            x = try evalNamed(it, env, d, patternName(elem.target));
        };
        if (ref) |r| try putLRef(it, env, r, x) else try bindPattern(it, env, elem.target, x, mode);
    }
    if (arr.rest) |r| {
        const ref = try patLRef(it, env, r, mode);
        var rest: std.ArrayList(Value) = .empty;
        while (try iter.next(it)) |x| try rest.append(it.a, x);
        const ra: Value = .{ .object = try it.newArray(rest.items) };
        if (ref) |lr| try putLRef(it, env, lr, ra) else try bindPattern(it, env, r, ra, mode);
    }
    try iter.close(it);
}

pub fn bindPattern(it: *Interp, env: *Env, pat: *const Pattern, v: Value, mode: BindMode) Err!void {
    try it.budget.checkStack();
    switch (pat.*) {
        .ident => |name| {
            if (mode == .init) return initBinding(it, env, name, v);
            try putRef(it, try resolve(it, env, name), name, v);
        },
        .expr => |e| try assignTo(it, env, e, v),
        .array => |arr| {
            var iter = try iterate(it, v);
            bindArray(it, env, arr, &iter, mode) catch |e| {
                iter.closeQuiet(it, e);
                return e;
            };
        },
        .object => |o| {
            if (v == .undefined or v == .null) return it.throwError(.type_error, "cannot destructure {s}", .{if (v == .null) "null" else "undefined"});
            for (o.props) |p| {
                const key: Key = switch (p.key) {
                    .name => |n| Key.of(n),
                    .computed => |e| try it.toKey(try evalExpr(it, env, e)),
                };
                const ref = try patLRef(it, env, p.target, mode);
                var x = try it.getV(v, key);
                if (x == .undefined) if (p.default) |d| {
                    x = try evalNamed(it, env, d, patternName(p.target));
                };
                if (ref) |r| try putLRef(it, env, r, x) else try bindPattern(it, env, p.target, x, mode);
            }
        },
    }
}

/// An assignment target evaluated before the value it gets.
const LRef = union(enum) {
    ident: struct { ref: Ref, name: []const u8 },
    prop: struct { base: Value, key: Value },
    other: *const Expr,
};

fn evalLRef(it: *Interp, env: *Env, target: *const Expr) Err!LRef {
    return switch (target.data) {
        .ident => |name| .{ .ident = .{ .ref = try resolve(it, env, name), .name = name } },
        .member => |m| .{ .prop = .{ .base = try evalExpr(it, env, m.obj), .key = Value.str(m.name) } },
        .index => |ix| blk: {
            const base = try evalExpr(it, env, ix.obj);
            break :blk .{ .prop = .{ .base = base, .key = try evalExpr(it, env, ix.key) } };
        },
        else => .{ .other = target },
    };
}

/// The reference a destructuring assignment target makes before its
/// value is read.
fn patLRef(it: *Interp, env: *Env, pat: *const Pattern, mode: BindMode) Err!?LRef {
    if (mode != .assign) return null;
    return switch (pat.*) {
        .expr => |e| try evalLRef(it, env, e),
        .ident => |n| .{ .ident = .{ .ref = try resolve(it, env, n), .name = n } },
        else => null,
    };
}

fn putLRef(it: *Interp, env: *Env, ref: LRef, v: Value) Err!void {
    switch (ref) {
        .ident => |r| try putRef(it, r.ref, r.name, v),
        .prop => |p| {
            try checkCoercible(it, p.base, p.key);
            try it.putV(p.base, try it.toKey(p.key), v, it.strict);
        },
        .other => |e| try assignTo(it, env, e, v),
    }
}

/// Assign to a simple target expression.
fn assignTo(it: *Interp, env: *Env, target: *const Expr, v: Value) Err!void {
    switch (target.data) {
        .ident => |name| try putRef(it, try resolve(it, env, name), name, v),
        .member => |m| {
            const base = try evalExpr(it, env, m.obj);
            try it.putV(base, Key.of(m.name), v, it.strict);
        },
        .index => |ix| {
            const base = try evalExpr(it, env, ix.obj);
            const kv = try evalExpr(it, env, ix.key);
            try checkCoercible(it, base, kv);
            try it.putV(base, try it.toKey(kv), v, it.strict);
        },
        .pattern => |p| try bindPattern(it, env, p, v, .assign),
        else => return it.throwError(.reference_error, "invalid assignment target", .{}),
    }
}

fn checkCoercible(it: *Interp, base: Value, key: Value) Err!void {
    if (base == .undefined or base == .null) {
        const k = if (key == .string) key.string else if (key == .number) try num.toString(it.a, key.number) else "?";
        return it.throwError(.type_error, "cannot access property '{s}' of {s}", .{ k, if (base == .null) "null" else "undefined" });
    }
}

// Expressions

/// Evaluate with the name an anonymous function defined there takes.
fn evalNamed(it: *Interp, env: *Env, e: *const Expr, name: ?[]const u8) Err!Value {
    if (name) |n| if (e.data == .func and e.data.func.name == null) {
        return .{ .object = try it.newClosure(e.data.func, env, n) };
    };
    return evalExpr(it, env, e);
}

/// The frozen strings of a tagged template, with their raw text: one
/// object for each place in the source.
fn templateObject(it: *Interp, tpl: *const ast.Template) Err!*Object {
    const site = @intFromPtr(tpl);
    if (it.templates.get(site)) |o| return o;
    const cooked = try it.a.alloc(Value, tpl.strings.len);
    for (tpl.strings, cooked) |s, *v| v.* = if (s) |x| Value.str(x) else .undefined;
    const raw = try it.a.alloc(Value, tpl.raws.len);
    for (tpl.raws, raw) |s, *v| v.* = Value.str(s);
    const o = try it.newArray(cooked);
    const r = try it.newArray(raw);
    _ = try it.defineOwn(o, Key.of("raw"), Desc.data(.{ .object = r }, Attrs.none), true);
    for ([_]*Object{ o, r }) |x| {
        for (0..x.length) |i| _ = try it.defineOwn(x, .{ .idx = @intCast(i) }, .{ .writable = false, .configurable = false }, true);
        _ = try it.defineOwn(x, Key.of("length"), .{ .writable = false }, true);
        x.extensible = false;
    }
    try it.templates.put(it.a, site, o);
    return o;
}

fn describe(e: *const Expr) []const u8 {
    return switch (e.data) {
        .ident => |n| n,
        .member => |m| m.name,
        .this => "this",
        .call => "the call result",
        else => "expression",
    };
}

pub fn evalExpr(it: *Interp, env: *Env, e: *const Expr) Err!Value {
    switch (e.data) {
        .num => |x| return Value.num(x),
        .str => |s| return Value.str(s),
        .true_ => return Value.bool_(true),
        .false_ => return Value.bool_(false),
        .null_ => return .null,
        .this => return it.this_val,
        .ident => |name| return getIdent(it, env, name),
        else => {},
    }
    try it.budget.checkStack();
    switch (e.data) {
        .template => |t| {
            var out: std.ArrayList(u8) = .empty;
            for (t.strings, 0..) |s, i| {
                try out.appendSlice(it.a, s.?);
                if (i < t.exprs.len) {
                    const v = try evalExpr(it, env, t.exprs[i]);
                    try out.appendSlice(it.a, try it.toString(v));
                    try it.checkString(out.items.len);
                }
            }
            return Value.str(ustr.fit(u8, it.a, &out));
        },
        .regex => |r| return .{ .object = try @import("b_regexp.zig").fromLiteral(it, r) },
        .array => |items| {
            var vals: std.ArrayList(?Value) = .empty;
            try vals.ensureTotalCapacityPrecise(it.a, items.len);
            for (items) |item| {
                const x = item orelse {
                    try vals.append(it.a, null);
                    continue;
                };
                if (x.data == .spread) {
                    var iter = try iterate(it, try evalExpr(it, env, x.data.spread));
                    while (try iter.next(it)) |y| try vals.append(it.a, y);
                    if (vals.items.len > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
                } else try vals.append(it.a, try evalExpr(it, env, x));
            }
            const o = try it.newArray(&.{});
            o.elems = vals;
            o.length = @intCast(vals.items.len);
            return .{ .object = o };
        },
        .object => |props| return evalObject(it, env, props),
        .func => |f| {
            if (f.is_expr) if (f.name) |name| {
                // A named function expression sees its own name.
                const fenv = try it.a.create(Env);
                fenv.* = .{ .parent = env };
                const fo = try it.newClosure(f, fenv, null);
                _ = try fenv.add(it.a, .{ .name = name, .value = .{ .object = fo }, .mutable = false, .silent = true });
                return .{ .object = fo };
            };
            return .{ .object = try it.newClosure(f, env, null) };
        },
        .member => |m| {
            const base = try evalExpr(it, env, m.obj);
            it.line = e.line;
            return it.getV(base, Key.of(m.name));
        },
        .index => |ix| {
            const base = try evalExpr(it, env, ix.obj);
            const kv = try evalExpr(it, env, ix.key);
            it.line = e.line;
            try checkCoercible(it, base, kv);
            return it.getV(base, try it.toKey(kv));
        },
        .call => return evalCall(it, env, e),
        .tagged => |tg| {
            var this: Value = .undefined;
            var f: Value = undefined;
            switch (tg.tag.data) {
                .member, .index => {
                    const base, const key = try evalMemberRef(it, env, tg.tag);
                    f = try it.getV(base, key);
                    this = base;
                },
                .ident => |name| {
                    const ref = try resolve(it, env, name);
                    f = try getRef(it, ref, name);
                    if (ref == .object and ref.object.with) this = .{ .object = ref.object.obj };
                },
                else => f = try evalExpr(it, env, tg.tag),
            }
            const args = try it.a.alloc(Value, tg.tpl.exprs.len + 1);
            args[0] = .{ .object = try templateObject(it, tg.tpl) };
            for (tg.tpl.exprs, args[1..]) |x, *v| v.* = try evalExpr(it, env, x);
            it.line = e.line;
            if (!f.isCallable()) return it.throwError(.type_error, "{s} is not a function", .{describe(tg.tag)});
            return it.call(f, this, args);
        },
        .new => |n| {
            const f = try evalExpr(it, env, n.callee);
            const args = try evalArgs(it, env, n.args);
            it.line = e.line;
            if (f != .object or !f.object.isCtor()) return it.throwError(.type_error, "{s} is not a constructor", .{describe(n.callee)});
            return it.construct(f.object, args);
        },
        .unary => |u| return evalUnary(it, env, u.op, u.x),
        .update => |u| {
            const old, const new = switch (u.target.data) {
                .ident => |name| blk: {
                    const ref = try resolve(it, env, name);
                    const old = try it.toNumber(try getRef(it, ref, name));
                    const new = if (u.inc) old + 1 else old - 1;
                    try putRef(it, ref, name, Value.num(new));
                    break :blk .{ old, new };
                },
                .member, .index => blk: {
                    const base, const key = try evalMemberRef(it, env, u.target);
                    const old = try it.toNumber(try it.getV(base, key));
                    const new = if (u.inc) old + 1 else old - 1;
                    try it.putV(base, key, Value.num(new), it.strict);
                    break :blk .{ old, new };
                },
                else => {
                    _ = try evalExpr(it, env, u.target);
                    return it.throwError(.reference_error, "invalid increment target", .{});
                },
            };
            return Value.num(if (u.prefix) new else old);
        },
        .binary => |b| {
            const l = try evalExpr(it, env, b.l);
            const r = try evalExpr(it, env, b.r);
            it.line = e.line;
            return binary(it, b.op, l, r);
        },
        .logical => |l| {
            const x = try evalExpr(it, env, l.l);
            const t = I.Interp.toBoolean(x);
            if ((l.op == .and_) != t) return x;
            return evalExpr(it, env, l.r);
        },
        .cond => |c| {
            if (I.Interp.toBoolean(try evalExpr(it, env, c.t))) return evalExpr(it, env, c.y);
            return evalExpr(it, env, c.n);
        },
        .assign => |as| return evalAssign(it, env, as.op, as.target, as.value),
        .seq => |items| {
            var v: Value = .undefined;
            for (items) |x| v = try evalExpr(it, env, x);
            return v;
        },
        .spread => return it.throwError(.syntax_error, "unexpected spread", .{}),
        .pattern => return it.throwError(.syntax_error, "unexpected pattern", .{}),
        else => unreachable,
    }
}

/// The base and key of a member expression.
fn evalMemberRef(it: *Interp, env: *Env, e: *const Expr) Err!struct { Value, Key } {
    switch (e.data) {
        .member => |m| {
            const base = try evalExpr(it, env, m.obj);
            if (base == .undefined or base == .null) try checkCoercible(it, base, Value.str(m.name));
            return .{ base, Key.of(m.name) };
        },
        .index => |ix| {
            const base = try evalExpr(it, env, ix.obj);
            const kv = try evalExpr(it, env, ix.key);
            try checkCoercible(it, base, kv);
            return .{ base, try it.toKey(kv) };
        },
        else => unreachable,
    }
}

fn evalAssign(it: *Interp, env: *Env, op: ?ast.BinOp, target: *const Expr, value: *const Expr) Err!Value {
    switch (target.data) {
        .ident => |name| {
            const ref = try resolve(it, env, name);
            if (op) |o| {
                const old = try getRef(it, ref, name);
                const r = try evalExpr(it, env, value);
                const v = try binary(it, o, old, r);
                try putRef(it, ref, name, v);
                return v;
            }
            const v = if (target.paren) try evalExpr(it, env, value) else try evalNamed(it, env, value, name);
            try putRef(it, ref, name, v);
            return v;
        },
        .member, .index => {
            if (op) |o| {
                const base, const key = try evalMemberRef(it, env, target);
                const old = try it.getV(base, key);
                const r = try evalExpr(it, env, value);
                const v = try binary(it, o, old, r);
                try it.putV(base, key, v, it.strict);
                return v;
            }
            // The base and key are evaluated first, and checked and
            // converted only when the value is stored.
            const ref = try evalLRef(it, env, target);
            const v = try evalExpr(it, env, value);
            it.line = target.line;
            try putLRef(it, env, ref, v);
            return v;
        },
        .pattern => |p| {
            const v = try evalExpr(it, env, value);
            try bindPattern(it, env, p, v, .assign);
            return v;
        },
        .call => {
            _ = try evalExpr(it, env, target);
            return it.throwError(.reference_error, "invalid assignment target", .{});
        },
        else => return it.throwError(.reference_error, "invalid assignment target", .{}),
    }
}

fn evalArgs(it: *Interp, env: *Env, args: []const *Expr) Err![]const Value {
    if (args.len == 0) return &.{};
    for (args) |x| {
        if (x.data == .spread) break;
    } else {
        const out = try it.a.alloc(Value, args.len);
        for (args, out) |x, *v| v.* = try evalExpr(it, env, x);
        return out;
    }
    var out: std.ArrayList(Value) = .empty;
    try out.ensureTotalCapacityPrecise(it.a, args.len);
    for (args) |x| {
        if (x.data == .spread) {
            var iter = try iterate(it, try evalExpr(it, env, x.data.spread));
            while (try iter.next(it)) |y| try out.append(it.a, y);
            if (out.items.len > it.budget.limits.max_array) return it.throwError(.range_error, "too many arguments", .{});
        } else try out.append(it.a, try evalExpr(it, env, x));
    }
    return out.items;
}

fn evalCall(it: *Interp, env: *Env, e: *const Expr) Err!Value {
    const c = e.data.call;
    var this: Value = .undefined;
    var f: Value = undefined;
    switch (c.callee.data) {
        .member, .index => {
            const base, const key = try evalMemberRef(it, env, c.callee);
            it.line = e.line;
            f = try it.getV(base, key);
            this = base;
        },
        .ident => |name| {
            const ref = try resolve(it, env, name);
            f = try getRef(it, ref, name);
            if (ref == .object and ref.object.with) this = .{ .object = ref.object.obj };
            if (std.mem.eql(u8, name, "eval") and f == .object and f.object == it.intrinsics[@backingInt(I.Intrinsic.eval)]) {
                const args = try evalArgs(it, env, c.args);
                it.line = e.line;
                if (args.len == 0) return .undefined;
                if (args[0] != .string) return args[0];
                return evalCode(it, env, args[0].string, true);
            }
        },
        else => f = try evalExpr(it, env, c.callee),
    }
    const args = try evalArgs(it, env, c.args);
    it.line = e.line;
    if (!f.isCallable()) return it.throwError(.type_error, "{s} is not a function", .{describe(c.callee)});
    return it.call(f, this, args);
}

fn evalObject(it: *Interp, env: *Env, props: []const ast.Prop) Err!Value {
    const o = try it.newPlain();
    for (props) |p| {
        const key: Key = switch (p.key) {
            .name => |n| Key.of(n),
            .computed => |x| try it.toKey(try evalExpr(it, env, x)),
        };
        switch (p.kind) {
            .init => {
                if (p.key == .name and !p.shorthand and !p.method and std.mem.eql(u8, p.key.name, "__proto__")) {
                    const v = try evalExpr(it, env, p.value);
                    if (v == .object) o.proto = v.object else if (v == .null) o.proto = null;
                    continue;
                }
                const name: ?[]const u8 = switch (key) {
                    .str => |s| s,
                    .idx => null,
                };
                const v = if (p.method)
                    Value{ .object = try it.newClosure(p.value.data.func, env, if (p.key == .computed) name else null) }
                else
                    try evalNamed(it, env, p.value, name);
                _ = try it.defineOwn(o, key, Desc.data(v, Attrs.all), false);
            },
            .get, .set => {
                const f = try it.newClosure(p.value.data.func, env, if (p.key == .computed and key == .str) key.str else null);
                var d: Desc = .{ .enumerable = true, .configurable = true };
                if (p.kind == .get) d.get = .{ .object = f } else d.set = .{ .object = f };
                _ = try it.defineOwn(o, key, d, false);
            },
            .spread => {},
        }
    }
    return .{ .object = o };
}

fn evalUnary(it: *Interp, env: *Env, op: ast.UnOp, x: *const Expr) Err!Value {
    switch (op) {
        .typeof => {
            if (x.data == .ident) {
                const name = x.data.ident;
                const ref = try resolve(it, env, name);
                if (ref == .unresolved) {
                    const hv = it.host.lookup(it.a, try ustr.toUtf8(it.a, name), .none) catch |e| return it.hostError(e);
                    if (hv) |h| return Value.str(I.Interp.typeOf(try it.fromHost(h)));
                    return Value.str("undefined");
                }
                return Value.str(I.Interp.typeOf(try getRef(it, ref, name)));
            }
            return Value.str(I.Interp.typeOf(try evalExpr(it, env, x)));
        },
        .delete => switch (x.data) {
            .ident => |name| {
                switch (try resolve(it, env, name)) {
                    .binding => |b| {
                        const bd = &b.env.binds.items[b.i];
                        if (!bd.deletable) return Value.bool_(false);
                        bd.dead = true;
                        return Value.bool_(true);
                    },
                    .object => |o| return Value.bool_(try it.delete(o.obj, Key.of(name), false)),
                    .unresolved => return Value.bool_(true),
                }
            },
            .member, .index => {
                const base, const key = try evalMemberRef(it, env, x);
                const o = try it.toObject(base);
                return Value.bool_(try it.delete(o, key, it.strict));
            },
            else => {
                _ = try evalExpr(it, env, x);
                return Value.bool_(true);
            },
        },
        else => {},
    }
    const v = try evalExpr(it, env, x);
    return switch (op) {
        .void => .undefined,
        .not => Value.bool_(!I.Interp.toBoolean(v)),
        .neg => Value.num(-(try it.toNumber(v))),
        .pos => Value.num(try it.toNumber(v)),
        .bnot => Value.num(@floatFromInt(~(try it.toInt32(v)))),
        else => unreachable,
    };
}

pub fn binary(it: *Interp, op: ast.BinOp, l: Value, r: Value) Err!Value {
    switch (op) {
        .add => {
            if (l == .number and r == .number) return Value.num(l.number + r.number);
            const lp = try it.toPrimitive(l, .default);
            const rp = try it.toPrimitive(r, .default);
            if (lp == .string or rp == .string) {
                const ls = try it.toString(lp);
                const rs = try it.toString(rp);
                return Value.str(try it.concat(ls, rs));
            }
            return Value.num(try it.toNumber(lp) + try it.toNumber(rp));
        },
        .sub, .mul, .div, .mod, .exp => {
            const x = try it.toNumber(l);
            const y = try it.toNumber(r);
            return Value.num(switch (op) {
                .sub => x - y,
                .mul => x * y,
                .div => x / y,
                .mod => num.jsMod(x, y),
                else => pow(x, y),
            });
        },
        .shl, .shr, .ushr => {
            const x = try it.toNumber(l);
            const y = try it.toUint32(r);
            const s: u5 = @intCast(y & 31);
            return Value.num(switch (op) {
                .shl => @floatFromInt(num.int32(x) << s),
                .shr => @floatFromInt(num.int32(x) >> s),
                else => @floatFromInt(num.uint32(x) >> s),
            });
        },
        .band, .bor, .bxor => {
            const x = try it.toInt32(l);
            const y = try it.toInt32(r);
            return Value.num(@floatFromInt(switch (op) {
                .band => x & y,
                .bor => x | y,
                else => x ^ y,
            }));
        },
        .lt => return Value.bool_((try compare(it, l, r, true)) orelse false),
        .gt => return Value.bool_((try compare(it, r, l, false)) orelse false),
        .le => {
            const c = try compare(it, r, l, false);
            return Value.bool_(if (c) |x| !x else false);
        },
        .ge => {
            const c = try compare(it, l, r, true);
            return Value.bool_(if (c) |x| !x else false);
        },
        .eq => return Value.bool_(try looseEquals(it, l, r)),
        .ne => return Value.bool_(!try looseEquals(it, l, r)),
        .seq => return Value.bool_(I.strictEquals(l, r)),
        .sne => return Value.bool_(!I.strictEquals(l, r)),
        .in_ => {
            if (r != .object) return it.throwError(.type_error, "cannot use 'in' to search in a non-object", .{});
            return Value.bool_(try it.hasProperty(r.object, try it.toKey(l)));
        },
        .instanceof => return Value.bool_(try it.instanceOf(l, r)),
    }
}

pub fn pow(x: f64, y: f64) f64 {
    if (std.math.isNan(y)) return std.math.nan(f64);
    if (y == 0) return 1;
    if ((x == 1 or x == -1) and std.math.isInf(y)) return std.math.nan(f64);
    return std.math.pow(f64, x, y);
}

/// x < y (ES5 11.8.5); null for undefined (NaN).
fn compare(it: *Interp, x: Value, y: Value, left_first: bool) Err!?bool {
    if (x == .number and y == .number) {
        if (std.math.isNan(x.number) or std.math.isNan(y.number)) return null;
        return x.number < y.number;
    }
    var px: Value = undefined;
    var py: Value = undefined;
    if (left_first) {
        px = try it.toPrimitive(x, .number);
        py = try it.toPrimitive(y, .number);
    } else {
        py = try it.toPrimitive(y, .number);
        px = try it.toPrimitive(x, .number);
    }
    if (px == .string and py == .string) return std.mem.order(u8, px.string, py.string) == .lt;
    const nx = try it.toNumber(px);
    const ny = try it.toNumber(py);
    if (std.math.isNan(nx) or std.math.isNan(ny)) return null;
    return nx < ny;
}

pub fn looseEquals(it: *Interp, x: Value, y: Value) Err!bool {
    if (@as(std.meta.Tag(Value), x) == @as(std.meta.Tag(Value), y)) return I.strictEquals(x, y);
    if ((x == .undefined or x == .null) and (y == .undefined or y == .null)) return true;
    if (x == .number and y == .string) return x.number == num.stringToNumber(y.string);
    if (x == .string and y == .number) return num.stringToNumber(x.string) == y.number;
    if (x == .boolean) return looseEquals(it, Value.num(if (x.boolean) 1 else 0), y);
    if (y == .boolean) return looseEquals(it, x, Value.num(if (y.boolean) 1 else 0));
    if ((x == .string or x == .number) and y == .object) return looseEquals(it, x, try it.toPrimitive(y, .default));
    if (x == .object and (y == .string or y == .number)) return looseEquals(it, try it.toPrimitive(x, .default), y);
    return false;
}
