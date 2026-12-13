//! The JavaScript interpreter for the scripts of forms: XFA calculate
//! and validate scripts, AcroForm field scripts. It runs against a
//! sandbox.Host, which supplies the form's objects; the interpreter
//! itself has no I/O and no access to anything else.
//!
//! The language is ECMAScript 2015 for classic scripts: everything of
//! ES5.1 (strict mode, property descriptors, `with`, direct and indirect
//! eval and the Function constructor, JSON, regular expressions with the
//! web syntax of Annex B and the y, s and u flags) and of ES2015 but
//! modules, which classic scripts don't have: classes (extends, super,
//! static members, accessors, new.target), arrow functions, template
//! literals, let and const (block scoped, with the temporal dead zone),
//! generators, symbols and the well-known symbols (Symbol.iterator
//! drives for-of, spread and destructuring over any iterable), computed
//! property names, binary and octal literals, default and rest
//! parameters, spread and destructuring; Map, Set, WeakMap, WeakSet,
//! Promise (its jobs run when a script is done, js.zig `runIn`), Proxy
//! and Reflect, ArrayBuffer, the typed arrays and DataView, and the
//! ES2015 functions of Object, Array, String, Number, Math and RegExp.
//! Acrobat's util (printd, printx, printf, scand),
//! console.println and app.alert are there too (recorded through the
//! host as notes). Local time is UTC and Math.random is seeded the same
//! way every run, so a run depends on nothing outside it.
//!
//! eval and the Function constructor stay inside the sandbox: the code
//! they make runs under the same budget. Every step counts against the
//! budget, calls and native stack are bounded, strings and arrays have
//! length caps, and all memory comes from the allocator given to `run`
//! (an arena with a ceiling; there is no garbage collection within a
//! run). A Context keeps one global scope for many runs (AcroForm
//! documents), its memory from the allocator given to it. A generator
//! runs on the native stack like any call, and stops at a yield by
//! unwinding it into frames kept in that memory (exec.zig), so one left
//! suspended holds no stack or thread, only objects. Promise jobs are
//! steps like any other, and the queue of pending ones is capped.
//!
//! The parts: lex.zig and parse.zig make the syntax tree of ast.zig;
//! interp.zig has values, objects and calls, exec.zig statements and
//! expressions, regex.zig the regular expression engine, and the b_*.zig
//! files and builtins.zig the built-in objects. Strings are kept as
//! CESU-8 (str.zig), so they index and compare by UTF-16 code unit as
//! JavaScript's do.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sandbox = @import("sandbox.zig");
const ast = @import("js/ast.zig");
const parser = @import("js/parse.zig");
const interp = @import("js/interp.zig");
const exec = @import("js/exec.zig");
const b_promise = @import("js/b_promise.zig");
const num = @import("js/num.zig");
const ustr = @import("js/str.zig");
const b_date = @import("js/b_date.zig");
const snapshot = @import("js/snapshot.zig");
const Host = sandbox.Host;
const Ref = sandbox.Ref;
const HValue = sandbox.Value;
const Diag = sandbox.Diag;

test {
    _ = @import("js/str.zig");
    _ = @import("js/num.zig");
    _ = @import("js/lex.zig");
    _ = @import("js/parse.zig");
    _ = @import("js/regex.zig");
    _ = @import("js/interp.zig");
    _ = @import("js/exec.zig");
    _ = @import("js/snapshot.zig");
}

/// Longest script text parsed.
pub const max_source = parser.max_source;

pub const BinOp = ast.BinOp;
pub const UnOp = ast.UnOp;
pub const Script = ast.Script;
pub const Error = sandbox.Error;
pub const Value = interp.Value;
pub const Class = interp.Class;
pub const Object = interp.Object;
pub const Interp = interp.Interp;
pub const Saved = snapshot.Saved;
pub const Hosts = snapshot.Hosts;
pub const Restore = snapshot.Restore;
pub const Call = interp.Call;

/// Parse a script; error.ScriptError (described in `d`) when it is not
/// valid. The script may be run many times; a Context names its functions
/// (Script.funcs) to save and restore its state.
pub fn parse(a: Allocator, src: []const u8, d: *Diag) (error{ ScriptError, OutOfMemory })!Script {
    return parser.parse(a, src, d, .{ .name_funcs = true }) catch |e| switch (e) {
        error.TooDeep => error.ScriptError,
        else => |x| x,
    };
}

/// Run a parsed script against `host`. Its value is the completion value
/// of the script (as for eval), converted for the host; error.ScriptError
/// (described in `d`) for an uncaught exception.
pub fn run(a: Allocator, script: Script, host: Host, budget: *sandbox.Budget, d: *Diag) Error!HValue {
    const it = Interp.init(a, host, budget, d) catch |e| return switch (e) {
        error.Throw, error.Yield, error.GenReturn => error.ScriptError,
        else => |x| x,
    };
    return runChecked(it, script);
}

/// Run a script, its errors described in the interpreter's diag.
fn runChecked(it: *Interp, script: Script) Error!HValue {
    const d = it.d;
    return runIn(it, script) catch |e| switch (e) {
        error.Throw => {
            d.message = describeThrown(it);
            d.line = it.throw_line;
            return error.ScriptError;
        },
        error.ScriptError => {
            if (d.line == 0) d.line = it.line;
            return error.ScriptError;
        },
        // Never out of a generator's body.
        error.Yield, error.GenReturn => {
            d.message = "internal error: a generator stopped outside its body";
            d.line = it.line;
            return error.ScriptError;
        },
        else => |x| {
            d.line = it.line;
            return x;
        },
    };
}

fn runIn(it: *Interp, script: Script) interp.Err!HValue {
    if (it.host.this()) |r| it.this_val = .{ .object = try it.wrap(r) };
    const v = try exec.runScript(it, script);
    // Then the promise jobs the script queued.
    try b_promise.drainJobs(it);
    // An object that cannot be made a string (Object.create(null)) is
    // still a value.
    return it.toHost(v) catch |e| switch (e) {
        error.Throw => .{ .string = "[object Object]" },
        else => e,
    };
}

/// The message for an uncaught exception (UTF-8).
fn describeThrown(it: *Interp) []const u8 {
    const text = describeCesu(it);
    return ustr.toUtf8(it.a, text) catch text;
}

fn describeCesu(it: *Interp) []const u8 {
    const v = it.thrown;
    switch (v) {
        .object => |o| {
            if (o.class == .error_) {
                const name = it.get(o, .{ .str = "name" }) catch Value.undefined;
                const msg = it.get(o, .{ .str = "message" }) catch Value.undefined;
                const n = if (name == .string) name.string else "Error";
                const m = if (msg == .string) msg.string else "";
                if (m.len == 0) return n;
                return std.fmt.allocPrint(it.a, "{s}: {s}", .{ n, m }) catch n;
            }
            const text = it.toString(v) catch "[object Object]";
            return std.fmt.allocPrint(it.a, "uncaught exception: {s}", .{text}) catch "uncaught exception";
        },
        .string => |s| return std.fmt.allocPrint(it.a, "uncaught exception: {s}", .{s}) catch "uncaught exception",
        else => {
            const s = it.toString(v) catch "?";
            return std.fmt.allocPrint(it.a, "uncaught exception: {s}", .{s}) catch "uncaught exception";
        },
    }
}

/// An interpreter whose global scope outlives one script, for hosts that
/// run many scripts against one document: Acrobat runs a document's
/// scripts once, and its field scripts later call the functions and see
/// the variables they defined. Everything comes from the allocator given
/// to `init` for as long as the context is used (there is no garbage
/// collection); the caller starts the budget's run before each `run`.
/// A top-level let or const may declare again a name an earlier script
/// declared, so the same script can run again.
pub const Context = struct {
    it: *Interp,
    /// Tells the contexts apart: a save knows the one it was taken in.
    serial: u64,
    /// Where its functions come from, for a save to name them.
    names: snapshot.Names = .{},

    pub fn init(a: Allocator, host: Host, budget: *sandbox.Budget, d: *Diag) error{OutOfMemory}!*Context {
        // Making the global scope only allocates.
        const it = Interp.init(a, host, budget, d) catch return error.OutOfMemory;
        it.redeclare = true;
        const ctx = try a.create(Context);
        ctx.* = .{ .it = it, .serial = snapshot.nextSerial() };
        it.code_log = &ctx.names.codes;
        return ctx;
    }

    /// Copy the context's state into `a` (see Saved), within `limits`;
    /// `tmp` for the work, `hosts` to name host objects for another
    /// context of the host.
    pub fn save(ctx: *Context, a: Allocator, tmp: Allocator, limits: Saved.Limits, hosts: ?Hosts) error{OutOfMemory}!Saved {
        return snapshot.save(ctx.it, &ctx.names, ctx.serial, a, tmp, limits, hosts);
    }

    /// Put back the state `save` copied (nothing when it is not complete):
    /// in the context it was taken in, its objects get back what they
    /// held; in another, they are made again. What the scripts made since
    /// and what is not in it (variables, properties, functions defined
    /// since) is gone. `tmp` for the work.
    pub fn restore(ctx: *Context, saved: *const Saved, tmp: Allocator, hosts: ?Hosts) Error!Restore {
        return snapshot.restore(ctx.it, &ctx.names, ctx.serial, saved, tmp, hosts);
    }

    /// The script of `text` the context knows already: one run in it, or
    /// parsed again by a restore for the functions and template strings it
    /// put back. Run again, its tagged templates give the strings objects
    /// they gave (null: none known; parse it).
    pub fn known(ctx: *Context, text: []const u8) error{OutOfMemory}!?Script {
        return ctx.names.known(ctx.it.a, text);
    }

    /// Run a parsed script in the context's global scope, `this` from the
    /// host; its value and errors as for `run`. An error leaves the
    /// context usable.
    pub fn run(ctx: *Context, script: Script) Error!HValue {
        const it = ctx.it;
        try ctx.names.script(it.a, script);
        it.flow = .normal;
        it.label = null;
        it.ret = .undefined;
        it.thrown = .undefined;
        it.line = 0;
        it.throw_line = 0;
        it.strict = false;
        it.in_params = false;
        it.var_env = it.global_obj_env;
        it.this_val = .{ .object = it.global };
        it.gen = null;
        it.rewinding = false;
        return runChecked(it, script);
    }
};

/// Source text (a script's string) run as a script of its own in the
/// realm of a running interpreter, for a host function that lets scripts
/// run more scripts (test262's $262.evalScript): its declarations are
/// global ones, its errors exceptions of the script that called it.
pub fn evalScript(it: *Interp, src: []const u8) interp.Err!Value {
    return exec.evalScript(it, src);
}

/// Detach an ArrayBuffer, for a host function that does (test262's
/// $262.detachArrayBuffer); a TypeError for anything else.
pub fn detachArrayBuffer(it: *Interp, v: Value) interp.Err!Value {
    return @import("js/b_buffer.zig").detach(it, v);
}

/// Compile and run `src` in one go (tests, and scripts run once).
pub fn eval(a: Allocator, src: []const u8, host: Host, budget: *sandbox.Budget, d: *Diag) Error!HValue {
    const script = parse(a, src, d) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.ScriptError => error.ScriptError,
    };
    return run(a, script, host, budget, d);
}

/// ToNumber of a string (UTF-8).
pub fn stringToNumber(s: []const u8) f64 {
    var buf: [256]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const c = ustr.fromUtf8(fba.allocator(), s) catch return num.stringToNumber(s);
    return num.stringToNumber(c);
}

/// Number::toString(10).
pub fn numberToString(a: Allocator, x: f64) ![]const u8 {
    return num.toString(a, x);
}

/// Number.prototype.toFixed: the exact value of `x`, rounded half up.
pub fn toFixedExact(a: Allocator, x: f64, f: u5) ![]const u8 {
    return num.toFixedExact(a, x, f);
}

/// Date.parse: ISO 8601 and the common US forms.
pub fn parseDate(s: []const u8) f64 {
    return b_date.parseDate(s);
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
    try t.expectError(error.ScriptError, "SyntaxError", "eval('1 +')");
    try t.expectError(error.ScriptError, "syntax error", "var = 1;");
    try t.expectError(error.ScriptError, "syntax error", "import a from \"b\";");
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
    try t.expectNum(4294967295, "var a = [1]; while (a.length < 4e9) a[a.length * 2] = 1; a.length");
    try t.expectNum(32, "var a = [1]; while (a.length < 4e9) a[a.length * 2] = 1; Object.keys(a).length");
    try t.expectError(error.ScriptError, "too many arguments", "Array.apply(null, { length: 2e6 })");
    try t.expectError(error.StepLimit, "", "eval('while (true) {}')");
    try t.expectError(error.TooDeep, "", "var f = new Function('f()'); f()");
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    try src.appendNTimes(testing.allocator, '(', 1000);
    try t.expectError(error.ScriptError, "nests too deeply", src.items);
}

test "work in proportion to a string's length is counted" {
    var t = T.init();
    defer t.deinit();
    t.budget.limits.steps_per_run = 2_000_000;
    // Each loop would take minutes were a pass over a megabyte one step:
    // the budget ends it after a few hundred (the counter never gets to
    // its error).
    const loops = [_][]const u8{
        "var a = 'x'.repeat(1 << 20), b = 'x'.repeat(1 << 20), n = 0; for (;;) { if (a === b) n++; if (n > 5000) throw 'uncounted'; }",
        "var a = 'x'.repeat(1 << 20), b = 'x'.repeat(1 << 20), n = 0; for (;;) { if (a == b && a <= b) n++; if (n > 5000) throw 'uncounted'; }",
        "var a = 'x'.repeat(1 << 20), b = 'x'.repeat(1 << 20), n = 0; for (;;) { switch (a) { case b: n++; } if (n > 5000) throw 'uncounted'; }",
        "var a = 'a'.repeat((1 << 20) - 16), nd = 'a'.repeat(500000) + 'b', n = 0; for (;;) { a.indexOf(nd); if (++n > 5000) throw 'uncounted'; }",
        "var a = 'a'.repeat((1 << 20) - 16), nd = 'a'.repeat(500000) + 'b', n = 0; for (;;) { a.lastIndexOf(nd); a.includes(nd); if (++n > 5000) throw 'uncounted'; }",
        "var a = 'a'.repeat((1 << 20) - 16), nd = 'a'.repeat(500000) + 'b', n = 0; for (;;) { a.split(nd); a.replace(nd, ''); if (++n > 5000) throw 'uncounted'; }",
        "var s = ' '.repeat(1 << 20), n = 0; for (;;) { s.trim(); if (++n > 5000) throw 'uncounted'; }",
        "var s = '1'.repeat(1 << 20), n = 0; for (;;) { +s; isNaN(s); parseInt(s); parseFloat(s); if (++n > 5000) throw 'uncounted'; }",
        "var s = ' '.repeat((1 << 20) - 16) + '1', n = 0; for (;;) { JSON.parse(s); Date.parse(s); if (++n > 5000) throw 'uncounted'; }",
        "var k = 'k'.repeat(1 << 20), m = new Map([[k, 1]]), o = {}, n = 0; o[k] = 1; for (;;) { m.has(k); o[k]; if (++n > 5000) throw 'uncounted'; }",
        "var o = {}; for (var i = 0; i < 100000; i++) o = Object.create(o); var n = 0; for (;;) { o.missing; if (++n > 5000) throw 'uncounted'; }",
        "var a = '\\u00e9'.repeat(1 << 19), b = '\\u00fc'.repeat(1 << 19), n = 0; for (;;) { a.length + b.length; a[n] + b[n]; if (++n > 5000) throw 'uncounted'; }",
    };
    for (loops) |src| try t.expectError(error.StepLimit, "", src);
    // A name longer than any a form needs is refused.
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    try long.appendSlice(testing.allocator, "var ");
    try long.appendNTimes(testing.allocator, 'v', 300);
    try long.appendSlice(testing.allocator, " = 1;");
    try t.expectError(error.ScriptError, "too long", long.items);
    // What the counting must not change.
    try t.expectNum(948000, "('a'.repeat(1048000) + 'b').indexOf('a'.repeat(100000) + 'b')");
    try t.expectNum(-1, "'a'.repeat(1048000).indexOf('a'.repeat(100000) + 'b')");
    try t.expectNum(2, "'abcabcab'.lastIndexOf('cab', 4)");
    try t.expectNum(5, "'abcabcab'.lastIndexOf('cab')");
    try t.expectNum(2, "'xyzab'.repeat(3).lastIndexOf('zabxyz', 6)");
    try t.expectNum(7, "'xyzab'.repeat(3).lastIndexOf('zabxyz')");
    try t.expectNum(7, "'xyzab'.repeat(3).indexOf('zabxyz', 3)");
    try t.expectStr("x,y,z", "'xAAAAAyAAAAAz'.split('AAAAA').join()");
    // A replacer's keys: the first of each, found in a set.
    try t.expectStr("{\"a\":1,\"0\":3,\"b\":2}", "JSON.stringify({ a: 1, b: 2, 0: 3 }, ['a', 'a', 0, '0', new String('b')])");
    try t.expectStr("{\"k5\":1}", "var k = []; for (var i = 0; i < 200000; i++) k.push('k' + i % 100000); JSON.stringify({ k5: 1, x: 2 }, k)");
    try t.expectBool(true, "var a = 'q'.repeat(5000), b = 'q'.repeat(4999) + 'q'; a === b && a == b && !(a < b) && Object.is(a, b) && [b].indexOf(a) === 0");
    try t.expectBool(true, "var a = 'q'.repeat(5000), b = 'q'.repeat(4999) + 'r'; a !== b && a < b && new Set([a, b]).size === 2");
}

test "functions with many variables find them by name" {
    var t = T.init();
    defer t.deinit();
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    const a = testing.allocator;
    try src.appendSlice(a, "function f(p) { var ");
    for (0..300) |i| try src.print(a, "{s}v{d} = {d}", .{ if (i > 0) ", " else "", i, i });
    try src.appendSlice(a, "; eval('var late = 7'); { let v5 = 'inner'; var seen = v5; } " ++
        "try { throw 1; } catch (v6) { seen += v6; } var g = function () { return v299 + late; }; " ++
        "var r = [p, v0, v150, v299, seen, g(), v6]; delete late; r.push(typeof late); return r.join(); } f(9)");
    try t.expectStr("9,0,150,299,inner1,306,6,undefined", src.items);

    // Declared names are checked against those before them with a set:
    // tens of thousands parse at once, and conflicts are still found.
    try t.expectNum(20000, "var a = []; for (var i = 0; i < 20000; i++) a.push('q' + i.toString(36)); " ++
        "eval('var ' + a.join(',') + '; { let ' + a.join('x,') + 'x; }'); Function(a.join(','), 'return arguments.length').apply(null, a)");
    const conflicts = [_][2][]const u8{
        .{ "redeclaration of 'a5'", "{ let a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10; var a5; }" },
        .{ "redeclaration of 'a5'", "{ var a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10; let a5; }" },
        .{ "redeclaration of 'j'", "function f(a, b, c, d, e, g, h, i, j, k) { let j; }" },
        .{ "duplicate parameter 'c'", "'use strict'; function f(a, b, c, d, e, g, h, i, j, k, c) {}" },
        .{ "duplicate name 'a3' in catch", "try {} catch ({ a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, b: a3 }) {}" },
        .{ "redeclaration of 'a9'", "try {} catch ({ a0, a1, a2, a3, a4, a5, a6, a7, a8, a9 }) { var a9; }" },
    };
    for (conflicts) |c| try t.expectError(error.ScriptError, c[0], c[1]);
    // A later parameter of the same name takes the binding.
    try t.expectNum(5, "function f(a, b, c, d, e, g, h, i, j, a) { arguments[9] = 5; return a; } f(1, 2, 3, 4, 5, 6, 7, 8, 9, 10)");
    try t.expectNum(10, "function f(a, b, c, d, e, g, h, i, j, a) { arguments[0] = 7; return a; } f(1, 2, 3, 4, 5, 6, 7, 8, 9, 10)");
    try t.expectNum(7, "function f(a, b, c, d, e, g, h, i, j, k) { arguments[0] = 7; return a; } f(1, 2, 3, 4, 5, 6, 7, 8, 9, 10)");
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
    const a = arena.allocator();
    var budget: sandbox.Budget = .{};
    var d: Diag = .{};
    const ctx = try Context.init(a, h.host(), &budget, &d);
    var pd: Diag = .{};
    budget.begin();
    _ = try ctx.run(try parse(a, "var n = 1; function inc() { return ++n; }", &pd));
    budget.begin();
    const v = try ctx.run(try parse(a, "inc(); inc()", &pd));
    try testing.expectEqual(@as(f64, 3), v.number);
    budget.begin();
    const e = try ctx.run(try parse(a, "var a = [1, ['x', 'y'], {k: 'v'}]; a.push(a); var b = echo(a); " ++
        "b.length + ':' + b[1][1] + ':' + b[2].k + ':' + (b[3][3] === undefined) + ':' + echo({cMsg: 'hi'}).cMsg", &pd));
    try testing.expectEqualStrings("4:y:v:false:hi", e.string);
    // Holes, getters, keys in order and non-BMP text cross too; functions
    // and other objects as their text.
    budget.begin();
    const f = try ctx.run(try parse(a, "var o = {b: 1, 2: 'two', a: [, 3]}; Object.defineProperty(o, 'g', {get: function () { return n; }, enumerable: true}); " ++
        "var r = echo(o); Object.keys(r).join() + ':' + r.g + ':' + (0 in r.a) + ':' + r.a[1] + ':' + echo(['\\ud83d\\ude00'])[0].length + ':' + typeof echo(inc) + ':' + echo(new Date(0)).slice(0, 3)", &pd));
    try testing.expectEqualStrings("2,b,a,g:3:true:3:2:string:Thu", f.string);
    // A script with top-level let and const runs again.
    const twice = try parse(a, "let t = n; const c = t * 2; c", &pd);
    budget.begin();
    try testing.expectEqual(@as(f64, 6), (try ctx.run(twice)).number);
    budget.begin();
    _ = try ctx.run(try parse(a, "inc()", &pd));
    budget.begin();
    try testing.expectEqual(@as(f64, 8), (try ctx.run(twice)).number);
    // Errors leave the context usable, strict code included.
    budget.begin();
    try testing.expectError(error.ScriptError, ctx.run(try parse(a, "null.x", &pd)));
    try testing.expectEqualStrings("TypeError: cannot read property 'x' of null", d.message);
    budget.begin();
    try testing.expectError(error.ScriptError, ctx.run(try parse(a, "'use strict'; (function () { throw 1; })()", &pd)));
    budget.begin();
    const after = try ctx.run(try parse(a, "undeclared = inc(); this === globalThis && undeclared", &pd));
    try testing.expectEqual(@as(f64, 5), after.number);
    // A let may not take the name of a var.
    budget.begin();
    try testing.expectError(error.ScriptError, ctx.run(try parse(a, "let n = 0;", &pd)));
    budget.begin();
    try testing.expectError(error.StepLimit, ctx.run(try parse(a, "for (;;) {}", &pd)));
    budget.begin();
    try testing.expectEqual(@as(f64, 6), (try ctx.run(try parse(a, "inc()", &pd))).number);
    // A generator suspended in one run goes on in the next; one a limit
    // stopped is done.
    budget.begin();
    try testing.expectEqual(@as(f64, 1), (try ctx.run(try parse(a, "function* count() { var i = 0; for (;;) yield ++i; } var gi = count(); gi.next().value", &pd))).number);
    budget.begin();
    try testing.expectEqual(@as(f64, 2), (try ctx.run(try parse(a, "gi.next().value", &pd))).number);
    budget.begin();
    try testing.expectError(error.StepLimit, ctx.run(try parse(a, "function* spin() { for (;;) {} } var gs = spin(); gs.next()", &pd)));
    budget.begin();
    try testing.expectEqualStrings("true,3", (try ctx.run(try parse(a, "[gs.next().done, gi.next().value].join()", &pd))).string);
}

test "a script run from a script" {
    // As test262's $262.evalScript: a script of its own in the realm.
    const S = struct {
        fn evalScriptFn(it: *Interp, c: *const Call) interp.Err!Value {
            const v = c.arg(0);
            return if (v == .string) evalScript(it, v.string) else v;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host: sandbox.NullHost = .{};
    var budget: sandbox.Budget = .{};
    var d: Diag = .{};
    const ctx = try Context.init(a, host.host(), &budget, &d);
    ctx.it.redeclare = false;
    const f = try ctx.it.newNative(S.evalScriptFn, 1, "evalScript");
    try ctx.it.put(ctx.it.global, .{ .str = "evalScript" }, .{ .object = f }, true);
    var pd: Diag = .{};
    const src =
        \\var r = [];
        \\evalScript('function g() {} let l = 1; var v = 2;');
        \\var dg = Object.getOwnPropertyDescriptor(this, 'g');
        \\r.push(typeof g, dg.configurable, delete v, l);
        \\try { evalScript('let l;'); } catch (e) { r.push(e.name); }
        \\try { evalScript('let v;'); } catch (e) { r.push(e.name); }
        \\try { evalScript('let undefined;'); } catch (e) { r.push(e.name); }
        \\eval('var ev;');
        \\evalScript('let ev = 3;');
        \\try { evalScript('throw new RangeError("x")'); } catch (e) { r.push(e instanceof RangeError); }
        \\r.push(ev, evalScript('1 + 1'));
        \\r.join()
    ;
    budget.begin();
    const v = try ctx.run(try parse(a, src, &pd));
    try testing.expectEqualStrings("function,false,false,1,SyntaxError,SyntaxError,SyntaxError,true,3,2", v.string);
}

// ECMAScript 5.1 (cases after test262, BSD-3-Clause, rewritten)

test "getters, setters and property descriptors" {
    var t = T.init();
    defer t.deinit();
    try t.expectNum(6, "var o = { v: 3, get double() { return this.v * 2; } }; o.double");
    try t.expectNum(5, "var o = { set v(x) { this._v = x + 1; } }; o.v = 4; o._v");
    try t.expectStr("get,set", "var d = Object.getOwnPropertyDescriptor({ get a() {}, set a(x) {} }, 'a'); (typeof d.get == 'function' ? 'get' : '') + ',' + (typeof d.set == 'function' ? 'set' : '')");
    try t.expectNum(1, "var o = {}; Object.defineProperty(o, 'x', { value: 1 }); o.x = 2; o.x");
    try t.expectError(error.ScriptError, "TypeError", "'use strict'; var o = {}; Object.defineProperty(o, 'x', { value: 1 }); o.x = 2;");
    try t.expectStr("false,false,false", "var d = Object.getOwnPropertyDescriptor(Object.defineProperty({}, 'x', { value: 1 }), 'x'); [d.writable, d.enumerable, d.configurable].join()");
    try t.expectStr("a", "var o = Object.defineProperties({}, { a: { value: 1, enumerable: true }, b: { value: 2 } }); Object.keys(o).join()");
    try t.expectStr("a,b", "Object.getOwnPropertyNames(Object.defineProperties({}, { a: { value: 1, enumerable: true }, b: { value: 2 } })).join()");
    try t.expectError(error.ScriptError, "TypeError", "var o = {}; Object.defineProperty(o, 'x', { value: 1 }); Object.defineProperty(o, 'x', { value: 2 });");
    try t.expectBool(true, "var o = Object.freeze({ a: 1 }); o.a = 2; o.b = 3; o.a === 1 && !('b' in o) && Object.isFrozen(o)");
    try t.expectBool(true, "var o = Object.seal({ a: 1 }); o.a = 2; delete o.a; o.a === 2 && Object.isSealed(o) && !Object.isFrozen(o)");
    try t.expectBool(false, "var o = Object.preventExtensions({}); o.x = 1; Object.isExtensible(o) || 'x' in o");
    try t.expectBool(true, "var p = { greet: 1 }; var o = Object.create(p, { own: { value: 2, enumerable: true } }); Object.getPrototypeOf(o) === p && o.greet === 1 && o.own === 2");
    try t.expectBool(true, "Object.getPrototypeOf(Object.create(null)) === null");
    try t.expectStr("TypeError", "try { Object.defineProperty({}, 'x', { get: function () {}, value: 1 }); } catch (e) { e.name; }");
    try t.expectNum(3, "var a = [1, 2, 3]; Object.defineProperty(a, 'length', { writable: false }); a.push; try { a.push(4); } catch (e) {} a.length");
}

test "strict mode" {
    var t = T.init();
    defer t.deinit();
    try t.expectError(error.ScriptError, "ReferenceError", "'use strict'; undeclared = 1;");
    try t.expectBool(true, "(function () { 'use strict'; return this; })() === undefined");
    try t.expectBool(true, "(function () { return this; })() !== undefined");
    try t.expectError(error.ScriptError, "syntax error", "'use strict'; with ({}) {}");
    try t.expectError(error.ScriptError, "syntax error", "'use strict'; var eval = 1;");
    try t.expectError(error.ScriptError, "syntax error", "'use strict'; delete x;");
    try t.expectError(error.ScriptError, "syntax error", "'use strict'; var n = 010;");
    try t.expectError(error.ScriptError, "syntax error", "function f(a, a) { 'use strict'; }");
    try t.expectError(error.ScriptError, "syntax error", "'use strict'; var implements;");
    try t.expectError(error.ScriptError, "TypeError", "'use strict'; delete Object.prototype;");
    try t.expectNum(1, "function f(a) { 'use strict'; a = 2; return arguments[0]; } f(1)");
    try t.expectNum(2, "function f(a) { a = 2; return arguments[0]; } f(1)");
    try t.expectError(error.ScriptError, "TypeError", "(function () { 'use strict'; return arguments.callee; })()");
    try t.expectError(error.ScriptError, "TypeError", "'use strict'; 'abc'.length = 1;");
}

test "with" {
    var t = T.init();
    defer t.deinit();
    try t.expectNum(3, "var o = { a: 1, b: 2 }; with (o) { a + b }");
    try t.expectNum(5, "var o = { a: 1 }; with (o) { a = 5; } o.a");
    try t.expectBool(true, "var o = {}; with (o) { var v = 1; } v === 1 && !('v' in o)");
    try t.expectStr("object", "var o = { f: function () { return typeof this; } }; with (o) { f() }");
    try t.expectNum(3.141592653589793, "with (Math) PI");
}

test "eval and the Function constructor" {
    var t = T.init();
    defer t.deinit();
    try t.expectNum(2, "eval('1 + 1')");
    try t.expectNum(5, "function f() { var x = 5; return eval('x'); } f()");
    try t.expectStr("global", "var x = 'global'; function f() { var x = 'local'; return (0, eval)('x'); } f()");
    try t.expectNum(7, "function f() { eval('var y = 7'); return y; } f()");
    try t.expectStr("undefined", "function f() { 'use strict'; eval('var y = 7'); return typeof y; } f()");
    try t.expectNum(6, "new Function('a', 'b', 'return a * b')(2, 3)");
    try t.expectNum(6, "Function('a, b', 'return a * b')(2, 3)");
    try t.expectStr("anonymous", "new Function('').name");
    try t.expectStr("SyntaxError", "try { eval('var'); } catch (e) { e.name; }");
    try t.expectStr("SyntaxError", "try { new Function('{'); } catch (e) { e.name; }");
    try t.expectNum(3, "eval('var z = 3; z')");
    try t.expectBool(true, "eval({}) instanceof Object");
}

test "JSON" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("{\"a\":[1,\"x\",true,null],\"b\":{\"c\":1.5}}", "JSON.stringify({ a: [1, 'x', true, null], b: { c: 1.5 }, u: undefined, f: function () {} })");
    try t.expectStr("{\n  \"a\": [\n    1\n  ]\n}", "JSON.stringify({ a: [1] }, null, 2)");
    try t.expectStr("{\"a\":2}", "JSON.stringify({ a: 1, b: 2 }, function (k, v) { return k === 'b' ? undefined : (typeof v === 'number' ? v * 2 : v); })");
    try t.expectStr("{\"b\":2}", "JSON.stringify({ a: 1, b: 2 }, ['b'])");
    try t.expectStr("\"\u{2028}\\ud800\"", "JSON.stringify('\\u2028\\ud800')");
    try t.expectStr("\"2024-03-05T00:00:00.000Z\"", "JSON.stringify(new Date(Date.UTC(2024, 2, 5)))");
    try t.expectNum(3, "JSON.parse('{\"a\": [1, 2, {\"b\": 3}]}').a[2].b");
    try t.expectNum(20, "JSON.parse('[1, 2]', function (k, v) { return Array.isArray(v) ? v[0] + v[1] * 10 - 1 : v; }) - 0 + 0 * 1 + (JSON.parse('[1,2]', function (k, v) { return typeof v === 'number' ? v * 2 : v; })[0] == 2 ? 0 : 1)");
    try t.expectStr("SyntaxError", "try { JSON.parse(\"{'a': 1}\"); } catch (e) { e.name; }");
    try t.expectStr("SyntaxError", "try { JSON.parse('[1,]'); } catch (e) { e.name; }");
    try t.expectStr("TypeError", "var o = {}; o.self = o; try { JSON.stringify(o); } catch (e) { e.name; }");
    try t.expectStr("[object JSON]", "Object.prototype.toString.call(JSON)");
}

test "built-ins of ES5.1" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("2,4,6", "[1, 2, 3].map(function (x) { return x * 2; }).join()");
    try t.expectBool(true, "[2, 4].every(function (x) { return x % 2 == 0; }) && [1, 2].some(function (x) { return x > 1; })");
    try t.expectNum(2, "var n = 0; [1, , 2].forEach(function () { n++; }); n");
    try t.expectStr("cba", "['a', 'b', 'c'].reduceRight(function (s, x) { return s + x; })");
    try t.expectNum(3, "[1, 2, 1, 2].lastIndexOf(2)");
    try t.expectBool(true, "Array.isArray([]) && !Array.isArray({ length: 0 })");
    try t.expectStr("x", "' \\t\\u00a0\\ufeffx\\n\\u2028'.trim()");
    try t.expectStr("2024-03-05T13:04:05.006Z", "new Date(Date.UTC(2024, 2, 5, 13, 4, 5, 6)).toISOString()");
    try t.expectStr("+275760-09-13T00:00:00.000Z", "new Date(8.64e15).toISOString()");
    try t.expectStr("RangeError", "try { new Date(NaN).toISOString(); } catch (e) { e.name; }");
    try t.expectBool(true, "new Date(NaN).toJSON() === null");
    try t.expectBool(true, "typeof Date.now() == 'number'");
    try t.expectNum(1709643845000, "Date.parse('2024-03-05T13:04:05Z')");
    try t.expectNum(1709643845000, "Date.parse('2024-03-05T15:04:05+02:00')");
    try t.expectStr("b,c", "Object.keys(Object.create({ a: 1 }, { b: { value: 1, enumerable: true }, c: { value: 1, enumerable: true } })).join()");
    try t.expectStr("bound f", "function f() {} f.bind(null).name");
    try t.expectNum(1, "function f(a, b) {} f.bind(null, 1).length");
    try t.expectStr("1,2", "String([1, 2])");
    try t.expectStr("3.14", "(3.14159).toFixed(2)");
    try t.expectStr("1.0000000000000000555e-1", "(0.1).toExponential(19)");
    try t.expectStr("abc", "String.prototype.concat.call('a', 'b', 'c')");
    try t.expectStr("\u{3c2}", "'A\\u03a3'.toLowerCase().charAt(1)");
    try t.expectStr("SS", "'\\u00df'.toUpperCase()");
    try t.expectStr("[object Arguments]", "(function () { return Object.prototype.toString.call(arguments); })()");
    try t.expectStr("[object Null]", "Object.prototype.toString.call(null)");
}

test "regular expressions as ES5 has them" {
    var t = T.init();
    defer t.deinit();
    // The u flag: code points, \u{...}, simple case folding, strict syntax.
    try t.expectStr("true,false,true,true,false", "[/^.$/u.test('\\ud834\\udf06'), /^.$/.test('\\ud834\\udf06'), /\\u{1d306}/u.test('\\ud834\\udf06'), " ++
        "/^[\\ud834\\udf06]$/u.test('\\ud834\\udf06'), /^[^\\u{1f600}]$/u.test('\\ud83d\\ude00')].join()");
    try t.expectStr("true,true,false,false,true", "[/\\u212a/iu.test('k'), /[\\u212a]/iu.test('K'), /\\u212a/i.test('k'), /\\w/iu.test('\\u2129'), /\\W/iu.test('\\u212b')].join()");
    try t.expectStr("true,true,true", "[/[\\u0390]/ui.test('\\u1fd3'), /\\u1e9e/ui.test('\\u00df'), /(.+)\\1/u.test('\\ud800\\udc00\\ud800\\udc00')].join()");
    try t.expectStr("false,3", "[/(.+).*\\1/u.test('\\ud800\\udc00\\ud800'), 'a\\ud83d\\ude00b'.split(/(?:)/u).length].join()");
    try t.expectStr("SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError", "['\\\\a', '{', '(?=a)*', '[\\\\d-z]', '\\\\1'].map(function (p) { " ++
        "try { new RegExp(p, 'u'); return 'ok'; } catch (e) { return e.name; } }).join()");
    try t.expectStr("gimsuy,true,true", "var r = /x/yusmig; [r.flags, r.unicode, r.sticky].join()");
    try t.expectStr("a,a|null1,8", "var r = /a/y, s = 'aab'; [r.exec(s), r.exec(s)].join() + '|' + r.exec('ba') + (r.lastIndex = 1, r.test('ba') ? 1 : 0) + ',' + 'a\\ud83d\\ude00b'.replace(/(?:)/gu, '-').length");
    try t.expectStr("zaacbbbcac,z,ac,a,,c", "String(/(z)((a+)?(b+)?(c))*/.exec('zaacbbbcac')).replace(/,,/g, ',,')");
    try t.expectStr(",", "String(/(a*)*/.exec('b'))");
    try t.expectStr("b,", "String(/(a*)b\\1+/.exec('baaaac'))");
    try t.expectStr("aba,a", "String(/(?=(a+))a*b\\1/.exec('baaabac'))");
    try t.expectStr("baaabaac,ba,,abaac", "String(/(.*?)a(?!(a+)b\\2c)\\2(.*)/.exec('baaabaac'))");
    try t.expectBool(true, "/\\u212a/i.test('k') === false && /[a-z]/i.test('K')");
    try t.expectBool(true, "/[^]/.test('\\n') && !/./.test('\\n')");
    try t.expectStr("a-b-c", "'a1b22c'.replace(/\\d+/g, '-')");
    try t.expectStr("$&x", "'x'.replace('x', '$$&x')");
    try t.expectStr("[x]", "'x'.replace(/x/, '[$&]')");
    try t.expectStr("a,X,b,X,", "'aXbX'.split(/(X)?/).join()");
    try t.expectNum(0, "var re = /a/g; re.test('a'); re.test('a'); re.lastIndex");
    try t.expectStr("/\\//", "String(new RegExp('/'))");
    try t.expectStr("(?:)", "new RegExp('').source");
    try t.expectBool(true, "/a{,2}/.test('a{,2}') && /]/.test(']') && /\\c/.test('\\\\c')");
    try t.expectStr("SyntaxError", "try { new RegExp('a', 'gg'); } catch (e) { e.name; }");
    try t.expectStr("SyntaxError", "try { new RegExp('[b-a]'); } catch (e) { e.name; }");
    try t.expectBool(true, "/\\bfoo\\B/.test('foox') && /^\\d+$/m.test('a\\n12\\nb')");
}

test "automatic semicolons and parsing" {
    var t = T.init();
    defer t.deinit();
    try t.expectNum(3, "var a = 1\nvar b = 2\na + b");
    try t.expectStr("undefined", "function f() { return\n 1; } typeof f()");
    try t.expectNum(2, "var i = 1\ni\n++\ni\ni");
    try t.expectError(error.ScriptError, "a is not a function", "var a = 1, b = a\n(function () {})\n; 1");
    try t.expectError(error.ScriptError, "syntax error", "for (var i = 0\n i < 3\n i++) {}");
    try t.expectError(error.ScriptError, "syntax error", "throw\n1;");
    try t.expectNum(2, "var x = 1; x\n/1/1+1");
    try t.expectNum(5, "do {} while (false) 5");
    try t.expectNum(4, "var o = { if: 1, class: 3 }; o.if + o.class");
    try t.expectNum(255, "0xFF");
    try t.expectNum(8, "010");
    try t.expectStr("\u{e9}", "'\\u00e9'");
    try t.expectNum(1, "var \\u0061b = 1; ab");
}

test "enumeration order and operators" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("1,2,b,a", "var o = { b: 1, a: 2, 2: 3, 1: 4 }; var k = []; for (var p in o) k.push(p); k.join()");
    try t.expectStr("x,y", "var p = { y: 1 }; var o = Object.create(p); o.x = 1; var k = []; for (var n in o) k.push(n); k.join()");
    try t.expectStr("a,c", "var o = { a: 1, b: 2, c: 3 }; var k = []; for (var p in o) { if (p == 'a') delete o.b; k.push(p); } k.join()");
    try t.expectStr("function", "typeof Object.prototype.toString");
    try t.expectStr("undefined", "typeof undeclared");
    try t.expectBool(true, "delete undeclared && !delete Math.PI");
    try t.expectBool(false, "var v = 1; delete v");
    try t.expectBool(true, "'length' in [] && 0 in [1] && !(1 in [1])");
    try t.expectError(error.ScriptError, "TypeError", "'x' in 'string'");
    try t.expectBool(true, "function A() {} function B() {} B.prototype = new A(); new B() instanceof A");
    try t.expectError(error.ScriptError, "TypeError", "({}) instanceof {}");
    try t.expectNum(8, "2 ** 3");
    try t.expectNum(1, "5 % -2");
    try t.expectBool(true, "1 / (-4 % 2) === -Infinity && 1 / (4 % -2) === Infinity && 5.5 % 2 === 1.5");
    try t.expectNum(-0.0, "-0");
    try t.expectBool(true, "1 / Math.round(-0.4) === -Infinity");
}

test "ES2015 syntax" {
    var t = T.init();
    defer t.deinit();
    try t.expectNum(9, "var sq = x => x * x; sq(3)");
    try t.expectNum(5, "var add = (a, b) => { return a + b; }; add(2, 3)");
    try t.expectBool(true, "var o = { f: function () { return (() => this)(); } }; o.f() === o");
    try t.expectNum(2, "function f() { return (() => arguments.length)(); } f(1, 2)");
    try t.expectStr("a1b2c", "var x = 1, y = 2; `a${x}b${y}c`");
    try t.expectStr("line\nnext", "`line\nnext`");
    try t.expectStr("a\\nb|a\nb", "function tag(s) { return s.raw[0] + '|' + s[0]; } tag`a\\nb`");
    try t.expectBool(true, "function tag(s) { return s; } function f() { return tag`x`; } f() === f() && Object.isFrozen(f())");
    try t.expectError(error.ScriptError, "ReferenceError", "{ x; let x = 1; }");
    try t.expectError(error.ScriptError, "TypeError", "const c = 1; c = 2;");
    try t.expectError(error.ScriptError, "syntax error", "let a; let a;");
    try t.expectNum(1, "let x = 1; { let x = 2; } x");
    try t.expectStr("0,1,2", "var fs = []; for (let i = 0; i < 3; i++) fs.push(() => i); fs.map(f => f()).join()");
    try t.expectNum(6, "var s = 0; for (var v of [1, 2, 3]) s += v; s");
    try t.expectStr("a|\u{1f600}|b", "var out = []; for (const c of 'a\\ud83d\\ude00b') out.push(c); out.join('|')");
    try t.expectNum(7, "function f(a, b = a + 5) { return b; } f(2)");
    try t.expectNum(2, "function f(a, b = 1) {} f.length + 1");
    try t.expectNum(3, "function f(...rest) { return rest.length; } f(1, 2, 3)");
    try t.expectNum(6, "function f(a, b, c) { return a + b + c; } f(...[1, 2, 3])");
    try t.expectNum(10, "Math.max(...[1, 2], 3, ...[], 4, 10)");
    // Array iterators.
    try t.expectStr("0:a,1:undefined,2:c", "var r = []; for (var [k, v] of ['a', , 'c'].entries()) r.push(k + ':' + v); r.join()");
    try t.expectStr("0,1,2|a,b", "[...[7, 8, 9].keys()].join() + '|' + [...['a', 'b'].values()].join()");
    try t.expectStr("[object Array Iterator],true,1,", "var i = [1].values(); var a = i.next(), b = i.next(); " ++
        "[Object.prototype.toString.call(i), b.done, a.value, i.next().value].join()");
    try t.expectStr("closed", "var i = [1, 2, 3].values(), s = ''; i['return'] = function () { s = 'closed'; return {}; }; for (var x of i) break; s");
    try t.expectStr("closed", "var i = [1, 2].values(), s = ''; i['return'] = function () { s = 'closed'; return {}; }; var [x] = i; s");
    try t.expectStr("E", "var i = [1].values(); i.next = function () { throw 'E'; }; try { for (var x of i); } catch (e) { e }");
    try t.expectStr("a", "var a = ['a'], i = a.values(); a.length = 0; i.next().done && (a.push('b'), i.next().done) ? 'a' : 'b'");
    try t.expectNum(5, "var a = [1, 2]; new Array(...a, ...a, 0).length");
    try t.expectStr("1,2,3,4", "[1, ...[2, 3], 4].join()");
    try t.expectStr("1,2,4", "var [a, b, , c = 4] = [1, 2, 3]; [a, b, c].join()");
    try t.expectStr("1,2,3", "var { x, y: z, w = 3 } = { x: 1, y: 2 }; [x, z, w].join()");
    try t.expectStr("2,1", "var a = 1, b = 2; [a, b] = [b, a]; [a, b].join()");
    try t.expectStr("1,2,3", "var { a: { b: [c, d] }, e = 3 } = { a: { b: [1, 2] } }; [c, d, e].join()");
    try t.expectStr("TypeError", "try { var { a } = null; } catch (e) { e.name; }");
    try t.expectNum(3, "var a = 1, b = 2; var o = { a, b, sum() { return this.a + this.b; } }; o.sum()");
    try t.expectNum(5, "var k = 'x'; var o = { [k + 'y']: 5 }; o.xy");
    try t.expectStr("f", "var o = { f() {} }; o.f.name");
    try t.expectError(error.ScriptError, "TypeError", "var o = { m() {} }; new o.m();");
    try t.expectError(error.ScriptError, "syntax error", "import a from \"b\";");
}

test "generators" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("1,2,3,true", "function* g() { yield 1; yield 2; return 3; } var i = g(); [i.next().value, i.next().value, i.next().value, i.next().done].join()");
    try t.expectNum(30, "function* g() { var x = yield 1; var y = yield x + 1; return x + y; } var i = g(); i.next(); i.next(10); i.next(20).value");
    try t.expectStr("0,1,2,3", "function* g(n) { for (var i = 0; i < n; i++) yield i; } [...g(4)].join()");
    try t.expectNum(30, "function* g() { var s = 0; for (let i = 0; i < 3; i++) s += yield i; return s; } var i = g(), r = i.next(); while (!r.done) r = i.next(r.value * 10); r.value");
    // Where a yield stops, what was done before it stays done.
    try t.expectStr("AB-1-2", "function* g() { var o = { a: yield 1, b: [yield 2, ...(yield 3)] }; return o.a + o.b.join('-'); } " ++
        "var i = g(); i.next(); i.next('A'); i.next('B'); i.next([1, 2]).value");
    try t.expectStr("x1y2", "var n = 0; function f() { return ++n; } function* g() { return 'x' + f() + (yield) + f(); } var i = g(); i.next(); i.next('y').value");
    try t.expectStr("d,7", "function* g() { var [a = yield 'd'] = []; return a; } var i = g(); [i.next().value, i.next(7).value].join()");
    try t.expectStr("a,b,c|3", "function* g() { var s = []; outer: for (var k in { a: 1, b: 2, c: 3 }) { switch (yield k) { case 0: continue outer; default: s.push(k); } } return s.length; } " ++
        "var i = g(), r = i.next(), out = []; while (!r.done) { out.push(r.value); r = i.next(1); } out.join() + '|' + r.value");
    // for-of closes the generator it leaves early; return and throw.
    try t.expectStr("1,closed", "var log = []; function* g() { try { yield 1; yield 2; } finally { log.push('closed'); } } for (var x of g()) { log.push(x); break; } log.join()");
    try t.expectStr("f,false,5,true", "function* g() { try { yield 1; } finally { yield 'f'; } } var i = g(); i.next(); var r = i.return(5), s = i.next(); [r.value, r.done, s.value, s.done].join()");
    try t.expectStr("caught x,true", "function* g() { try { yield 1; } catch (e) { yield 'caught ' + e; } } var i = g(); i.next(); [i.throw('x').value, i.next().done].join()");
    try t.expectStr("E,true", "function* g() { yield 1; } var i = g(), e; try { i.throw('E'); } catch (x) { e = x; } [e, i.next().done].join()");
    try t.expectStr("9,true", "function* g() { yield 1; } var r = g().return(9); [r.value, r.done].join()");
    // yield* passes next, throw and return on.
    try t.expectStr("1,r,2,3", "function* a() { yield 1; return 'r'; } function* b() { var v = yield* a(); yield v; yield* [2, 3]; } [...b()].join()");
    try t.expectStr("in:t,out", "function* a() { try { yield 1; } catch (e) { yield 'in:' + e; } } function* b() { yield* a(); yield 'out'; } " ++
        "var i = b(); i.next(); [i.throw('t').value, i.next().value].join()");
    try t.expectStr("true,inner", "var log = ''; function* a() { try { yield 1; } finally { log = 'inner'; } } function* b() { yield* a(); } " ++
        "var i = b(); i.next(); [i.return(2).done, log].join()");
    // The objects.
    try t.expectBool(true, "var o = { *m() { yield this === o; } }; o.m().next().value && o.m.name === 'm'");
    try t.expectStr("[object Generator],[object GeneratorFunction]", "function* g() {} [Object.prototype.toString.call(g()), Object.prototype.toString.call(g)].join()");
    try t.expectBool(true, "function* g() {} var G = Object.getPrototypeOf(g); Object.getPrototypeOf(g()) === g.prototype && " ++
        "Object.getPrototypeOf(g.prototype) === G.prototype && !g.prototype.hasOwnProperty('constructor')");
    try t.expectStr("3,6", "var GF = Object.getPrototypeOf(function* () {}).constructor; [...new GF('a', 'yield a; yield a * 2')(3)].join()");
    try t.expectNum(3, "function* g() { yield arguments.length; } g(1, 2, 3).next().value");
    try t.expectError(error.ScriptError, "TypeError", "function* g() {} new g();");
    try t.expectError(error.ScriptError, "already running", "var i; function* g() { i.next(); } i = g(); i.next();");
    try t.expectNum(5, "var yield = 5; yield");
    try t.expectError(error.ScriptError, "syntax error", "function* g(a = yield) {}");
    try t.expectError(error.ScriptError, "syntax error", "function* g() { var yield; }");
    try t.expectError(error.ScriptError, "syntax error", "function* g() { yield\n* 1; }");
    try t.expectError(error.ScriptError, "syntax error", "if (1) function* g() {}");
    try t.expectError(error.ScriptError, "syntax error", "function* g() { () => { yield 1; }; }");
    try t.expectError(error.ScriptError, "syntax error", "{ function* f() {} function f() {} }");
    // Within the budget, however long it runs.
    t.budget.limits.steps_per_run = 50_000;
    try t.expectError(error.StepLimit, "", "function* g() { while (true) yield 1; } for (var x of g());");
}

test "ES2015 library" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("1,2,3|2,4|a,b|0,1", "[Array.from([1, 2, 3]), Array.from({ length: 2, 0: 1, 1: 2 }, function (x) { return x * 2; }), Array.from('ab'), Array.from(new Array(2).keys())].join('|')");
    try t.expectStr("3|7|3|-1|undefined", "[Array.of(1, 2, 3).length, Array.of(7)[0], [1, 2, 3, 4].find(function (x) { return x > 2; }), [1].findIndex(function (x) { return x > 1; }), typeof [].find(function () { return true; })].join('|')");
    try t.expectStr("1,0,0,1|4,5,3,4,5", "[[1, 1, 1, 1].fill(0, 1, -1), [1, 2, 3, 4, 5].copyWithin(0, 3)].join('|')");
    try t.expectStr("true,true,true,false", "[Number.parseInt === parseInt, Number.isSafeInteger(9007199254740991), Number.EPSILON > 0, Number.isInteger(0.5)].join()");
    try t.expectStr("3,26,-5,5,1,0,2", "[Math.cbrt(27), Math.clz32(32), Math.imul(-1, 5), Math.hypot(3, 4), Math.sign(7), Math.trunc(0.9), Math.log2(4)].join()");
    try t.expectStr("true,true,true", "[Math.fround(5.5) === 5.5, Math.fround(5.05) !== 5.05, Math.hypot(Infinity, NaN) === Infinity].join()");
    try t.expectStr("\u{e9},e\u{301},fi,2", "['e\\u0301'.normalize(), '\\u00e9'.normalize('NFD'), '\\ufb01'.normalize('NFKC'), '\\u00b2'.normalize('NFKD')].join()");
    try t.expectStr("RangeError", "try { 'a'.normalize('nope'); } catch (e) { e.name }");
    try t.expectStr("gimuy|x-y-z|2|a,b,c|ab", "[/a/yumig.flags, 'x1y2z'.replace(/\\d/g, '-'), 'abcd'.search(/c/), 'a1b2c'.split(/\\d/), 'a1b'.replace('1', '')].join('|')");
    // The argument's @@match, @@replace, @@search and @@split are used.
    try t.expectStr("m:s|r:s,x|1|sp:s", "var o = { [Symbol.match](s) { return 'm:' + s; }, [Symbol.replace](s, r) { return 'r:' + s + ',' + r; }, " ++
        "[Symbol.search]() { return 1; }, [Symbol.split](s) { return 'sp:' + s; } }; ['s'.match(o), 's'.replace(o, 'x'), 's'.search(o), 's'.split(o)].join('|')");
    try t.expectStr("$1-b|a$b|aXc", "['ab'.replace(/(a)/, '$$1-'), 'a$b'.replace('x', 'y'), 'abc'.replace(/(?:b)/, function (m) { return m.toUpperCase() === 'B' ? 'X' : ''; })].join('|')");
    try t.expectStr("true,true,false", "var r = /a/g; [RegExp(r) === r, RegExp[Symbol.species] === RegExp, new RegExp(r) === r].join()");
    try t.expectStr("TypeError", "try { Object.setPrototypeOf(Object.prototype, {}); } catch (e) { e.name }");
}

test "symbols" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("symbol,Symbol(a),a,true,false", "var s = Symbol('a'); [typeof s, String(s), s.description, s === s, Symbol('a') === s].join()");
    try t.expectStr("1,x,1", "var s = Symbol(), o = { [s]: 1, x: 2 }; [o[s], Object.keys(o), Object.getOwnPropertySymbols(o).length].join()");
    try t.expectStr("true,k,", "[Symbol.for('k') === Symbol.for('k'), Symbol.keyFor(Symbol.for('k')), Symbol.keyFor(Symbol())].join()");
    try t.expectStr("TypeError,TypeError", "var r = []; try { Symbol() + ''; } catch (e) { r.push(e.name); } try { new Symbol(); } catch (e) { r.push(e.name); } r.join()");
    // Symbol.iterator drives for-of, spread and destructuring.
    try t.expectStr("1,2,3|3", "var o = { [Symbol.iterator]() { var i = 0; return { next() { i++; return { value: i, done: i > 3 }; } }; } }; " ++
        "var [a] = o; [...o].join() + '|' + (function () { var s = 0; for (var x of o) s += x; return s - a - 2; })()");
    try t.expectStr("[object Foo],[object Symbol],[object Math],7", "var o = { [Symbol.toStringTag]: 'Foo' }; " ++
        "[String(o), Object.prototype.toString.call(Symbol()), String(Math), +{ [Symbol.toPrimitive]: function (h) { return h === 'number' ? 7 : 0; } }].join()");
    try t.expectStr("true,1,2,b", "var C = { [Symbol.hasInstance](v) { return v === 1; } }; var A = [1]; A[Symbol.isConcatSpreadable] = false; " ++
        "[1 instanceof C, [].concat(A).length, [].concat([1], [2]).length, 'ab'[Symbol.iterator]().next() && [...'ab'][1]].join()");
    try t.expectStr("𝟘,2", "var r = []; for (var c of '\\ud835\\udfd8') r.push(c); [r[0], '\\ud835\\udfd8'.length].join()");
}

test "classes" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("3,A,function,false", "class A { constructor(x) { this.x = x; } get y() { return this.x; } static of(x) { return new A(x); } } " ++
        "[A.of(3).y, A.name, typeof A, Object.keys(A.prototype).length > 0].join()");
    try t.expectStr("B:2:true:true", "class A { constructor(x) { this.x = x; } who() { return 'A'; } } class B extends A { constructor() { super(2); } who() { return 'B:' + this.x; } } " ++
        "var b = new B(); [b.who(), b instanceof A, Object.getPrototypeOf(B) === A].join(':')");
    try t.expectStr("A+B", "class A { m() { return 'A'; } } class B extends A { m() { return super.m() + '+B'; } } new B().m()");
    try t.expectStr("C,undefined", "var t; function F() { t = new.target; } class C extends F {} new C(); var r = [t.name]; F(); r.push(String(t)); r.join()");
    try t.expectStr("1,2,3", "class L extends Array {} var l = new L(); l.push(1, 2, 3); l instanceof L && l.join()");
    try t.expectStr("e,true", "class E extends Error {} var e = new E('e'); [e.message, e instanceof E].join()");
    // Derived constructors: `this` only after super(), and super() once.
    try t.expectError(error.ScriptError, "ReferenceError", "class A {} class B extends A { constructor() { this.x = 1; super(); } } new B()");
    try t.expectError(error.ScriptError, "ReferenceError", "class A {} class B extends A { constructor() { super(); super(); } } new B()");
    try t.expectError(error.ScriptError, "TypeError", "class A {} A()");
    try t.expectError(error.ScriptError, "TypeError", "class A extends 1 {}");
    try t.expectError(error.ScriptError, "syntax error", "class A { constructor() { super(); } }");
    try t.expectError(error.ScriptError, "syntax error", "class A { constructor() {} constructor() {} }");
    try t.expectError(error.ScriptError, "syntax error", "function f() { super.x; }");
    try t.expectError(error.ScriptError, "syntax error", "new.target");
    try t.expectStr("1,k", "var o = { __proto__: { k() { return 'k'; } }, m() { return super.k(); } }; [1, o.m()].join()");
    try t.expectStr("0,1", "class A { *g() { yield 0; yield 1; } } [...new A().g()].join()");
    // A yield in a computed key of a class in a generator.
    try t.expectStr("m", "function* g() { class C { [yield]() { return 'm'; } } return new C(); } var i = g(); i.next(); i.next('x').value.x()");
}

test "collections and promises" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("4,a,n,z,true,true,false,3", "var m = new Map([[1, 'a'], [2, 'b']]); m.set(NaN, 'n').set(-0, 'z'); " ++
        "[m.size, m.get(1), m.get(NaN), m.get(0), m.has(2), m.delete(2), m.has(2), m.size].join()");
    // Iteration is live: an entry added during it is visited, one
    // deleted is not.
    try t.expectStr("a1,c3", "var m = new Map([['a', 1], ['b', 2]]); var r = []; for (var [k, v] of m) { r.push(k + v); if (k === 'a') { m.delete('b'); m.set('c', 3); } } r.join()");
    try t.expectStr("4,1-2-3-4,true,true,true", "var s = new Set([1, 2, 2, 3]); s.add(4); " ++
        "[s.size, [...s].join('-'), s.has(2), Set.prototype.keys === Set.prototype.values, Set.prototype[Symbol.iterator] === Set.prototype.values].join()");
    // An iterator keeps its place when the deleted entries are dropped.
    try t.expectStr("90,10", "var s = new Set(); for (var i = 0; i < 100; i++) s.add(i); var it = s.values(); it.next(); " ++
        "for (var i = 0; i < 90; i++) s.delete(i); [it.next().value, s.size].join()");
    try t.expectStr("1,false,true,false,TypeError", "var k = {}, w = new WeakMap([[k, 1]]); var r = [w.get(k), w.has({}), w.delete(k), w.has(k)]; " ++
        "try { w.set(1, 2); } catch (e) { r.push(e.name); } r.join()");
    try t.expectStr("TypeError,[object Set Iterator],[object WeakSet],x", "var r = []; try { Map(); } catch (e) { r.push(e.name); } " ++
        "r.push(Object.prototype.toString.call(new Set().values()), String(new WeakSet())); new Map().forEach(function () { r.push('no'); }); " ++
        "new Set(['x']).forEach(function (v, k, s) { r.push(v); }); r.join()");
    // The jobs run when the script is done, in order.
    try t.expectStr("sync,end,a1,c3,b2", "var log = []; Promise.resolve(1).then(function (x) { log.push('a' + x); return 2; }).then(function (x) { log.push('b' + x); }); " ++
        "new Promise(function (res) { log.push('sync'); res(3); }).then(function (x) { log.push('c' + x); }); log.push('end'); log");
    try t.expectStr("x,y", "var log = []; Promise.reject(new Error('x')).catch(function (e) { log.push(e.message); }); " ++
        "new Promise(function () { throw 'y'; }).then(null, function (e) { log.push(e); }); log");
    try t.expectStr("r,1+2+3", "var log = []; Promise.all([1, Promise.resolve(2), { then: function (r) { r(3); } }]).then(function (v) { log.push(v.join('+')); }); " ++
        "Promise.race([new Promise(function () {}), Promise.resolve('r')]).then(function (v) { log.push(v); }); log");
    try t.expectStr("1,2,3", "var log = []; var p = Promise.resolve(1); p.then(function () { log.push(1); Promise.resolve().then(function () { log.push(3); }); }); " ++
        "p.then(function () { log.push(2); }); log");
    // An unhandled rejection is no error; jobs that make jobs forever
    // stop at the step limit.
    try t.expectStr("ok", "Promise.reject(1); 'ok'");
    try t.expectError(error.StepLimit, "", "function f() { Promise.resolve().then(f); } f();");
    try t.expectError(error.StepLimit, "", "var m = new Map(); for (var i = 0; ; i++) { m.set(i, i); m.delete(i); }");
}

test "proxy and reflect" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("get:a,1,set:b,2,has:c,true,del:a,true", "var log = []; var p = new Proxy({ a: 1 }, { " ++
        "get(t, k, r) { log.push('get:' + k); return t[k]; }, set(t, k, v) { log.push('set:' + k); t[k] = v; return true; }, " ++
        "has(t, k) { log.push('has:' + k); return true; }, deleteProperty(t, k) { log.push('del:' + k); return delete t[k]; } }); " ++
        "log.push(p.a); p.b = 2; log.push(p.b === undefined ? 'no' : 2); log.pop(); log.pop(); log.push(2); log.push('c' in p); log.push(delete p.a); log.join()");
    try t.expectStr("x,y", "Object.keys(new Proxy({}, { ownKeys() { return ['x', 'y']; }, getOwnPropertyDescriptor() { return { value: 1, enumerable: true, configurable: true }; } })).join()");
    try t.expectStr("6,object,function", "var f = new Proxy(function (a, b) { return a + b; }, { apply(t, th, args) { return t(...args) * 2; } }); " ++
        "[f(1, 2), typeof new Proxy({}, {}), typeof f].join()");
    try t.expectStr("true,1", "var C = new Proxy(function () {}, { construct(t, args, nt) { return { n: args[0] }; } }); var o = new C(1); [o instanceof Object, o.n].join()");
    try t.expectStr("true,TypeError", "var r = Proxy.revocable({}, {}); r.revoke(); var e; try { r.proxy.x; } catch (x) { e = x; } [Array.isArray(new Proxy([], {})), e.name].join()");
    // Invariants: a trap may not report a non-configurable property away.
    try t.expectError(error.ScriptError, "TypeError", "var o = {}; Object.defineProperty(o, 'k', { value: 1 }); 'k' in new Proxy(o, { has() { return false; } })");
    try t.expectError(error.ScriptError, "TypeError", "var o = Object.freeze({ k: 1 }); new Proxy(o, { get() { return 2; } }).k");
    try t.expectError(error.ScriptError, "TypeError", "Proxy({}, {})");
    try t.expectStr("3,true,a,b,1,false", "var o = { a: 1 }; Reflect.set(o, 'b', 2); " ++
        "[Reflect.apply(Math.max, null, [1, 3]), Reflect.has(o, 'a'), Reflect.ownKeys(o).join(), Reflect.get(o, 'a'), Reflect.defineProperty(Object.freeze({}), 'x', { value: 1 })].join()");
    try t.expectStr("true,B", "class A {} class B {} var o = Reflect.construct(A, [], B); [o instanceof B, o.constructor.name].join()");
    // A proxy on the prototype chain sees gets and sets of what is missing.
    try t.expectStr("get:z,set:w,1", "var log = []; var o = Object.create(new Proxy({}, { get(t, k, r) { log.push('get:' + k); }, " ++
        "set(t, k, v, r) { log.push('set:' + k); return Reflect.set(t, k, v, r); } })); o.z; o.w = 1; log.push(Object.prototype.hasOwnProperty.call(o, 'w') ? 1 : 0); log.join()");
    // A proxy chain of any length ends within the bounds.
    try t.expectError(error.StepLimit, "", "var p = {}; for (;;) p = new Proxy(p, {});");
}

test "binary data" {
    var t = T.init();
    defer t.deinit();
    try t.expectStr("8,0,0", "var b = new ArrayBuffer(8); [b.byteLength, new Uint8Array(b)[7], b.slice(2, 4).byteLength - 2].join()");
    try t.expectStr("-1,255,255,0,-128", "var a = new Int8Array([255]), u = new Uint8Array([-1]), c = new Uint8ClampedArray([300, -5]); [a[0], u[0], c[0], c[1], new Int8Array([128])[0]].join()");
    try t.expectStr("1,2,0.5", "var f = Float64Array.of(1, 2, 0.5); [f[0], f[1], f[2]].join()");
    // Typed arrays read and write the same bytes, little-endian.
    try t.expectStr("513,1,2", "var b = new ArrayBuffer(4), u16 = new Uint16Array(b), u8 = new Uint8Array(b); u8[0] = 1; u8[1] = 2; [u16[0], u8[0], u8[1]].join()");
    try t.expectStr("258,513,-1", "var v = new DataView(new ArrayBuffer(4)); v.setUint16(0, 258); [v.getUint16(0), v.getUint16(0, true), (v.setInt16(2, -1), v.getInt16(2))].join()");
    try t.expectStr("3,4,0,2,4,6", "var a = new Int32Array([1, 2, 3]); var m = a.map(function (x) { return x * 2; }); [a.length, a.byteOffset + 4, a.indexOf(9) + 1, m].join()");
    // Integer-indexed: no new elements, numeric keys never reach the prototype.
    try t.expectStr("undefined,undefined,false,0,1", "var a = new Uint8Array(1); a[5] = 1; a['-0'] = 1; Uint8Array.prototype[3] = 9; [String(a[5]), String(a[3]), 5 in a, Object.keys(a), a.length].join()");
    try t.expectStr("1,2,3|1,2,3,", "var a = new Float32Array([3, 1, 2]); a.sort(); var s = ''; for (var x of a) s += x + ','; a.join() + '|' + s");
    try t.expectStr("9,3,3,2", "var a = new Uint8Array([1, 2, 3, 4]); var s = a.subarray(1, 3); a[1] = 9; [s.join(), s.buffer === a.buffer ? s.length + 1 : 0, s.byteOffset + 1].join()");
    try t.expectStr("[object Uint8Array],undefined,true", "[Object.prototype.toString.call(new Uint8Array(0)), String(new Uint8Array(0).constructor.prototype.__proto__[Symbol.toStringTag]), Uint8Array.prototype[Symbol.iterator] === Uint8Array.prototype.values].join()");
    try t.expectStr("TypeError,TypeError,RangeError,RangeError", "var r = []; function t(f) { try { f(); r.push('none'); } catch (e) { r.push(e.name); } } " ++
        "t(function () { Uint8Array(1); }); t(function () { new (Object.getPrototypeOf(Int8Array))(); }); t(function () { new Int16Array(new ArrayBuffer(3), 1); }); t(function () { new DataView(new ArrayBuffer(1)).getInt32(0); }); r.join()");
    // Buffers are bounded by the run's memory.
    try t.expectError(error.ScriptError, "too large", "new ArrayBuffer(1e12)");
    try t.expectError(error.ScriptError, "too large", "new Float64Array(2e9)");
}

test "eval and Function stay inside the sandbox" {
    var t = T.init();
    defer t.deinit();
    t.budget.limits.steps_per_run = 100_000;
    try t.expectError(error.StepLimit, "", "eval('for (;;) {}')");
    try t.expectError(error.StepLimit, "", "new Function('while (true) {}')()");
    try t.expectError(error.StepLimit, "", "(0, eval)('var s = 0; while (true) s++;')");
    t.budget.limits.steps_per_run = 2_000_000;
    try t.expectError(error.TooDeep, "", "eval('function r() { return eval(\"r()\"); } r()')");
    try t.expectError(error.ScriptError, "too long", "var s = 'xx'; for (;;) s = eval('s + s');");
    try t.expectError(error.ScriptError, "nests too deeply", "eval(Array(2000).join('['))");
    try t.expectStr("typeof", "typeof require + typeof process + typeof fetch == 'undefinedundefinedundefined' ? 'typeof' : 'leak'");
}

/// A context of its own for the snapshot tests: scripts run in it, and
/// their results as text.
const SnapT = struct {
    arena: std.heap.ArenaAllocator,
    host: sandbox.NullHost = .{},
    budget: sandbox.Budget = .{},
    d: Diag = .{},
    ctx: *Context = undefined,

    /// In place: the context keeps pointers to the budget and the diag.
    fn init(t: *SnapT) !void {
        t.* = .{ .arena = .init(testing.allocator) };
        t.ctx = try Context.init(t.arena.allocator(), t.host.host(), &t.budget, &t.d);
    }

    fn deinit(t: *SnapT) void {
        t.arena.deinit();
    }

    fn run(t: *SnapT, src: []const u8) !HValue {
        var pd: Diag = .{};
        t.budget.begin();
        return t.ctx.run(try parse(t.arena.allocator(), src, &pd)) catch |e| {
            std.debug.print("{s}: {s}\n", .{ src, t.d.message });
            return e;
        };
    }
};

test "a context's state saved and put back: in place, and in a context made again" {
    var t: SnapT = undefined;
    try t.init();
    defer t.deinit();
    var tmp: std.heap.ArenaAllocator = .init(testing.allocator);
    defer tmp.deinit();
    _ = try t.run(
        \\var n = 1, s = 'a', when = new Date(5), lib = {a: [1, 'x'], f: function () { return 2; }}; g = 5;
        \\let lexical = 'l'; const fixed = 3;
        \\function inc() { return ++n; }
        \\function Point(x) { this.x = x; }
        \\Point.prototype.norm = function () { return this.x * 2; };
        \\var p = new Point(3);
        \\var counter = (function () { var c = 0; return function () { return ++c; }; })();
        \\counter();
        \\var alias = lib.a; lib.self = lib;
        \\Array.prototype.sum = function () { var t = 0; for (var i = 0; i < this.length; i++) t += this[i]; return t; };
        \\var re = /a+/g, twice = function (x) { return 2 * x; }.bind(null, 21), boxed = new Number(4), err = new TypeError('no');
        \\var acc = {v: 1, get double() { return this.v * 2; }, set double(x) { this.v = x / 2; }};
        \\var frozen = Object.freeze({k: 1}), sealed = Object.seal({k: 1}), locked = {};
        \\Object.defineProperty(locked, 'ro', {value: 'r', writable: false, enumerable: false, configurable: false});
        \\var holes = [1, , 3], sparse = []; sparse[5000000] = 'far';
        \\var made = eval('(function (x) { return x + 100; })'), ctor = new Function('a', 'b', 'return a * b + n;');
        \\var arrow = (y) => y + n, args = (function () { return arguments; })(7, 8);
        \\var it = [10, 20].values(); it.next();
    );
    var saved_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer saved_arena.deinit();
    const saved = try t.ctx.save(saved_arena.allocator(), tmp.allocator(), .{}, null);
    try testing.expect(saved.complete);
    // What Math.random gives next, which a restore gives again.
    const next_random = try testing.allocator.dupe(u8, (try t.run("String(Math.random())")).string);
    defer testing.allocator.free(next_random);
    _ = try t.run(
        \\inc(); s += 'b'; when = 0; lib.a.push(3); lib.k = 1; g = 6; h = 7; var m = 9; p.x = 10; lexical = 'changed';
        \\Point.prototype.norm = function () { return -1; };
        \\function later() { return 'later'; }
        \\counter(); counter();
        \\inc = function () { return 'redefined'; };
        \\delete Array.prototype.sum; Array.prototype.extra = 1;
        \\re.lastIndex = 5; lib.self = null; boxed = 0; err.message = 'yes';
        \\acc.double = 10; Object.defineProperty(acc, 'double', {value: 0});
        \\sealed.k = 2; locked = null; holes[1] = 2; sparse[5000000] = 'near'; made = 0; ctor = 1; it.next(); Math.random();
    );
    var again_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer again_arena.deinit();
    try testing.expect(!saved.eql(&try t.ctx.save(again_arena.allocator(), tmp.allocator(), .{}, null)));
    const check =
        \\[n, s, when.getTime(), lib.a.length, lib.k, g, typeof h, typeof m, lib.f(), inc(), p.x, p.norm(), p instanceof Point,
        \\ typeof later, counter(), alias === lib.a, lib.self === lib, [1, 2].sum(), typeof [].extra, re.lastIndex, twice(),
        \\ boxed + 1, err instanceof TypeError, err.message, lexical, fixed,
        \\ acc.double, (acc.double = 8, acc.v), Object.isFrozen(frozen), (frozen.k = 2, frozen.k), Object.isSealed(sealed), sealed.k,
        \\ (locked.ro = 'w', locked.ro), Object.getOwnPropertyDescriptor(locked, 'ro').configurable, Object.keys(locked).length,
        \\ 1 in holes, holes.length, sparse[5000000], sparse.length, made(1), ctor(2, 3), arrow(1), args[1], args.length,
        \\ it.next().value, Math.random()].join()
    ;
    const want = try std.mem.concat(testing.allocator, u8, &.{ "1,a,5,2,,5,undefined,undefined,2,2,3,6,true,undefined,2,true,true,3,undefined,0,42,5,true,no,l,3," ++
        "2,4,true,1,true,1,r,false,0,false,3,far,5000001,101,8,3,8,2,20,", next_random });
    defer testing.allocator.free(want);
    // In place: as it was, the same objects (identity kept).
    const p_before = t.ctx.it.global.props.find("p").?.value.object;
    _ = try t.ctx.restore(&saved, tmp.allocator(), null);
    var after_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer after_arena.deinit();
    try testing.expect(saved.eql(&try t.ctx.save(after_arena.allocator(), tmp.allocator(), .{}, null)));
    try testing.expectEqual(p_before, t.ctx.it.global.props.find("p").?.value.object);
    try testing.expectEqualStrings(want, (try t.run(check)).string);

    // In a context made again: the same state, its functions found in
    // their code (scripts, eval, the Function constructor).
    var t2: SnapT = undefined;
    try t2.init();
    defer t2.deinit();
    _ = try t2.run("var n = 100, unrelated = 1;");
    const got = try t2.ctx.restore(&saved, tmp.allocator(), null);
    try testing.expectEqual(@as(usize, 0), got.functions_gone);
    try testing.expectEqualStrings("undefined", (try t2.run("typeof unrelated")).string);
    try testing.expectEqualStrings(want, (try t2.run(check)).string);
    // A strict function stays strict, a frozen object frozen.
    try testing.expect((try t2.run("'use strict'; try { frozen.k = 5; false } catch (e) { e instanceof TypeError }")).boolean);
}

test "a context's state is saved within limits, whole or not at all" {
    var t: SnapT = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();
    _ = try t.run("var big = []; for (var i = 0; i < 200; i++) big.push('item ' + i); var x = 1;");
    const few = try t.ctx.save(a, a, .{ .values = 100 }, null);
    try testing.expect(!few.complete);
    try testing.expectEqual(Saved.Over.values, few.over.?);
    const short = try t.ctx.save(a, a, .{ .bytes = 100 }, null);
    try testing.expectEqual(Saved.Over.bytes, short.over.?);
    // Put back, an incomplete save changes nothing.
    _ = try t.run("x = 2;");
    _ = try t.ctx.restore(&few, a, null);
    try testing.expectEqual(@as(f64, 2), (try t.run("x")).number);
    try testing.expect((try t.ctx.save(a, a, .{}, null)).complete);
    // A copy is the same state.
    const whole = try t.ctx.save(a, a, .{}, null);
    var copy_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer copy_arena.deinit();
    const copy = try whole.dupe(copy_arena.allocator(), a);
    try testing.expect(copy.eql(&whole));
}

/// The ES2015 objects a snapshot keeps (`es2015_setup`), what changes them
/// (`es2015_change`), and what they give then (`es2015_check`, with
/// Node's answers in `es2015_want`).
const es2015_setup =
    \\var log = [];
    \\var m = new Map([['a', 1], ['b', 2], ['c', 3]]); m.delete('b'); m.set('d', 4);
    \\var mi = m.entries(); mi.next();
    \\var st = new Set([1, 2, 3]); st.delete(1); var sti = st.values();
    \\var wkey = {k: 1}, wm = new WeakMap([[wkey, 'kept']]), ws = new WeakSet([wkey]); wm.set({}, 'lost');
    \\var sym = Symbol('mine'), reg = Symbol.for('app');
    \\var so = {[sym]: 'by symbol', [Symbol.iterator]: function* () { yield 'it'; }, plain: 1};
    \\class Base { constructor(x) { this.x = x; } get twice() { return this.x * 2; } who() { return 'base'; } static make() { return new this(5); } }
    \\class Derived extends Base { constructor() { super(3); this.arrow = () => this.x + (new.target === Derived ? 1 : 0); } who() { return 'derived>' + super.who(); } }
    \\class Implicit extends Base {}
    \\var d = new Derived(), im = new Implicit(7);
    \\var settle; var p1 = new Promise(function (res) { settle = res; }); p1.then(function (v) { log.push('then ' + v); });
    \\var allp = Promise.all([p1, 2]).then(function (vs) { log.push('all ' + vs.join('+')); });
    \\var target = {t: 1}, prox = new Proxy(target, { get: function (t, k) { return k === 'virtual' ? 'v' : t[k]; } });
    \\var rev = Proxy.revocable({}, {}); rev.revoke(); var revoked = rev.proxy;
    \\var buf = new ArrayBuffer(8), u8 = new Uint8Array(buf, 2, 4), dv = new DataView(buf); u8[0] = 7; dv.setUint16(6, 0x1234);
    \\var detachme = new ArrayBuffer(4);
    \\function* counter() { var i = 0; try { while (true) { var got = yield i++; if (got) log.push('got ' + got); } } finally { log.push('closed'); } }
    \\var c1 = counter(); c1.next(); c1.next();
    \\function* deleg() { yield 'x'; yield* [10, 20, 30]; return 'end'; }
    \\var g2 = deleg(); g2.next(); g2.next();
    \\function* inArgs() { return Math.max(1, yield 'a', yield 'b'); }
    \\var g3 = inArgs(); g3.next(); g3.next(5);
    \\function* lit() { var o = { [yield 'k']: [1, yield 'v', 3] }; return JSON.stringify(o); }
    \\var g4 = lit(); g4.next(); g4.next('key');
    \\var si = 'ab'[Symbol.iterator](); si.next();
    \\var onDetached = new Int16Array(detachme);
    \\class K extends Base { *items() { var first = yield super.who(); yield first + this.x; } }
    \\var kg = new K(4).items(); kg.next(); var kg2 = new K(5).items();
    \\var GF = Object.getPrototypeOf(function* () {}).constructor;
    \\var fg = new GF('a', 'yield a; yield a * 2;')(21); fg.next();
    \\var eg = eval('(function* () { yield 1; yield 2; })')(); eg.next();
    \\function* walk(o) { for (var k in o) yield k; } var wk = walk({p: 1, q: 2, r: 3}); wk.next();
    \\function* each(s) { for (var v of s) { let w = v * 10; yield w; } } var ev = each(new Set([1, 2, 3])); ev.next();
    \\function* pat() { var [a, b = yield 'dflt', ...rest] = [1, undefined, 3, 4]; var {x, y = yield 'y'} = {x: 'X'}; return [a, b, rest.join(), x, y].join(); }
    \\var pg = pat(); pg.next(); pg.next('B');
    \\function tag(s) { return s; } function tpl() { return tag`a${1}b`; } var kept = tpl();
    \\var tplEval = eval('(function () { return tag`e`; })'), keptEval = tplEval();
;
const es2015_change =
    \\m.clear(); mi.next(); st.add(9); sti.next(); wm.delete(wkey); ws.delete(wkey); so[sym] = 'changed'; delete so[Symbol.iterator];
    \\Base.prototype.who = function () { return 'changed'; }; d.x = 100; settle('early');
    \\target.t = 2; u8[0] = 99; dv.setUint16(6, 1); buf = null;
    \\c1.return(); g2.next(); g2.next(); g3.next(1); g4.next(0); si.next(); kg.next('z'); kg2.next(); fg.next(); eg.next(); wk.next(); ev.next(); pg.next('Z');
    \\log.push('changed'); sym = Symbol('other'); reg = null;
;
const es2015_check = [_][]const u8{
    \\[[...m.entries()].join(';'), mi.next().value.join(':'), [...st].join(), sti.next().value, wm.get(wkey), wm.has(wkey), ws.has(wkey),
    \\ typeof sym, sym.toString(), so[sym], Symbol.for('app') === reg, Symbol.keyFor(reg), [...so].join(), Object.getOwnPropertySymbols(so).length,
    \\ d.who(), d.twice, d.arrow(), Derived.make().x, im.x, im instanceof Implicit, d instanceof Base, Implicit.make() instanceof Implicit,
    \\ prox.virtual, prox.t, (function () { try { revoked.x; return 'no'; } catch (e) { return e.name; } })(),
    \\ u8[0], dv.getUint16(6), u8.length, u8.byteOffset, buf.byteLength, detachme.byteLength,
    \\ c1.next('hi').value, g2.next().value, g2.next().value, g2.next().value, g3.next(9).value, g4.next(2).value, si.next().value, si.next().done,
    \\ log.join('|')].join(' / ')
    ,
    \\[onDetached.length, kg.next('f').value, kg2.next().value, fg.next().value, eg.next().value, wk.next().value, ev.next().value, pg.next('Y').value,
    \\ tpl() === kept, Object.isFrozen(kept), kept.raw.join(), tplEval() === keptEval].join(' / ')
    ,
    "settle('again'); log.join('|')",
    // Drained by the run before.
    "log.join('|')",
};
const es2015_want = [_][]const u8{
    \\a,1;c,3;d,4 / c:3 / 2,3 / 2 / kept / true / true / symbol / Symbol(mine) / by symbol / true / app / it / 2 / derived>base / 6 / 4 / 3 / 7 / true / true / true / v / 1 / TypeError / 7 / 4660 / 4 / 2 / 8 / 0 / 2 / 20 / 30 / end / 9 / {"key":[1,2,3]} / b / true / got hi
    ,
    "0 / f4 / base / 42 / 2 / q / 20 / 1,B,3,4,X,Y / true / true / a,b / true",
    "got hi|job q",
    "got hi|job q|then again|all again+2",
};

fn expectES2015(t: *SnapT) !void {
    for (es2015_check, es2015_want) |src, want| try testing.expectEqualStrings(want, (try t.run(src)).string);
}

fn globalObject(t: *SnapT, name: []const u8) *interp.Object {
    return t.ctx.it.global.props.find(name).?.value.object;
}

test "ES2015 objects saved and put back: in place, and in a context made again" {
    var t: SnapT = undefined;
    try t.init();
    defer t.deinit();
    var tmp: std.heap.ArenaAllocator = .init(testing.allocator);
    defer tmp.deinit();
    _ = try t.run(es2015_setup);
    _ = try detachArrayBuffer(t.ctx.it, .{ .object = globalObject(&t, "detachme") });
    // A run that fails leaves the promise jobs it queued, which a save keeps.
    var pd: Diag = .{};
    t.budget.begin();
    try testing.expectError(error.ScriptError, t.ctx.run(try parse(t.arena.allocator(), "Promise.resolve('q').then(function (v) { log.push('job ' + v); }); throw 1;", &pd)));
    try testing.expectEqual(@as(usize, 1), t.ctx.it.jobs.items.len - t.ctx.it.job_head);
    var saved_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer saved_arena.deinit();
    const saved = try t.ctx.save(saved_arena.allocator(), tmp.allocator(), .{}, null);
    try testing.expect(saved.complete);
    // A WeakMap keeps the entries whose keys are reached otherwise.
    for (saved.colls) |c| if (c.kind == .weakmap) try testing.expectEqual(@as(usize, 1), c.entries.len);
    const copy = try saved.dupe(saved_arena.allocator(), tmp.allocator());
    try testing.expect(copy.eql(&saved));

    _ = try t.run(es2015_change);
    var again_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer again_arena.deinit();
    try testing.expect(!saved.eql(&try t.ctx.save(again_arena.allocator(), tmp.allocator(), .{}, null)));
    // The strings objects of tagged templates kept, by their sites.
    try testing.expectEqual(@as(usize, 2), saved.templates.len);
    // In place: the same objects, and what they hold.
    const m = globalObject(&t, "m");
    const coll = m.data.coll;
    const c1 = globalObject(&t, "c1").data.generator;
    const p1 = globalObject(&t, "p1").data.promise;
    _ = try t.ctx.restore(&saved, tmp.allocator(), null);
    var after_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer after_arena.deinit();
    try testing.expect(saved.eql(&try t.ctx.save(after_arena.allocator(), tmp.allocator(), .{}, null)));
    try testing.expectEqual(m, globalObject(&t, "m"));
    try testing.expectEqual(coll, globalObject(&t, "m").data.coll);
    try testing.expectEqual(c1, globalObject(&t, "c1").data.generator);
    try testing.expectEqual(p1, globalObject(&t, "p1").data.promise);
    try expectES2015(&t);

    // In a context made again (from the copy): a symbol of Symbol.for is
    // the registry's there, the generators go on from where they were.
    var t2: SnapT = undefined;
    try t2.init();
    defer t2.deinit();
    _ = try t2.run("var pre = Symbol.for('app'), unrelated = 1; Symbol('one'); Symbol('two');");
    const got = try t2.ctx.restore(&copy, tmp.allocator(), null);
    try testing.expectEqual(@as(usize, 0), got.functions_gone);
    try testing.expectEqual(@as(usize, 0), got.templates_gone);
    try testing.expectEqual(@as(usize, 1), globalObject(&t2, "wm").data.coll.size);
    try expectES2015(&t2);
    try testing.expectEqualStrings("undefined", (try t2.run("typeof unrelated")).string);
}

test "a script's template strings: the same object when the script runs again, in a context made again too" {
    var t: SnapT = undefined;
    try t.init();
    defer t.deinit();
    var tmp: std.heap.ArenaAllocator = .init(testing.allocator);
    defer tmp.deinit();
    // No function in it: the code is named for its tagged template.
    const src = "var again = Object`x${1}y`; if (typeof first == 'undefined') first = again; String(first === again)";
    var pd: Diag = .{};
    const script = try parse(t.arena.allocator(), src, &pd);
    t.budget.begin();
    try testing.expectEqualStrings("true", (try t.ctx.run(script)).string);
    const saved = try t.ctx.save(t.arena.allocator(), tmp.allocator(), .{}, null);
    try testing.expectEqual(@as(usize, 1), saved.templates.len);
    t.budget.begin();
    try testing.expectEqualStrings("true", (try t.ctx.run(script)).string);

    var t2: SnapT = undefined;
    try t2.init();
    defer t2.deinit();
    const got = try t2.ctx.restore(&saved, tmp.allocator(), null);
    try testing.expectEqual(@as(usize, 0), got.templates_gone);
    // The script as the restore parsed it again: its site gives the object kept.
    const known = (try t2.ctx.known(src)).?;
    t2.budget.begin();
    try testing.expectEqualStrings("true", (try t2.ctx.run(known)).string);
    // Parsed apart, it is another site, with another object.
    try testing.expectEqualStrings("false", (try t2.run(src)).string);
}

test "a generator whose code is deeper than the stack is saved and put back" {
    var t: SnapT = undefined;
    try t.init();
    defer t.deinit();
    var tmp: std.heap.ArenaAllocator = .init(testing.allocator);
    defer tmp.deinit();
    const a = testing.allocator;
    // A chain the parser builds in a loop, in a branch never taken: the
    // walk of the generator's code once recursed for each link.
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    try src.appendSlice(a, "function* g() { if (false) { x");
    for (0..120_000) |_| try src.appendSlice(a, ".b");
    try src.appendSlice(a, "; } var got = yield 1; yield got * 2; } var it = g(); it.next();");
    _ = try t.run(src.items);
    var saved_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer saved_arena.deinit();
    const saved = try t.ctx.save(saved_arena.allocator(), tmp.allocator(), .{}, null);
    try testing.expect(saved.complete);
    var t2: SnapT = undefined;
    try t2.init();
    defer t2.deinit();
    const got = try t2.ctx.restore(&saved, tmp.allocator(), null);
    try testing.expectEqual(@as(usize, 0), got.functions_gone);
    try testing.expectEqual(@as(f64, 42), (try t2.run("it.next(21).value")).number);
}

test "a state a snapshot cannot copy exactly is not kept, and the variables stay" {
    var t: SnapT = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();
    _ = try t.run("function* g() { yield 1; } var gen = g(), x = 1;");
    // Only a host's function, called from inside a generator, could take
    // a state then.
    const g = globalObject(&t, "gen").data.generator;
    g.state = .running;
    const s = try t.ctx.save(a, a, .{}, null);
    try testing.expect(!s.complete);
    try testing.expectEqual(Saved.Over.unsupported, s.over.?);
    g.state = .start;
    _ = try t.run("x = 2;");
    _ = try t.ctx.restore(&s, a, null);
    try testing.expectEqual(@as(f64, 2), (try t.run("x")).number);
    try testing.expectEqual(@as(f64, 1), (try t.run("gen.next().value")).number);
}
