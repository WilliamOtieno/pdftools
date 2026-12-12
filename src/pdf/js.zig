//! The JavaScript interpreter for the scripts of forms: XFA calculate
//! and validate scripts, AcroForm field scripts. It runs against a
//! sandbox.Host, which supplies the form's objects; the interpreter
//! itself has no I/O and no access to anything else.
//!
//! The language is ECMAScript 5.1: strict mode, getters and setters and
//! property descriptors (Object.defineProperty and the rest), `with`,
//! eval (direct and indirect) and the Function constructor, JSON, every
//! built-in of the specification (Array extras, String.prototype.trim,
//! Date.prototype.toISOString, Date.now ...), regular expressions as
//! the specification has them (with the web syntax of Annex B), and
//! automatic semicolon insertion. Of ES2015 it has arrow functions,
//! template literals, let and const (block scoped, with the temporal
//! dead zone), for-of over arrays and strings, default parameters, rest
//! parameters and spread, destructuring, and shorthand properties and
//! methods; not classes, generators, symbols, modules or the newer
//! built-in objects. Acrobat's util (printd, printx, printf, scand),
//! console.println and app.alert are there too (recorded through the
//! host as notes). Local time is UTC and Math.random is seeded the same
//! way every run, so a run depends on nothing outside it.
//!
//! eval and the Function constructor stay inside the sandbox: the code
//! they make runs under the same budget. Every step counts against the
//! budget, calls and native stack are bounded, strings and arrays have
//! length caps, and all memory comes from the allocator given to `run`
//! (an arena with a ceiling; there is no garbage collection within a
//! run).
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
const num = @import("js/num.zig");
const ustr = @import("js/str.zig");
const b_date = @import("js/b_date.zig");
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

/// Parse a script; error.ScriptError (described in `d`) when it is not
/// valid. The script may be run many times.
pub fn parse(a: Allocator, src: []const u8, d: *Diag) (error{ ScriptError, OutOfMemory })!Script {
    return parser.parse(a, src, d, .{});
}

/// Run a parsed script against `host`. Its value is the completion value
/// of the script (as for eval), converted for the host; error.ScriptError
/// (described in `d`) for an uncaught exception.
pub fn run(a: Allocator, script: Script, host: Host, budget: *sandbox.Budget, d: *Diag) Error!HValue {
    const it = Interp.init(a, host, budget, d) catch |e| return switch (e) {
        error.Throw => error.ScriptError,
        else => |x| x,
    };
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
        else => |x| {
            d.line = it.line;
            return x;
        },
    };
}

fn runIn(it: *Interp, script: Script) interp.Err!HValue {
    if (it.host.this()) |r| it.this_val = .{ .object = try it.wrap(r) };
    const v = try exec.runScript(it, script);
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
    try t.expectError(error.ScriptError, "syntax error", "class A {}");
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
    try t.expectError(error.ScriptError, "array too long", "var a = [1]; while (true) a[a.length * 2] = 1;");
    try t.expectError(error.StepLimit, "", "eval('while (true) {}')");
    try t.expectError(error.TooDeep, "", "var f = new Function('f()'); f()");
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
