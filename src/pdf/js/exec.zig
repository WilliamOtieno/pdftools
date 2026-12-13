//! Statements and expressions of the JavaScript interpreter: a tree
//! walker over the syntax tree of parse.zig, with completion values,
//! references and declaration instantiation as the specification has
//! them (eval and the Function constructor included), and generators.

const std = @import("std");
const sandbox = @import("../sandbox.zig");
const ast = @import("ast.zig");
const num = @import("num.zig");
const parse = @import("parse.zig");
const ustr = @import("str.zig");
const I = @import("interp.zig");
const b_array = @import("b_array.zig");
const b_string = @import("b_string.zig");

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

const Saved = struct {
    this: Value,
    strict: bool,
    var_env: *Env,
    in_params: bool,
    flow: I.Flow,
    label: ?[]const u8,
    ret: Value,
    this_cell: ?*I.ThisCell,
    new_target: ?*Object,
    active: ?*Object,
    home: ?*Object,
    in_fn: bool,
};

/// Save the running code's state for a call (or eval), which starts with
/// no completion of its own: a call may come while a break, continue
/// or return is on its way (closing an iterator), which it must not
/// see or lose.
fn save(it: *Interp) Saved {
    const s: Saved = .{ .this = it.this_val, .strict = it.strict, .var_env = it.var_env, .in_params = it.in_params, .flow = it.flow, .label = it.label, .ret = it.ret, .this_cell = it.this_cell, .new_target = it.new_target, .active = it.active, .home = it.home, .in_fn = it.in_fn };
    it.flow = .normal;
    it.label = null;
    return s;
}

fn restore(it: *Interp, s: Saved) void {
    it.this_val = s.this;
    it.strict = s.strict;
    it.var_env = s.var_env;
    it.in_params = s.in_params;
    it.flow = s.flow;
    it.label = s.label;
    it.ret = s.ret;
    it.this_cell = s.this_cell;
    it.new_target = s.new_target;
    it.active = s.active;
    it.home = s.home;
    it.in_fn = s.in_fn;
}

/// How a function is entered: with new (new.target), and for a derived
/// constructor the cell its `this` will be in.
pub const CallCtx = struct { new_target: ?*Object = null, cell: ?*I.ThisCell = null };

/// Call a script function (ES5 10.4.3 and the declaration binding
/// instantiation of 10.5, with ES2015 parameters).
pub fn callScript(it: *Interp, fo: *Object, f: *const ast.Func, parent: *Env, this: Value, args: []const Value) Err!Value {
    return callScriptIn(it, fo, f, parent, this, args, .{});
}

pub fn callScriptIn(it: *Interp, fo: *Object, f: *const ast.Func, parent: *Env, this: Value, args: []const Value, ctx: CallCtx) Err!Value {
    const saved = save(it);
    defer restore(it, saved);
    it.strict = f.strict;
    it.in_params = false;
    if (f.kind == .arrow) {
        const l = fo.data.func.script.lex.?;
        it.this_val = l.this;
        it.this_cell = l.cell;
        it.new_target = l.new_target;
        it.active = l.active;
        it.home = l.home;
        it.in_fn = l.in_fn;
    } else {
        if (f.strict) {
            it.this_val = this;
        } else it.this_val = switch (this) {
            .undefined, .null => .{ .object = it.global },
            .object => this,
            else => .{ .object = try it.toObject(this) },
        };
        it.this_cell = ctx.cell;
        it.new_target = ctx.new_target;
        it.active = fo;
        it.home = fo.data.func.script.home;
        it.in_fn = true;
    }
    // The bindings made below: a call takes steps in proportion to them
    // (a function may declare thousands of names and return at once).
    try chargeNames(it, f.param_names.len + f.vars.len + f.funcs.len + f.lex.len, .{ f.param_names, f.vars, f.lex });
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
    // A generator's body runs when its generator object is resumed.
    if (f.generator) return makeGenerator(it, fo, f, var_env);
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
        // A later parameter of the same name takes the binding: the
        // names after each, in a set when there are many (a scan of them
        // for each would take time in proportion to the square of their
        // number).
        const names = f.param_names;
        const many = names.len > 8;
        var later: std.StringHashMapUnmanaged(void) = .empty;
        const n = @min(names.len, args.len);
        if (many) for (names[n..]) |m| try later.put(it.a, m, {});
        var i = n;
        while (i > 0) {
            i -= 1;
            const name = names[i];
            const shadowed = if (many) (try later.getOrPut(it.a, name)).found_existing else for (names[i + 1 ..]) |m| {
                if (std.mem.eql(u8, m, name)) break true;
            } else false;
            if (!shadowed) map[i] = env.find(name);
        }
    }
    o.data = .{ .arguments = .{ .env = env, .map = map } };
    for (args, 0..) |v, i| {
        _ = try o.props.add(it.a, .{ .key = try std.fmt.allocPrint(it.a, "{d}", .{i}), .value = v, .attrs = Attrs.all });
    }
    if (args.len > 0) o.index_props = true;
    _ = try o.props.add(it.a, .{ .key = "length", .value = Value.num(@floatFromInt(args.len)), .attrs = Attrs.hidden });
    _ = try o.props.add(it.a, .{ .key = I.WellKnown.iterator.key(), .value = try it.get(try it.intrinsic(.array_proto), Key.of("values")), .attrs = Attrs.hidden });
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
    try logCode(it, .script, src, "", script.funcs, script.tagged);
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
    const script = parse.parse(it.a, src, &d, .{
        .strict = strict,
        .budget = it.budget,
        .super_prop = direct and it.home != null,
        .super_call = direct and it.this_cell != null,
        .new_target = direct and it.in_fn,
        .name_funcs = it.code_log != null,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooDeep => return error.TooDeep,
        error.ScriptError => return it.throwError(.syntax_error, "{s}", .{stripPrefix(d.message)}),
    };
    try logCode(it, if (strict) .strict_eval else .eval, src, "", script.funcs, script.tagged);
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
            // (A function's own let/const are with its vars.)
            var e: ?*Env = env;
            while (e) |x| : (e = x.parent) {
                if (x.obj == null) if (x.find(name)) |bi| if (x.binds.items[bi].lexical)
                    return it.throwError(.syntax_error, "redeclaration of '{s}'", .{name});
                if (x == var_env) break;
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
pub fn logCode(it: *Interp, kind: ast.Code.Kind, text: []const u8, params: []const u8, funcs: []const *ast.Func, tagged: bool) error{OutOfMemory}!void {
    const log = it.code_log orelse return;
    if (funcs.len < 2 and !tagged and kind != .function and kind != .generator_function) return;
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

// Generators

/// A generator object's state. Its body runs on the native stack while
/// it runs, and stops at a `yield` by unwinding it (error.Yield): each
/// construct on the way out from the yield to the body saves what it had
/// done (its frame). Resumed, the body is entered again with
/// `Interp.rewinding` set: each construct takes its frame back and goes
/// straight on to the part that held the yield, until the yield itself
/// gives the value sent in (or throws it, or returns it). Nothing is
/// evaluated twice. The frames are in the run's memory, so a suspended
/// generator is held to the run's limits as any object is, and it is
/// only data: it runs again only when resumed, under the budget of that
/// run.
pub const Gen = struct {
    state: enum { start, suspended, running, done } = .start,
    f: *const ast.Func,
    /// The scope of the body, its `this`, and its function and home
    /// object (for super).
    env: *Env,
    this: Value,
    home: ?*Object = null,
    active: ?*Object = null,
    /// Innermost first.
    frames: std.ArrayList(Frame) = .empty,
    /// How it is resumed: next(sent), throw(sent) or return(sent).
    mode: Resume = .next,
    sent: Value = .undefined,
    /// What a yield gives out: a value, or (yield*) the result object of
    /// the inner iterator as it is.
    out: Value = .undefined,
    out_raw: bool = false,
    /// The value of the return a yield was resumed with, on its way to
    /// the statement around it.
    ret: Value = .undefined,
};

pub const Resume = enum { next, throw_, return_ };

/// The constructs that keep state across a yield.
pub const Site = enum {
    body,
    list,
    block,
    vars,
    if_,
    loop,
    for_,
    for_in,
    for_body,
    try_,
    catch_,
    switch_,
    with,
    template,
    array,
    object,
    index,
    call,
    args,
    tagged,
    new,
    binary,
    logical,
    cond,
    assign,
    seq,
    member_ref,
    lref,
    assign_to,
    bind_array,
    bind_object,
    yield_point,
    delegate,
    class_,
};

/// What a construct (`node` at `site`) had done when a yield inside it
/// stopped the generator; each construct uses the fields it needs.
pub const Frame = struct {
    node: *const anyopaque = undefined,
    site: Site = undefined,
    i: usize = 0,
    j: usize = 0,
    phase: u8 = 0,
    flag: bool = false,
    a: Value = .undefined,
    b: Value = .undefined,
    opt: ?Value = null,
    env: ?*Env = null,
    ref: Ref = .unresolved,
    lref: ?LRef = null,
    key: Key = .{ .idx = 0 },
    iter: Iter = .{},
    vals: std.ArrayList(?Value) = .empty,
    args: std.ArrayList(Value) = .empty,
    keys: []const Key = &.{},
    flow: I.Flow = .normal,
    label: ?[]const u8 = null,
    line: u32 = 0,
};

/// Resuming: the frame `node` saved at `site`, if the yield is inside
/// it (null: the construct starts afresh, and the yield is in its first
/// part).
inline fn resumed(it: *Interp, node: *const anyopaque, site: Site) ?Frame {
    if (!it.rewinding) return null;
    return takeFrame(it, node, site);
}

fn takeFrame(it: *Interp, node: *const anyopaque, site: Site) ?Frame {
    const fs = &it.gen.?.frames;
    const n = fs.items.len;
    if (n == 0) return null;
    const top = &fs.items[n - 1];
    if (top.node != node or top.site != site) return null;
    return fs.pop();
}

/// On the way out of a yield, save the frame of `node` (other errors
/// pass as they are).
fn saveFrame(it: *Interp, e: Err, node: *const anyopaque, site: Site, fr: Frame) Err {
    if (e != error.Yield) return e;
    var x = fr;
    x.node = node;
    x.site = site;
    it.gen.?.frames.append(it.a, x) catch return error.OutOfMemory;
    return e;
}

/// A resumed generator met code it had not run before reaching its
/// yield: a fault of the interpreter, stopped rather than run wrongly.
fn lostTrack(it: *Interp) Err {
    it.d.message = "internal error: a generator lost its place";
    it.d.line = it.line;
    return error.ScriptError;
}

/// Constructs that cannot hold a yield (met while resuming: lostTrack).
fn checkRewind(it: *Interp, e: *const Expr) Err!void {
    switch (e.data) {
        .num, .str, .true_, .false_, .null_, .this, .ident, .func, .regex, .new_target, .super_member => return lostTrack(it),
        else => {},
    }
}

fn makeGenerator(it: *Interp, fo: *Object, f: *const ast.Func, env: *Env) Err!Value {
    const pv = try it.get(fo, .{ .str = "prototype" });
    const proto = if (pv == .object) pv.object else try it.intrinsic(.generator_proto);
    const g = try it.a.create(Gen);
    g.* = .{ .f = f, .env = env, .this = it.this_val, .home = it.home, .active = it.active };
    const o = try it.newObject(proto);
    o.data = .{ .generator = g };
    return .{ .object = o };
}

/// Resume a generator (its next, throw and return): the iterator result
/// of the yield it stops at next, or of its end.
pub fn resumeGen(it: *Interp, g: *Gen, mode: Resume, v: Value) Err!Value {
    switch (g.state) {
        .running => return it.throwError(.type_error, "the generator is already running", .{}),
        .start => if (mode != .next) {
            g.state = .done;
        },
        .suspended, .done => {},
    }
    if (g.state == .done) return switch (mode) {
        .next => b_array.iterResult(it, .undefined, true),
        .return_ => b_array.iterResult(it, v, true),
        .throw_ => it.throwValue(v),
    };
    const saved = save(it);
    defer restore(it, saved);
    const saved_gen = it.gen;
    const saved_rewinding = it.rewinding;
    defer {
        it.gen = saved_gen;
        it.rewinding = saved_rewinding;
    }
    it.this_val = g.this;
    it.this_cell = null;
    it.new_target = null;
    it.active = g.active;
    it.home = g.home;
    it.in_fn = true;
    it.strict = g.f.strict;
    it.var_env = g.env;
    it.in_params = false;
    it.gen = g;
    it.rewinding = g.state == .suspended;
    g.mode = mode;
    g.sent = v;
    g.state = .running;
    const r = genBody(it, g) catch |e| {
        if (e == error.Yield) {
            g.state = .suspended;
            return if (g.out_raw) g.out else b_array.iterResult(it, g.out, false);
        }
        g.state = .done;
        g.frames = .empty;
        if (e == error.GenReturn) return lostTrack(it);
        return e;
    };
    g.state = .done;
    g.frames = .empty;
    return b_array.iterResult(it, r, true);
}

fn genBody(it: *Interp, g: *Gen) Err!Value {
    const f = g.f;
    var i: usize = 0;
    if (resumed(it, f, .body)) |fr| i = fr.i;
    while (i < f.body.len) : (i += 1) {
        _ = execStmt(it, g.env, f.body[i]) catch |e| return saveFrame(it, e, f, .body, .{ .i = i });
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
    if (it.rewinding) return lostTrack(it);
    return .undefined;
}

/// The yield the generator stopped at, resumed: the end of rewinding.
fn resumeAt(it: *Interp, g: *Gen) Err!Value {
    if (g.frames.items.len != 0) return lostTrack(it);
    it.rewinding = false;
    switch (g.mode) {
        .next => return g.sent,
        .throw_ => return it.throwValue(g.sent),
        .return_ => {
            g.ret = g.sent;
            return error.GenReturn;
        },
    }
}

/// A generator resumed with a return at a yield: the statement around
/// it completes as a return statement would.
fn genReturnFlow(it: *Interp) void {
    it.ret = it.gen.?.ret;
    it.flow = .return_;
    it.label = null;
}

fn evalYield(it: *Interp, env: *Env, e: *const Expr) Err!Value {
    const y = e.data.yield_;
    const g = it.gen orelse return it.throwError(.syntax_error, "yield outside a generator", .{});
    if (y.delegate) return yieldStar(it, env, e, y.arg.?, g);
    if (resumed(it, e, .yield_point)) |_| return resumeAt(it, g);
    const v = if (y.arg) |a| try evalExpr(it, env, a) else .undefined;
    g.out = v;
    g.out_raw = false;
    return saveFrame(it, error.Yield, e, .yield_point, .{});
}

/// GetMethod: null for undefined or null.
fn getMethod(it: *Interp, o: *Object, name: []const u8) Err!?Value {
    const f = try it.get(o, .{ .str = name });
    if (f == .undefined or f == .null) return null;
    if (!f.isCallable()) return it.throwError(.type_error, "the iterator's {s} is not a function", .{name});
    return f;
}

/// IteratorComplete and IteratorValue of an inner result (null: not
/// done).
fn innerDone(it: *Interp, r: Value) Err!?Value {
    if (r != .object) return it.throwError(.type_error, "the iterator result is not an object", .{});
    if (!Interp.toBoolean(try it.get(r.object, .{ .str = "done" }))) return null;
    return try it.get(r.object, .{ .str = "value" });
}

/// `yield* x`: the generator passes on to the iterator of `x` what it is
/// resumed with (next, throw, return), and yields what it yields, until
/// it is done.
fn yieldStar(it: *Interp, env: *Env, e: *const Expr, arg: *const Expr, g: *Gen) Err!Value {
    var iter: Iter = undefined;
    var mode: Resume = .next;
    var received: Value = .undefined;
    if (resumed(it, e, .delegate)) |fr| {
        if (g.frames.items.len != 0) return lostTrack(it);
        it.rewinding = false;
        iter = fr.iter;
        mode = g.mode;
        received = g.sent;
    } else iter = try iterate(it, try evalExpr(it, env, arg));
    var inner: Value = undefined;
    switch (mode) {
        .next => {
            if (iter.iter) |o| {
                inner = try it.call(iter.next_fn, .{ .object = o }, &.{received});
                if (try innerDone(it, inner)) |v| return v;
            } else {
                // An array or string: its built-in iterator.
                const x = (try iter.next(it)) orelse return .undefined;
                inner = try b_array.iterResult(it, x, false);
            }
        },
        .throw_ => {
            const o = iter.iter orelse return it.throwError(.type_error, "the iterator has no throw method", .{});
            const f = (try getMethod(it, o, "throw")) orelse {
                // The iterator is closed, then the protocol is broken.
                try iter.close(it);
                return it.throwError(.type_error, "the iterator has no throw method", .{});
            };
            inner = try it.call(f, .{ .object = o }, &.{received});
            if (try innerDone(it, inner)) |v| return v;
        },
        .return_ => {
            const o = iter.iter orelse {
                g.ret = received;
                return error.GenReturn;
            };
            const f = (try getMethod(it, o, "return")) orelse {
                g.ret = received;
                return error.GenReturn;
            };
            inner = try it.call(f, .{ .object = o }, &.{received});
            if (try innerDone(it, inner)) |v| {
                g.ret = v;
                return error.GenReturn;
            }
        },
    }
    g.out = inner;
    g.out_raw = true;
    return saveFrame(it, error.Yield, e, .delegate, .{ .iter = iter });
}

// Statements

fn execList(it: *Interp, env: *Env, body: []const *Stmt) Err!?Value {
    var v: ?Value = null;
    var i: usize = 0;
    const node: *const anyopaque = @ptrCast(body.ptr);
    if (resumed(it, node, .list)) |fr| {
        i = fr.i;
        v = fr.opt;
    }
    while (i < body.len) : (i += 1) {
        const r = execStmt(it, env, body[i]) catch |e| return saveFrame(it, e, node, .list, .{ .i = i, .opt = v });
        if (r) |x| v = x;
        if (it.flow != .normal) return v;
    }
    return v;
}

/// Steps for making `n` bindings: their names (in `lists`, slices of
/// names or of ast.LexName) are compared with those made before them
/// (a few bindings) or hashed (many: Env.index).
fn chargeNames(it: *Interp, n: usize, lists: anytype) Err!void {
    var bytes: usize = 0;
    inline for (lists) |list| for (list) |x| {
        bytes += if (@TypeOf(x) == ast.LexName) x.name.len else x.len;
    };
    const cost = if (n <= 8) n * bytes / 1024 else n / 8 + bytes / 64;
    if (cost > 0) try it.step(cost);
}

fn blockEnv(it: *Interp, env: *Env, sc: *const ast.Scope) Err!*Env {
    try chargeNames(it, sc.names.len + sc.funcs.len, .{sc.names});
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
    const sc = b.scope orelse return execList(it, env, b.body);
    const e = if (resumed(it, sc, .block)) |fr| fr.env.? else try blockEnv(it, env, sc);
    return execList(it, e, b.body) catch |err| saveFrame(it, err, sc, .block, .{ .env = e });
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
    return execStmtIn(it, env, s) catch |e| {
        if (e != error.GenReturn) return e;
        genReturnFlow(it);
        return null;
    };
}

fn execStmtIn(it: *Interp, env: *Env, s: *const Stmt) Err!?Value {
    try it.budget.step(1);
    try it.budget.checkStack();
    it.line = s.line;
    switch (s.data) {
        .empty, .debugger => {
            if (it.rewinding) return lostTrack(it);
            return null;
        },
        .expr => |e| return try evalExpr(it, env, e),
        .vars => |v| return execVars(it, env, s, v.kind, v.decls),
        .func => |fd| {
            if (it.rewinding) return lostTrack(it);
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
            var t: bool = undefined;
            if (resumed(it, s, .if_)) |fr| t = fr.flag else t = I.Interp.toBoolean(try evalExpr(it, env, x.t));
            const branch = if (t) x.y else x.n orelse return .undefined;
            return (execStmt(it, env, branch) catch |e| return saveFrame(it, e, s, .if_, .{ .flag = t })) orelse .undefined;
        },
        .while_ => |w| {
            var v: Value = .undefined;
            var in_body = false;
            if (resumed(it, s, .loop)) |fr| {
                v = fr.a;
                in_body = fr.flag;
            }
            while (true) {
                if (!in_body) {
                    try it.step(1);
                    const t = evalExpr(it, env, w.t) catch |e| return saveFrame(it, e, s, .loop, .{ .a = v });
                    if (!I.Interp.toBoolean(t)) break;
                }
                in_body = false;
                if (execStmt(it, env, w.body) catch |e| return saveFrame(it, e, s, .loop, .{ .a = v, .flag = true })) |x| v = x;
                if (!loopContinues(it, w.labels)) {
                    exitBreakable(it);
                    return v;
                }
            }
            return v;
        },
        .do_while => |w| {
            var v: Value = .undefined;
            var in_test = false;
            if (resumed(it, s, .loop)) |fr| {
                v = fr.a;
                in_test = fr.flag;
            }
            while (true) {
                if (!in_test) {
                    try it.step(1);
                    if (execStmt(it, env, w.body) catch |e| return saveFrame(it, e, s, .loop, .{ .a = v })) |x| v = x;
                    if (!loopContinues(it, w.labels)) {
                        exitBreakable(it);
                        return v;
                    }
                }
                in_test = false;
                const t = evalExpr(it, env, w.t) catch |e| return saveFrame(it, e, s, .loop, .{ .a = v, .flag = true });
                if (!I.Interp.toBoolean(t)) break;
            }
            return v;
        },
        .for_ => |f| return execFor(it, env, f, s),
        .for_in => |f| return execForIn(it, env, f, s),
        .break_ => |l| {
            if (it.rewinding) return lostTrack(it);
            it.flow = .break_;
            it.label = l;
            return null;
        },
        .continue_ => |l| {
            if (it.rewinding) return lostTrack(it);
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
        .try_ => |t| return execTry(it, env, t, s),
        .switch_ => |sw| return execSwitch(it, env, sw, s),
        .labeled => |l| {
            const r = try execStmt(it, env, l.body);
            if (it.flow == .break_ and it.label != null and std.mem.eql(u8, it.label.?, l.label)) {
                it.flow = .normal;
                it.label = null;
            }
            return r;
        },
        .class_ => |c| {
            const f = try evalClass(it, env, c, s, null);
            try initBinding(it, env, c.name.?, .{ .object = f });
            return null;
        },
        .with => |w| {
            var e: *Env = undefined;
            if (resumed(it, s, .with)) |fr| e = fr.env.? else {
                const o = try it.toObject(try evalExpr(it, env, w.obj));
                e = try it.a.create(Env);
                e.* = .{ .parent = env, .obj = o, .with = true };
            }
            return (execStmt(it, e, w.body) catch |err| return saveFrame(it, err, s, .with, .{ .env = e })) orelse .undefined;
        },
    }
}

fn execVars(it: *Interp, env: *Env, s: *const Stmt, kind: ast.DeclKind, decls: []const ast.Decl) Err!?Value {
    var k: usize = 0;
    var fr0 = resumed(it, s, .vars);
    if (fr0) |fr| k = fr.i;
    while (k < decls.len) : (k += 1) {
        const d = decls[k];
        // Resuming the declaration k: what it had done.
        const fr = fr0;
        fr0 = null;
        if (kind == .var_ and d.target.* == .ident) {
            const init = d.init orelse continue;
            const name = d.target.ident;
            // The reference first (`with` may change).
            const ref = if (fr) |x| x.ref else try resolve(it, env, name);
            const val = evalNamed(it, env, init, name) catch |e| return saveFrame(it, e, s, .vars, .{ .i = k, .ref = ref });
            try putRef(it, ref, name, val);
            continue;
        }
        if (kind == .var_ and d.init == null) continue;
        var val: Value = .undefined;
        if (fr != null and fr.?.phase == 1) {
            val = fr.?.a;
        } else if (d.init) |init| {
            val = evalNamed(it, env, init, if (kind == .var_) null else patternName(d.target)) catch |e| return saveFrame(it, e, s, .vars, .{ .i = k });
        }
        bindPattern(it, env, d.target, val, if (kind == .var_) .assign else .init) catch |e| return saveFrame(it, e, s, .vars, .{ .i = k, .phase = 1, .a = val });
    }
    return null;
}

fn copyEnv(it: *Interp, e: *Env) Err!*Env {
    const n = try it.a.create(Env);
    n.* = .{ .parent = e.parent };
    n.binds = .fromOwnedSlice(try it.a.dupe(Binding, e.binds.items));
    try n.reindex(it.a);
    return n;
}

fn execFor(it: *Interp, env: *Env, f: anytype, s: *const Stmt) Err!?Value {
    var loop_env = env;
    var per_iteration = false;
    if (f.scope) |sc| for (sc.names) |l| if (l.kind == .let) {
        per_iteration = true;
    };
    // 0: the head's declarations; 1: the test; 2: the body; 3: the update.
    var phase: u8 = 0;
    var v: Value = .undefined;
    if (resumed(it, s, .for_)) |fr| {
        loop_env = fr.env.?;
        phase = fr.phase;
        v = fr.a;
    } else if (f.scope) |sc| loop_env = try blockEnv(it, env, sc);
    if (phase == 0) {
        if (f.init) |i| {
            _ = execStmt(it, loop_env, i) catch |e| return saveFrame(it, e, s, .for_, .{ .env = loop_env });
            // A generator resumed with a return there.
            if (it.flow != .normal) return null;
        }
        if (per_iteration) loop_env = try copyEnv(it, loop_env);
        phase = 1;
    }
    while (true) {
        if (phase == 1) {
            try it.step(1);
            if (f.t) |t| {
                const c = evalExpr(it, loop_env, t) catch |e| return saveFrame(it, e, s, .for_, .{ .env = loop_env, .phase = 1, .a = v });
                if (!I.Interp.toBoolean(c)) break;
            }
            phase = 2;
        }
        if (phase == 2) {
            if (execStmt(it, loop_env, f.body) catch |e| return saveFrame(it, e, s, .for_, .{ .env = loop_env, .phase = 2, .a = v })) |x| v = x;
            if (!loopContinues(it, f.labels)) {
                exitBreakable(it);
                return v;
            }
            if (per_iteration) loop_env = try copyEnv(it, loop_env);
        }
        if (f.update) |u| _ = evalExpr(it, loop_env, u) catch |e| return saveFrame(it, e, s, .for_, .{ .env = loop_env, .phase = 3, .a = v });
        phase = 1;
    }
    return v;
}

/// Iteration over what for-of, spread and array patterns accept:
/// arrays, strings, arguments, host lists and other array-likes of the
/// built-in kinds.
pub const Iter = struct {
    obj: ?*Object = null,
    str: []const u8 = "",
    /// An iterator object (an array iterator) and its next method.
    iter: ?*Object = null,
    next_fn: Value = .undefined,
    i: usize = 0,
    done: bool = false,

    pub fn next(self: *Iter, it: *Interp) Err!?Value {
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
    pub fn close(self: *Iter, it: *Interp) Err!void {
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
    pub fn closeQuiet(self: *Iter, it: *Interp, e: Err) void {
        if (e != error.Throw or self.iter == null or self.done) return;
        const thrown = it.thrown;
        const line = it.throw_line;
        self.close(it) catch {};
        it.thrown = thrown;
        it.throw_line = line;
    }

    /// The error a loop or pattern over the iterator ends with: it is
    /// closed first, unless the generator around only stopped at a
    /// yield (it stays open then) or a limit was reached.
    pub fn closeOn(self: *Iter, it: *Interp, e: Err) Err {
        switch (e) {
            error.Throw => self.closeQuiet(it, e),
            error.GenReturn => self.close(it) catch |e2| return e2,
            else => {},
        }
        return e;
    }
};

/// GetIterator (ES2015 7.4.1): the iterator @@iterator gives. Arrays and
/// strings whose @@iterator and iterators' next are the built-in ones
/// are iterated directly, as those would.
pub fn iterate(it: *Interp, v: Value) Err!Iter {
    if (v == .undefined or v == .null) return it.throwError(.type_error, "{s} is not iterable", .{I.Interp.typeOf(v)});
    const m = try it.getV(v, Key.sym(.iterator));
    if (isNative(m, b_array.values) and !(v == .object and v.object.class == .typed_array)) {
        if (isNative(try it.get(try it.intrinsic(.array_iterator_proto), .{ .str = "next" }), b_array.iteratorNext))
            return .{ .obj = try it.toObject(v) };
    } else if (isNative(m, b_string.iterator) and v == .string) {
        if (isNative(try it.get(try it.intrinsic(.string_iterator_proto), .{ .str = "next" }), b_string.iteratorNext))
            return .{ .str = v.string };
    }
    if (!m.isCallable()) return it.throwError(.type_error, "{s} is not iterable", .{if (v == .object) "object" else I.Interp.typeOf(v)});
    const r = try it.call(m, v, &.{});
    if (r != .object) return it.throwError(.type_error, "Symbol.iterator returned a non-object", .{});
    const f = try it.get(r.object, .{ .str = "next" });
    return .{ .iter = r.object, .next_fn = f };
}

pub fn isNative(v: Value, f: I.NativeFn) bool {
    return v == .object and v.object.data == .func and v.object.data.func == .native and v.object.data.func.native.f == f;
}

fn execForIn(it: *Interp, env: *Env, f: anytype, s: *const Stmt) Err!?Value {
    // 0: the initializer (Annex B); 1: the object; 2: for-of's
    // iteration; 3: for-in's.
    var phase: u8 = 0;
    var head_env = env;
    var iter: Iter = .{};
    var keys: []const Key = &.{};
    var k: usize = 0;
    var result: Value = .undefined;
    var obj: Value = .undefined;
    const fr0 = resumed(it, s, .for_in);
    if (fr0) |fr| {
        phase = fr.phase;
        head_env = fr.env orelse env;
        iter = fr.iter;
        keys = fr.keys;
        k = fr.i;
        result = fr.a;
        obj = fr.b;
    } else if (f.kind) |kd| if (kd != .var_) {
        // let/const names are in their temporal dead zone while the
        // object is evaluated.
        head_env = try it.a.create(Env);
        head_env.* = .{ .parent = env };
        var names: std.ArrayList([]const u8) = .empty;
        try parse.boundNames(it.a, f.target, &names);
        for (names.items) |n| _ = try head_env.add(it.a, .{ .name = n, .init = false, .lexical = true });
    };
    if (phase == 0) {
        if (f.init) |init| {
            const v = evalNamed(it, env, init, patternName(f.target)) catch |e| return saveFrame(it, e, s, .for_in, .{ .env = head_env });
            try bindPattern(it, env, f.target, v, .assign);
        }
        phase = 1;
    }
    if (phase == 1) {
        obj = evalExpr(it, head_env, f.obj) catch |e| return saveFrame(it, e, s, .for_in, .{ .env = head_env, .phase = 1 });
        if (f.of) {
            iter = try iterate(it, obj);
        } else {
            if (obj == .undefined or obj == .null) return .undefined;
            obj = .{ .object = try it.toObject(obj) };
            keys = try enumerate(it, obj.object);
        }
    }
    // Resuming in the body of the loop: the element it had.
    const in_body = phase >= 2;
    if (f.of) return forOf(it, env, f, s, &iter, result, in_body) catch |e| iter.closeOn(it, e);
    const o = obj.object;
    var first = in_body;
    while (k < keys.len) : (k += 1) {
        const key = keys[k];
        var x: Value = .undefined;
        if (!first) {
            // Deleted before its turn: skipped.
            if (!try it.hasProperty(o, key)) continue;
            x = try it.keyValue(key);
        }
        first = false;
        const r = (forBody(it, env, f, s, x) catch |e| return saveFrame(it, e, s, .for_in, .{ .phase = 3, .keys = keys, .i = k, .a = result, .b = obj })) orelse continue;
        if (r.stop) return r.v orelse result;
        if (r.v) |y| result = y;
    }
    return result;
}

fn forOf(it: *Interp, env: *Env, f: anytype, s: *const Stmt, iter: *Iter, result0: Value, in_body: bool) Err!?Value {
    var result = result0;
    var first = in_body;
    while (true) {
        var x: Value = .undefined;
        if (!first) x = (try iter.next(it)) orelse break;
        first = false;
        const r = (forBody(it, env, f, s, x) catch |e| return saveFrame(it, e, s, .for_in, .{ .phase = 2, .iter = iter.*, .a = result })) orelse continue;
        if (r.stop) {
            try iter.close(it);
            return r.v orelse result;
        }
        if (r.v) |y| result = y;
    }
    return result;
}

const BodyResult = struct { v: ?Value, stop: bool };

fn forBody(it: *Interp, env: *Env, f: anytype, s: *const Stmt, x0: Value) Err!?BodyResult {
    var iter_env = env;
    var x = x0;
    // 0: binding the element; 1: the body.
    var phase: u8 = 0;
    if (resumed(it, s, .for_body)) |fr| {
        iter_env = fr.env.?;
        x = fr.a;
        phase = fr.phase;
    } else {
        try it.step(1);
        if (f.kind) |k| if (k != .var_) {
            iter_env = try it.a.create(Env);
            iter_env.* = .{ .parent = env };
            var names: std.ArrayList([]const u8) = .empty;
            try parse.boundNames(it.a, f.target, &names);
            for (names.items) |n| _ = try iter_env.add(it.a, .{ .name = n, .init = false, .mutable = k != .const_, .lexical = true });
        };
    }
    if (phase == 0) {
        const mode: BindMode = if (f.kind != null and f.kind.? != .var_) .init else .assign;
        bindPattern(it, iter_env, f.target, x, mode) catch |e| return saveFrame(it, e, s, .for_body, .{ .env = iter_env, .a = x });
    }
    const r = execStmt(it, iter_env, f.body) catch |e| return saveFrame(it, e, s, .for_body, .{ .env = iter_env, .a = x, .phase = 1 });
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
    while (o) |x| : (o = try it.getProto(x)) {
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

fn execTry(it: *Interp, env: *Env, t: anytype, s: *const Stmt) Err!?Value {
    // 0: the try block; 1: the catch block; 2: the finally block (with
    // the completion it holds back).
    var phase: u8 = 0;
    var result: ?Value = null;
    var pending = false;
    var pending_val: Value = .undefined;
    var pending_line: u32 = 0;
    var flow: I.Flow = .normal;
    var label: ?[]const u8 = null;
    var ret: Value = .undefined;
    var ex: Value = .undefined;
    if (resumed(it, s, .try_)) |fr| {
        phase = fr.phase;
        result = fr.opt;
        pending = fr.flag;
        pending_val = fr.a;
        pending_line = fr.line;
        flow = fr.flow;
        label = fr.label;
        ret = fr.b;
    }
    if (phase == 0) {
        result = execBlock(it, env, t.body) catch |e| blk: {
            if (e == error.Yield) return saveFrame(it, e, s, .try_, .{});
            if (e != error.Throw) return e;
            if (t.handler != null) {
                ex = it.thrown;
                it.thrown = .undefined;
                phase = 1;
                break :blk null;
            }
            pending = true;
            pending_val = it.thrown;
            pending_line = it.throw_line;
            break :blk null;
        };
    }
    if (phase == 1) {
        result = execCatch(it, env, t.param, t.handler.?, ex, s) catch |e| blk: {
            switch (e) {
                error.Yield => return saveFrame(it, e, s, .try_, .{ .phase = 1 }),
                error.Throw => {
                    pending = true;
                    pending_val = it.thrown;
                    pending_line = it.throw_line;
                },
                // A return at a yield in the parameter's defaults.
                error.GenReturn => genReturnFlow(it),
                else => return e,
            }
            break :blk null;
        };
    }
    if (t.finalizer) |fin| {
        if (phase < 2) {
            flow = it.flow;
            label = it.label;
            ret = it.ret;
            it.flow = .normal;
            it.label = null;
        }
        const fin_r = execBlock(it, env, fin) catch |e| return saveFrame(it, e, s, .try_, .{
            .phase = 2,
            .opt = result,
            .flag = pending,
            .a = pending_val,
            .line = pending_line,
            .flow = flow,
            .label = label,
            .b = ret,
        });
        if (it.flow != .normal) return fin_r orelse .undefined;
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

fn execCatch(it: *Interp, env: *Env, param: ?*Pattern, h: ast.Block, ex0: Value, s: *const Stmt) Err!?Value {
    var e = env;
    var ex = ex0;
    var in_block = false;
    if (resumed(it, s, .catch_)) |fr| {
        e = fr.env.?;
        ex = fr.a;
        in_block = fr.flag;
    } else if (param) |p| {
        e = try it.a.create(Env);
        e.* = .{ .parent = env };
        var names: std.ArrayList([]const u8) = .empty;
        try parse.boundNames(it.a, p, &names);
        for (names.items) |n| _ = try e.add(it.a, .{ .name = n, .init = false });
    }
    if (!in_block) if (param) |p| {
        bindPattern(it, e, p, ex, .init) catch |err| return saveFrame(it, err, s, .catch_, .{ .env = e, .a = ex });
    };
    return (execBlock(it, e, h) catch |err| return saveFrame(it, err, s, .catch_, .{ .env = e, .a = ex, .flag = true })) orelse .undefined;
}

fn execSwitch(it: *Interp, env: *Env, sw: anytype, s: *const Stmt) Err!?Value {
    // 1: matching the cases; 2: running them.
    var phase: u8 = 1;
    var d: Value = .undefined;
    var e = env;
    var ci: usize = 0;
    var si: usize = 0;
    var default: ?usize = null;
    var v: Value = .undefined;
    if (resumed(it, s, .switch_)) |fr| {
        phase = fr.phase;
        d = fr.a;
        e = fr.env.?;
        ci = fr.i;
        // While matching, j is the default case found so far, plus one.
        if (phase == 1) default = if (fr.j > 0) fr.j - 1 else null else si = fr.j;
        v = fr.b;
    } else {
        d = try evalExpr(it, env, sw.disc);
        if (sw.scope) |sc| e = try blockEnv(it, env, sc);
    }
    if (phase == 1) {
        var start: ?usize = null;
        while (ci < sw.cases.len) : (ci += 1) {
            const t = sw.cases[ci].t orelse {
                default = ci;
                continue;
            };
            try it.step(1);
            const tv = evalExpr(it, e, t) catch |err| return saveFrame(it, err, s, .switch_, .{
                .phase = 1,
                .a = d,
                .env = e,
                .i = ci,
                .j = if (default) |x| x + 1 else 0,
            });
            if (try it.strictEq(d, tv)) {
                start = ci;
                break;
            }
        }
        ci = start orelse default orelse return .undefined;
        si = 0;
    }
    while (ci < sw.cases.len) : ({
        ci += 1;
        si = 0;
    }) {
        const body = sw.cases[ci].body;
        while (si < body.len) : (si += 1) {
            const r = execStmt(it, e, body[si]) catch |err| return saveFrame(it, err, s, .switch_, .{ .phase = 2, .env = e, .i = ci, .j = si, .b = v });
            if (r) |x| v = x;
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

/// A name a `with` object's @@unscopables hides.
fn unscopable(it: *Interp, o: *Object, name: []const u8) Err!bool {
    const u = try it.get(o, Key.sym(.unscopables));
    if (u != .object) return false;
    return Interp.toBoolean(try it.get(u.object, Key.of(name)));
}

pub fn resolve(it: *Interp, env: *Env, name: []const u8) Err!Ref {
    var e: ?*Env = env;
    // Each environment asked hashes or compares the name; scopes nest a
    // few hundred deep at most.
    const cost = name.len / 64;
    var n: usize = 0;
    while (e) |x| : (e = x.parent) {
        n += 1;
        if (n % 16 == 0 or cost > 0) try it.step(cost + @intFromBool(n % 16 == 0));
        if (x.obj) |o| {
            if (try it.hasProperty(o, Key.of(name))) {
                if (!x.with or !try unscopable(it, o, name)) return .{ .object = .{ .obj = o, .with = x.with } };
            }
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
        .object => |o| {
            // A with object is asked again (GetBindingValue): the binding
            // may have gone meanwhile.
            if (o.with and !try it.hasProperty(o.obj, Key.of(name))) {
                if (it.strict) return it.throwError(.reference_error, "{s} is not defined", .{name});
                return .undefined;
            }
            return it.get(o.obj, Key.of(name));
        },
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
            // Strict code may not recreate a binding deleted meanwhile
            // (SetMutableBinding asks a with object again either way).
            if (it.strict or o.with) {
                if (!try it.hasProperty(o.obj, Key.of(name)) and it.strict)
                    return it.throwError(.reference_error, "{s} is not defined", .{name});
            }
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

fn bindArray(it: *Interp, env: *Env, pat: *const Pattern, arr: anytype, iter: *Iter, mode: BindMode, fr0: ?Frame) Err!void {
    var k: usize = 0;
    // For each element: 0, its reference; 1, its default; 2, a nested
    // pattern. 3: the rest's nested pattern.
    var phase: u8 = 0;
    var ref: ?LRef = null;
    var x: Value = .undefined;
    if (fr0) |fr| {
        k = fr.i;
        phase = fr.phase;
        ref = fr.lref;
        x = fr.a;
    }
    while (k < arr.elems.len) : ({
        k += 1;
        phase = 0;
    }) {
        const elem = arr.elems[k] orelse {
            _ = try iter.next(it);
            continue;
        };
        if (phase == 0) {
            ref = patLRef(it, env, elem.target, mode) catch |e| return saveFrame(it, e, pat, .bind_array, .{ .iter = iter.*, .i = k });
            x = (try iter.next(it)) orelse .undefined;
            phase = 1;
        }
        if (phase == 1) {
            if (x == .undefined) if (elem.default) |d| {
                x = evalNamed(it, env, d, patternName(elem.target)) catch |e| return saveFrame(it, e, pat, .bind_array, .{ .iter = iter.*, .i = k, .phase = 1, .lref = ref });
            };
        }
        if (ref) |r| try putLRef(it, env, r, x) else bindPattern(it, env, elem.target, x, mode) catch |e|
            return saveFrame(it, e, pat, .bind_array, .{ .iter = iter.*, .i = k, .phase = 2, .a = x });
    }
    if (arr.rest) |r| {
        var rest_ref: ?LRef = null;
        var ra: Value = x;
        if (phase != 3) {
            rest_ref = patLRef(it, env, r, mode) catch |e| return saveFrame(it, e, pat, .bind_array, .{ .iter = iter.*, .i = k });
            var rest: std.ArrayList(Value) = .empty;
            while (try iter.next(it)) |y| try rest.append(it.a, y);
            ra = .{ .object = try it.newArray(rest.items) };
        }
        if (rest_ref) |lr| try putLRef(it, env, lr, ra) else bindPattern(it, env, r, ra, mode) catch |e|
            return saveFrame(it, e, pat, .bind_array, .{ .iter = iter.*, .i = k, .phase = 3, .a = ra });
    }
    try iter.close(it);
}

pub fn bindPattern(it: *Interp, env: *Env, pat: *const Pattern, v: Value, mode: BindMode) Err!void {
    try it.budget.checkStack();
    switch (pat.*) {
        .ident => |name| {
            if (it.rewinding) return lostTrack(it);
            if (mode == .init) return initBinding(it, env, name, v);
            try putRef(it, try resolve(it, env, name), name, v);
        },
        .expr => |e| try assignTo(it, env, e, v),
        .array => |arr| {
            const fr = resumed(it, pat, .bind_array);
            var iter = if (fr) |x| x.iter else try iterate(it, v);
            bindArray(it, env, pat, arr, &iter, mode, fr) catch |e| return iter.closeOn(it, e);
        },
        .object => |o| {
            var k: usize = 0;
            // For each property: 0, its key; 1, its reference; 2, its
            // default; 3, a nested pattern.
            var phase: u8 = 0;
            var key: Key = undefined;
            var ref: ?LRef = null;
            var x: Value = .undefined;
            if (resumed(it, pat, .bind_object)) |fr| {
                k = fr.i;
                phase = fr.phase;
                key = fr.key;
                ref = fr.lref;
                x = fr.a;
            } else if (v == .undefined or v == .null) return it.throwError(.type_error, "cannot destructure {s}", .{if (v == .null) "null" else "undefined"});
            while (k < o.props.len) : ({
                k += 1;
                phase = 0;
            }) {
                const p = o.props[k];
                if (phase == 0) {
                    key = switch (p.key) {
                        .name => |n| Key.of(n),
                        .computed => |e| try it.toKey(evalExpr(it, env, e) catch |err| return saveFrame(it, err, pat, .bind_object, .{ .i = k })),
                    };
                    phase = 1;
                }
                if (phase == 1) {
                    ref = patLRef(it, env, p.target, mode) catch |err| return saveFrame(it, err, pat, .bind_object, .{ .i = k, .phase = 1, .key = key });
                    x = try it.getV(v, key);
                    phase = 2;
                }
                if (phase == 2) {
                    if (x == .undefined) if (p.default) |d| {
                        x = evalNamed(it, env, d, patternName(p.target)) catch |err| return saveFrame(it, err, pat, .bind_object, .{ .i = k, .phase = 2, .key = key, .lref = ref });
                    };
                }
                if (ref) |r| try putLRef(it, env, r, x) else bindPattern(it, env, p.target, x, mode) catch |err|
                    return saveFrame(it, err, pat, .bind_object, .{ .i = k, .phase = 3, .a = x });
            }
        },
    }
}

/// An assignment target evaluated before the value it gets.
pub const LRef = union(enum) {
    ident: struct { ref: Ref, name: []const u8 },
    prop: struct { base: Value, key: Value },
    super_: SuperRef,
    other: *const Expr,
};

fn evalLRef(it: *Interp, env: *Env, target: *const Expr) Err!LRef {
    return switch (target.data) {
        .ident => |name| .{ .ident = .{ .ref = try resolve(it, env, name), .name = name } },
        .member => |m| .{ .prop = .{ .base = try evalExpr(it, env, m.obj), .key = Value.str(m.name) } },
        .index => |ix| blk: {
            const base = if (resumed(it, target, .lref)) |fr| fr.a else try evalExpr(it, env, ix.obj);
            const key = evalExpr(it, env, ix.key) catch |e| return saveFrame(it, e, target, .lref, .{ .a = base });
            break :blk .{ .prop = .{ .base = base, .key = key } };
        },
        .super_member, .super_index => .{ .super_ = try superRef(it, env, target) },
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
        .super_ => |r| {
            var x = r;
            try putSuper(it, &x, v);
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
            const base = if (resumed(it, target, .assign_to)) |fr| fr.a else try evalExpr(it, env, ix.obj);
            const kv = evalExpr(it, env, ix.key) catch |e| return saveFrame(it, e, target, .assign_to, .{ .a = base });
            try checkCoercible(it, base, kv);
            try it.putV(base, try it.toKey(kv), v, it.strict);
        },
        .pattern => |p| try bindPattern(it, env, p, v, .assign),
        .super_member, .super_index => {
            var r = try superRef(it, env, target);
            try putSuper(it, &r, v);
        },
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
    if (name) |n| if (e.data == .class_ and e.data.class_.name == null) {
        return .{ .object = try evalClass(it, env, e.data.class_, e, n) };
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
    if (it.rewinding) try checkRewind(it, e);
    switch (e.data) {
        .num => |x| return Value.num(x),
        .str => |s| return Value.str(s),
        .true_ => return Value.bool_(true),
        .false_ => return Value.bool_(false),
        .null_ => return .null,
        .this => return thisValue(it),
        .new_target => return if (it.new_target) |nt| .{ .object = nt } else .undefined,
        .class_ => |c| return .{ .object = try evalClass(it, env, c, e, null) },
        .super_member, .super_index => {
            var r = try superRef(it, env, e);
            return getSuper(it, &r);
        },
        .super_call => |args| return evalSuperCall(it, env, e, args),
        .ident => |name| return getIdent(it, env, name),
        else => {},
    }
    try it.budget.checkStack();
    switch (e.data) {
        .template => |t| {
            var out: std.ArrayList(u8) = .empty;
            var k: usize = 0;
            // Resumed at substitution k, its string added already.
            var mid = false;
            if (resumed(it, e, .template)) |fr| {
                try out.appendSlice(it.a, fr.a.string);
                k = fr.i;
                mid = true;
            }
            while (k < t.strings.len) : (k += 1) {
                if (!mid) try out.appendSlice(it.a, t.strings[k].?);
                mid = false;
                if (k < t.exprs.len) {
                    const v = evalExpr(it, env, t.exprs[k]) catch |err| return saveFrame(it, err, e, .template, .{ .a = Value.str(out.items), .i = k });
                    try out.appendSlice(it.a, try it.toString(v));
                    try it.checkString(out.items.len);
                }
            }
            return Value.str(ustr.fit(u8, it.a, &out));
        },
        .regex => |r| return .{ .object = try @import("b_regexp.zig").fromLiteral(it, r) },
        .array => |items| {
            var vals: std.ArrayList(?Value) = .empty;
            var k: usize = 0;
            if (resumed(it, e, .array)) |fr| {
                vals = fr.vals;
                k = fr.i;
            } else try vals.ensureTotalCapacityPrecise(it.a, items.len);
            while (k < items.len) : (k += 1) {
                const x = items[k] orelse {
                    try vals.append(it.a, null);
                    continue;
                };
                const v = evalExpr(it, env, if (x.data == .spread) x.data.spread else x) catch |err|
                    return saveFrame(it, err, e, .array, .{ .vals = vals, .i = k });
                if (x.data == .spread) {
                    var iter = try iterate(it, v);
                    while (try iter.next(it)) |y| try vals.append(it.a, y);
                    if (vals.items.len > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
                } else try vals.append(it.a, v);
            }
            const o = try it.newArray(&.{});
            o.elems = vals;
            o.length = @intCast(vals.items.len);
            return .{ .object = o };
        },
        .object => |props| return evalObject(it, env, props, e),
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
            const base = if (resumed(it, e, .index)) |fr| fr.a else try evalExpr(it, env, ix.obj);
            const kv = evalExpr(it, env, ix.key) catch |err| return saveFrame(it, err, e, .index, .{ .a = base });
            it.line = e.line;
            try checkCoercible(it, base, kv);
            return it.getV(base, try it.toKey(kv));
        },
        .call => return evalCall(it, env, e),
        .tagged => |tg| {
            var this: Value = .undefined;
            var f: Value = undefined;
            var args: []Value = undefined;
            var k: usize = 0;
            if (resumed(it, e, .tagged)) |fr| {
                f = fr.a;
                this = fr.b;
                args = fr.args.items;
                k = fr.i;
            } else {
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
                args = try it.a.alloc(Value, tg.tpl.exprs.len + 1);
                args[0] = .{ .object = try templateObject(it, tg.tpl) };
            }
            while (k < tg.tpl.exprs.len) : (k += 1) {
                args[k + 1] = evalExpr(it, env, tg.tpl.exprs[k]) catch |err|
                    return saveFrame(it, err, e, .tagged, .{ .a = f, .b = this, .args = .fromOwnedSlice(args), .i = k });
            }
            it.line = e.line;
            if (!f.isCallable()) return it.throwError(.type_error, "{s} is not a function", .{describe(tg.tag)});
            return it.call(f, this, args);
        },
        .new => |n| {
            const f = if (resumed(it, e, .new)) |fr| fr.a else try evalExpr(it, env, n.callee);
            const args = evalArgs(it, env, n.args, e) catch |err| return saveFrame(it, err, e, .new, .{ .a = f });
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
                .super_member, .super_index => blk: {
                    var r = try superRef(it, env, u.target);
                    const old = try it.toNumber(try getSuper(it, &r));
                    const new = if (u.inc) old + 1 else old - 1;
                    try putSuper(it, &r, Value.num(new));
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
            const l = if (resumed(it, e, .binary)) |fr| fr.a else try evalExpr(it, env, b.l);
            const r = evalExpr(it, env, b.r) catch |err| return saveFrame(it, err, e, .binary, .{ .a = l });
            it.line = e.line;
            return binary(it, b.op, l, r);
        },
        .logical => |l| {
            if (resumed(it, e, .logical) == null) {
                const x = try evalExpr(it, env, l.l);
                const t = I.Interp.toBoolean(x);
                if ((l.op == .and_) != t) return x;
            }
            return evalExpr(it, env, l.r) catch |err| saveFrame(it, err, e, .logical, .{});
        },
        .cond => |c| {
            const t = if (resumed(it, e, .cond)) |fr| fr.flag else I.Interp.toBoolean(try evalExpr(it, env, c.t));
            return evalExpr(it, env, if (t) c.y else c.n) catch |err| saveFrame(it, err, e, .cond, .{ .flag = t });
        },
        .assign => |as| return evalAssign(it, env, e, as.op, as.target, as.value),
        .seq => |items| {
            var k: usize = 0;
            if (resumed(it, e, .seq)) |fr| k = fr.i;
            var v: Value = .undefined;
            while (k < items.len) : (k += 1) v = evalExpr(it, env, items[k]) catch |err| return saveFrame(it, err, e, .seq, .{ .i = k });
            return v;
        },
        .yield_ => return evalYield(it, env, e),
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
            const base = if (resumed(it, e, .member_ref)) |fr| fr.a else try evalExpr(it, env, ix.obj);
            const kv = evalExpr(it, env, ix.key) catch |err| return saveFrame(it, err, e, .member_ref, .{ .a = base });
            try checkCoercible(it, base, kv);
            return .{ base, try it.toKey(kv) };
        },
        else => unreachable,
    }
}

fn evalAssign(it: *Interp, env: *Env, e: *const Expr, op: ?ast.BinOp, target: *const Expr, value: *const Expr) Err!Value {
    const fr = resumed(it, e, .assign);
    switch (target.data) {
        .ident => |name| {
            var ref: Ref = undefined;
            var old: Value = .undefined;
            if (fr) |x| {
                ref = x.ref;
                old = x.a;
            } else {
                ref = try resolve(it, env, name);
                if (op != null) old = try getRef(it, ref, name);
            }
            if (op) |o| {
                const r = evalExpr(it, env, value) catch |err| return saveFrame(it, err, e, .assign, .{ .ref = ref, .a = old });
                const v = try binary(it, o, old, r);
                try putRef(it, ref, name, v);
                return v;
            }
            const v = (if (target.paren) evalExpr(it, env, value) else evalNamed(it, env, value, name)) catch |err|
                return saveFrame(it, err, e, .assign, .{ .ref = ref });
            try putRef(it, ref, name, v);
            return v;
        },
        .member, .index, .super_member, .super_index => {
            if (op != null and (target.data == .super_member or target.data == .super_index)) {
                var r: SuperRef = undefined;
                var old: Value = undefined;
                if (fr) |x| {
                    r = .{ .base = if (x.a == .object) x.a.object else null, .kv = .undefined, .key = x.key, .this = x.b };
                    old = x.opt.?;
                } else {
                    r = try superRef(it, env, target);
                    old = try getSuper(it, &r);
                }
                const rv = evalExpr(it, env, value) catch |err|
                    return saveFrame(it, err, e, .assign, .{ .a = if (r.base) |b| .{ .object = b } else .null, .key = r.key.?, .b = r.this, .opt = old });
                const v = try binary(it, op.?, old, rv);
                try putSuper(it, &r, v);
                return v;
            }
            if (op) |o| {
                var base: Value = undefined;
                var key: Key = undefined;
                var old: Value = undefined;
                if (fr) |x| {
                    base = x.a;
                    key = x.key;
                    old = x.b;
                } else {
                    base, key = try evalMemberRef(it, env, target);
                    old = try it.getV(base, key);
                }
                const r = evalExpr(it, env, value) catch |err| return saveFrame(it, err, e, .assign, .{ .a = base, .key = key, .b = old });
                const v = try binary(it, o, old, r);
                try it.putV(base, key, v, it.strict);
                return v;
            }
            // The base and key are evaluated first, and checked and
            // converted only when the value is stored.
            const ref = if (fr) |x| x.lref.? else try evalLRef(it, env, target);
            const v = evalExpr(it, env, value) catch |err| return saveFrame(it, err, e, .assign, .{ .lref = ref });
            it.line = target.line;
            try putLRef(it, env, ref, v);
            return v;
        },
        .pattern => |p| {
            const v = if (fr) |x| x.a else try evalExpr(it, env, value);
            bindPattern(it, env, p, v, .assign) catch |err| return saveFrame(it, err, e, .assign, .{ .a = v });
            return v;
        },
        .call => {
            _ = try evalExpr(it, env, target);
            return it.throwError(.reference_error, "invalid assignment target", .{});
        },
        else => return it.throwError(.reference_error, "invalid assignment target", .{}),
    }
}

/// The arguments of a call or `new` (`node`).
// Classes and super

/// `this`: in a derived constructor, only once super() has bound it.
fn thisValue(it: *Interp) Err!Value {
    if (it.this_cell) |c| {
        if (!c.init) return it.throwError(.reference_error, "'this' before super() in a derived constructor", .{});
        return c.value;
    }
    return it.this_val;
}

/// A super property reference: the prototype of the home object, the
/// key (its value until first used), and the `this` it is used with.
pub const SuperRef = struct { base: ?*Object, kv: Value, key: ?Key = null, this: Value };

/// The this binding, then the key's value, then the base (GetSuperBase).
/// The key is made a property key when the reference is first used, so
/// after the right-hand side of an assignment and not for delete.
fn superRef(it: *Interp, env: *Env, e: *const Expr) Err!SuperRef {
    const this = try thisValue(it);
    var r: SuperRef = switch (e.data) {
        .super_member => |n| .{ .base = null, .kv = .undefined, .key = Key.of(n), .this = this },
        .super_index => |k| .{ .base = null, .kv = try evalExpr(it, env, k), .this = this },
        else => unreachable,
    };
    const home = it.home orelse return it.throwError(.syntax_error, "'super' outside a method", .{});
    r.base = try it.getProto(home);
    return r;
}

fn getSuper(it: *Interp, r: *SuperRef) Err!Value {
    const b = r.base orelse return it.throwError(.type_error, "cannot read a property of null (super)", .{});
    if (r.key == null) r.key = try it.toKey(r.kv);
    return it.getWith(b, r.key.?, r.this);
}

fn putSuper(it: *Interp, r: *SuperRef, v: Value) Err!void {
    const b = r.base orelse return it.throwError(.type_error, "cannot set a property of null (super)", .{});
    if (r.key == null) r.key = try it.toKey(r.kv);
    if (!try it.setWith(b, r.key.?, v, r.this) and it.strict) _ = try it.reject(true, r.key.?, "assign to");
}

/// super(args): the parent class constructs `this`.
fn evalSuperCall(it: *Interp, env: *Env, e: *const Expr, args_e: []const *Expr) Err!Value {
    const active = it.active orelse return it.throwError(.syntax_error, "'super()' outside a constructor", .{});
    const parent = try it.getProto(active);
    const args = try evalArgs(it, env, args_e, e);
    const p = parent orelse return it.throwError(.type_error, "the parent class is not a constructor", .{});
    if (!p.isCtor()) return it.throwError(.type_error, "the parent class is not a constructor", .{});
    const nt = it.new_target orelse return it.throwError(.syntax_error, "'super()' outside a constructor", .{});
    const r = try it.constructWith(p, args, nt);
    const cell = it.this_cell orelse return it.throwError(.syntax_error, "'super()' outside a constructor", .{});
    if (cell.init) return it.throwError(.reference_error, "super() called twice", .{});
    cell.value = r;
    cell.init = true;
    return r;
}

/// ClassDefinitionEvaluation (ES2015 14.5.14). Resumable: a yield may be
/// in the heritage (phase 0) or a computed key (phase 1).
fn evalClass(it: *Interp, env: *Env, c: *const ast.Class, node: *const anyopaque, name: ?[]const u8) Err!*Object {
    const was_strict = it.strict;
    it.strict = true;
    defer it.strict = was_strict;
    var phase: u8 = 0;
    var cenv: *Env = undefined;
    var f: *Object = undefined;
    var proto: *Object = undefined;
    var i: usize = 0;
    if (resumed(it, node, .class_)) |fr| {
        phase = fr.phase;
        cenv = fr.env.?;
        i = fr.i;
        if (phase == 1) {
            f = fr.a.object;
            proto = fr.b.object;
        }
    } else {
        cenv = try it.a.create(Env);
        cenv.* = .{ .parent = env };
        if (c.name) |n| _ = try cenv.add(it.a, .{ .name = n, .init = false, .mutable = false, .lexical = true });
    }
    if (phase == 0) {
        var proto_parent: ?*Object = try it.intrinsic(.object_proto);
        var ctor_parent = try it.intrinsic(.function_proto);
        if (c.heritage) |h| {
            const sv = evalExpr(it, cenv, h) catch |err| return saveFrame(it, err, node, .class_, .{ .env = cenv });
            it.line = c.line;
            if (sv == .null) {
                proto_parent = null;
            } else {
                if (sv != .object or !sv.object.isCtor()) return it.throwError(.type_error, "a class can extend only a constructor or null", .{});
                const pp = try it.get(sv.object, .{ .str = "prototype" });
                if (pp == .object) {
                    proto_parent = pp.object;
                } else if (pp == .null) {
                    proto_parent = null;
                } else return it.throwError(.type_error, "the prototype of the parent class is neither an object nor null", .{});
                ctor_parent = sv.object;
            }
        }
        proto = try it.newObject(proto_parent);
        f = try it.newClosure(c.ctor, cenv, name orelse c.name orelse "");
        f.proto = ctor_parent;
        f.data.func.script.home = proto;
        try it.materialize(f);
        _ = try f.props.add(it.a, .{ .key = "prototype", .value = .{ .object = proto }, .attrs = Attrs.none });
        _ = try proto.props.add(it.a, .{ .key = "constructor", .value = .{ .object = f }, .attrs = Attrs.hidden });
        phase = 1;
    }
    while (i < c.members.len) : (i += 1) {
        const m = c.members[i];
        const target = if (m.static) f else proto;
        const key: Key = switch (m.key) {
            .name => |n| Key.of(n),
            .computed => |x| try it.toKey(evalExpr(it, cenv, x) catch |err|
                return saveFrame(it, err, node, .class_, .{ .env = cenv, .phase = 1, .i = i, .a = .{ .object = f }, .b = .{ .object = proto } })),
        };
        const fo = try it.newClosure(m.f, cenv, if (m.key == .computed) try it.keyName(key) else null);
        fo.data.func.script.home = target;
        const d: Desc = switch (m.kind) {
            .get => .{ .get = .{ .object = fo }, .enumerable = false, .configurable = true },
            .set => .{ .set = .{ .object = fo }, .enumerable = false, .configurable = true },
            else => .{ .value = .{ .object = fo }, .writable = true, .enumerable = false, .configurable = true },
        };
        _ = try it.defineOwn(target, key, d, true);
    }
    if (c.name) |n| {
        const bi = cenv.find(n).?;
        cenv.binds.items[bi].value = .{ .object = f };
        cenv.binds.items[bi].init = true;
    }
    return f;
}

fn evalArgs(it: *Interp, env: *Env, args: []const *Expr, node: *const Expr) Err![]const Value {
    if (args.len == 0) return &.{};
    var out: std.ArrayList(Value) = .empty;
    var k: usize = 0;
    if (resumed(it, node, .args)) |fr| {
        out = fr.args;
        k = fr.i;
    } else {
        for (args) |x| {
            if (x.data == .spread) break;
        } else {
            const fixed = try it.a.alloc(Value, args.len);
            for (args, 0..) |x, i| fixed[i] = evalExpr(it, env, x) catch |err|
                return saveFrame(it, err, node, .args, .{ .args = .fromOwnedSlice(fixed[0..i]), .i = i });
            return fixed;
        }
        try out.ensureTotalCapacityPrecise(it.a, args.len);
    }
    while (k < args.len) : (k += 1) {
        const x = args[k];
        const v = evalExpr(it, env, if (x.data == .spread) x.data.spread else x) catch |err|
            return saveFrame(it, err, node, .args, .{ .args = out, .i = k });
        if (x.data == .spread) {
            var iter = try iterate(it, v);
            while (try iter.next(it)) |y| try out.append(it.a, y);
            if (out.items.len > it.budget.limits.max_array) return it.throwError(.range_error, "too many arguments", .{});
        } else try out.append(it.a, v);
    }
    return out.items;
}

fn evalCall(it: *Interp, env: *Env, e: *const Expr) Err!Value {
    const c = e.data.call;
    var this: Value = .undefined;
    var f: Value = undefined;
    // 0: the callee; 1: the arguments; 2: the arguments of a direct eval.
    var phase: u8 = 0;
    if (resumed(it, e, .call)) |fr| {
        f = fr.a;
        this = fr.b;
        phase = fr.phase;
    }
    if (phase == 0) {
        phase = 1;
        switch (c.callee.data) {
            .member, .index => {
                const base, const key = try evalMemberRef(it, env, c.callee);
                it.line = e.line;
                f = try it.getV(base, key);
                this = base;
            },
            .super_member, .super_index => {
                var r = try superRef(it, env, c.callee);
                f = try getSuper(it, &r);
                this = r.this;
            },
            .ident => |name| {
                const ref = try resolve(it, env, name);
                f = try getRef(it, ref, name);
                if (ref == .object and ref.object.with) this = .{ .object = ref.object.obj };
                if (std.mem.eql(u8, name, "eval") and f == .object and f.object == it.intrinsics[@backingInt(I.Intrinsic.eval)]) phase = 2;
            },
            else => f = try evalExpr(it, env, c.callee),
        }
    }
    const args = evalArgs(it, env, c.args, e) catch |err| return saveFrame(it, err, e, .call, .{ .a = f, .b = this, .phase = phase });
    it.line = e.line;
    if (phase == 2) {
        if (args.len == 0) return .undefined;
        if (args[0] != .string) return args[0];
        return evalCode(it, env, args[0].string, true);
    }
    if (!f.isCallable()) return it.throwError(.type_error, "{s} is not a function", .{describe(c.callee)});
    return it.call(f, this, args);
}

fn evalObject(it: *Interp, env: *Env, props: []const ast.Prop, e: *const Expr) Err!Value {
    var o: *Object = undefined;
    var k: usize = 0;
    // For each property: 0, its key; 1, its value.
    var phase: u8 = 0;
    var key: Key = undefined;
    if (resumed(it, e, .object)) |fr| {
        o = fr.a.object;
        k = fr.i;
        phase = fr.phase;
        key = fr.key;
    } else o = try it.newPlain();
    while (k < props.len) : ({
        k += 1;
        phase = 0;
    }) {
        const p = props[k];
        if (phase == 0) key = switch (p.key) {
            .name => |n| Key.of(n),
            .computed => |x| try it.toKey(evalExpr(it, env, x) catch |err| return saveFrame(it, err, e, .object, .{ .a = .{ .object = o }, .i = k })),
        };
        switch (p.kind) {
            .init => {
                if (p.key == .name and !p.shorthand and !p.method and std.mem.eql(u8, p.key.name, "__proto__")) {
                    const v = evalExpr(it, env, p.value) catch |err| return saveFrame(it, err, e, .object, .{ .a = .{ .object = o }, .i = k, .phase = 1, .key = key });
                    if (v == .object) o.proto = v.object else if (v == .null) o.proto = null;
                    continue;
                }
                const name: ?[]const u8 = try it.keyName(key);
                const v = if (p.method) blk: {
                    const fo = try it.newClosure(p.value.data.func, env, if (p.key == .computed) name else null);
                    fo.data.func.script.home = o;
                    break :blk Value{ .object = fo };
                } else evalNamed(it, env, p.value, name) catch |err| return saveFrame(it, err, e, .object, .{ .a = .{ .object = o }, .i = k, .phase = 1, .key = key });
                _ = try it.defineOwn(o, key, Desc.data(v, Attrs.all), false);
            },
            .get, .set => {
                const f = try it.newClosure(p.value.data.func, env, if (p.key == .computed) try it.keyName(key) else null);
                f.data.func.script.home = o;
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
            .super_member, .super_index => {
                _ = try superRef(it, env, x);
                return it.throwError(.reference_error, "cannot delete a super property", .{});
            },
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
        .seq => return Value.bool_(try it.strictEq(l, r)),
        .sne => return Value.bool_(!try it.strictEq(l, r)),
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
    if (px == .string and py == .string) return (try it.orderStr(px.string, py.string)) == .lt;
    const nx = try it.toNumber(px);
    const ny = try it.toNumber(py);
    if (std.math.isNan(nx) or std.math.isNan(ny)) return null;
    return nx < ny;
}

pub fn looseEquals(it: *Interp, x: Value, y: Value) Err!bool {
    if (@as(std.meta.Tag(Value), x) == @as(std.meta.Tag(Value), y)) return it.strictEq(x, y);
    if ((x == .undefined or x == .null) and (y == .undefined or y == .null)) return true;
    if (x == .number and y == .string) return x.number == try it.toNumber(y);
    if (x == .string and y == .number) return try it.toNumber(x) == y.number;
    if (x == .boolean) return looseEquals(it, Value.num(if (x.boolean) 1 else 0), y);
    if (y == .boolean) return looseEquals(it, x, Value.num(if (y.boolean) 1 else 0));
    if ((x == .string or x == .number or x == .symbol) and y == .object) return looseEquals(it, x, try it.toPrimitive(y, .default));
    if (x == .object and (y == .string or y == .number or y == .symbol)) return looseEquals(it, try it.toPrimitive(x, .default), y);
    return false;
}
