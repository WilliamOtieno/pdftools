//! The core of the JavaScript interpreter: values, objects and their
//! properties as ECMAScript 5.1 defines them ([[GetOwnProperty]],
//! [[DefineOwnProperty]], [[Get]], [[Put]], [[Delete]] with the array,
//! string and arguments exotics), environments, conversions, calls and
//! the bridge to the host. Statements and expressions are in exec.zig,
//! the built-in objects in the b_*.zig files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sandbox = @import("../sandbox.zig");
const ast = @import("ast.zig");
const num = @import("num.zig");
const regex = @import("regex.zig");
const ustr = @import("str.zig");
const exec = @import("exec.zig");
const builtins = @import("builtins.zig");
const b_collection = @import("b_collection.zig");
const b_promise = @import("b_promise.zig");
const b_proxy = @import("b_proxy.zig");
const b_buffer = @import("b_buffer.zig");
const b_typed = @import("b_typed.zig");

const Host = sandbox.Host;
const HRef = sandbox.Ref;
const HValue = sandbox.Value;
const Diag = sandbox.Diag;

pub const Error = sandbox.Error;
/// Throw: an exception (in `thrown`). Yield and GenReturn are the
/// inner workings of generators (exec.zig): a generator's body stops at
/// a `yield`, or is resumed with a return; neither leaves the body.
pub const Err = sandbox.Error || error{ Throw, Yield, GenReturn };

pub const Value = union(enum) {
    undefined,
    null,
    boolean: bool,
    number: f64,
    /// CESU-8 text (see str.zig).
    string: []const u8,
    symbol: *Symbol,
    object: *Object,

    pub fn num(x: f64) Value {
        return .{ .number = x };
    }
    pub fn str(s: []const u8) Value {
        return .{ .string = s };
    }
    pub fn bool_(b: bool) Value {
        return .{ .boolean = b };
    }
    pub fn obj(o: *Object) Value {
        return .{ .object = o };
    }
    pub fn isCallable(v: Value) bool {
        return v == .object and v.object.callable();
    }
};

pub const Class = enum { object, array, arguments, function, error_, boolean, number, string, symbol, date, regexp, math, json, host, list, proxy, array_buffer, typed_array, data_view };

/// A symbol. As a property key it is `key`: 0xFF and its number in the
/// interpreter's list of symbols, text no string has (CESU-8 has no 0xFF
/// byte), so symbol keys live with string keys in a PropMap.
pub const Symbol = struct {
    description: ?[]const u8,
    key: []const u8,
    /// Made by Symbol.for.
    registered: bool = false,
};

/// The well-known symbols, the first symbols of every interpreter.
pub const WellKnown = enum(u8) {
    hasInstance,
    isConcatSpreadable,
    iterator,
    match,
    replace,
    search,
    species,
    split,
    toPrimitive,
    toStringTag,
    unscopables,

    /// Its property key (static: a container-level constant).
    pub fn key(comptime w: WellKnown) []const u8 {
        return &struct {
            const k = symKey(@backingInt(w));
        }.k;
    }

    /// The name of a function at this key: "[Symbol.iterator]".
    pub fn fname(comptime w: WellKnown) []const u8 {
        return "[Symbol." ++ @tagName(w) ++ "]";
    }
};

/// The property key of symbol number `i`.
pub fn symKey(i: u32) [5]u8 {
    return .{ 0xFF, @truncate(i), @truncate(i >> 8), @truncate(i >> 16), @truncate(i >> 24) };
}

pub fn isSymKey(k: []const u8) bool {
    return k.len == 5 and k[0] == 0xFF;
}

pub const Attrs = packed struct(u8) {
    writable: bool = false,
    enumerable: bool = false,
    configurable: bool = false,
    accessor: bool = false,
    deleted: bool = false,
    _pad: u3 = 0,

    pub const all: Attrs = .{ .writable = true, .enumerable = true, .configurable = true };
    /// Built-in methods: writable, configurable, not enumerable.
    pub const hidden: Attrs = .{ .writable = true, .configurable = true };
    pub const none: Attrs = .{};
};

pub const Prop = struct {
    key: []const u8,
    value: Value = .undefined,
    getter: ?*Object = null,
    setter: ?*Object = null,
    attrs: Attrs,
};

/// An own property as found (virtual ones included).
pub const Own = struct {
    value: Value = .undefined,
    getter: ?*Object = null,
    setter: ?*Object = null,
    attrs: Attrs,
};

/// A property descriptor: absent fields are null.
pub const Desc = struct {
    value: ?Value = null,
    get: ?Value = null,
    set: ?Value = null,
    writable: ?bool = null,
    enumerable: ?bool = null,
    configurable: ?bool = null,

    pub fn isAccessor(d: Desc) bool {
        return d.get != null or d.set != null;
    }
    pub fn isData(d: Desc) bool {
        return d.value != null or d.writable != null;
    }
    pub fn data(v: Value, a: Attrs) Desc {
        return .{ .value = v, .writable = a.writable, .enumerable = a.enumerable, .configurable = a.configurable };
    }
};

/// A property key: an array index or another string.
pub const Key = union(enum) {
    idx: u32,
    str: []const u8,

    pub fn of(s: []const u8) Key {
        if (num.arrayIndex(s)) |i| return .{ .idx = i };
        return .{ .str = s };
    }

    /// The key as text, in `buf` for an index.
    pub fn text(k: Key, buf: *[10]u8) []const u8 {
        return switch (k) {
            .str => |s| s,
            .idx => |i| std.fmt.bufPrint(buf, "{d}", .{i}) catch unreachable,
        };
    }

    pub fn eqlStr(k: Key, s: []const u8) bool {
        return k == .str and std.mem.eql(u8, k.str, s);
    }

    pub fn isSym(k: Key) bool {
        return k == .str and isSymKey(k.str);
    }

    pub fn sym(comptime w: WellKnown) Key {
        return .{ .str = w.key() };
    }
};

/// Properties in insertion order, with a hash index once there are many.
pub const PropMap = struct {
    list: std.ArrayList(Prop) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,
    dead: u32 = 0,
    /// The last lookups by where the key text is (names in the syntax
    /// tree stay put): checked against the key found, so never stale.
    recent: [4]struct { at: u32 = 0, i: u32 = 0 } = @splat(.{}),

    const indexed = 8;

    pub fn find(m: *PropMap, key: []const u8) ?*Prop {
        if (m.list.items.len > indexed) {
            const at: u32 = @truncate(@intFromPtr(key.ptr));
            const r = &m.recent[(at ^ (at >> 5)) & 3];
            if (r.at == at and r.i < m.list.items.len) {
                const p = &m.list.items[r.i];
                if (!p.attrs.deleted and std.mem.eql(u8, p.key, key)) return p;
            }
            const i = m.index.get(key) orelse return null;
            r.* = .{ .at = at, .i = i };
            return &m.list.items[i];
        }
        for (m.list.items) |*p| if (!p.attrs.deleted and std.mem.eql(u8, p.key, key)) return p;
        return null;
    }

    pub fn add(m: *PropMap, a: Allocator, p: Prop) !*Prop {
        try m.list.append(a, p);
        const n = m.list.items.len;
        if (n == indexed + 1) {
            for (m.list.items, 0..) |q, i| if (!q.attrs.deleted) try m.index.put(a, q.key, @intCast(i));
        } else if (n > indexed + 1) try m.index.put(a, p.key, @intCast(n - 1));
        return &m.list.items[n - 1];
    }

    /// The bytes of the keys hashed again (when the deleted ones were
    /// dropped), for the caller to count.
    pub fn remove(m: *PropMap, a: Allocator, key: []const u8) !usize {
        const p = m.find(key) orelse return 0;
        p.attrs.deleted = true;
        if (m.list.items.len > indexed) _ = m.index.remove(key);
        m.dead += 1;
        var bytes: usize = 0;
        if (m.dead > 16 and m.dead * 2 > m.list.items.len) {
            var w: usize = 0;
            for (m.list.items) |q| if (!q.attrs.deleted) {
                m.list.items[w] = q;
                w += 1;
                bytes += q.key.len;
            };
            m.list.items.len = w;
            m.dead = 0;
            m.index.clearRetainingCapacity();
            if (w > indexed) for (m.list.items, 0..) |q, i| try m.index.put(a, q.key, @intCast(i));
        }
        return bytes;
    }
};

pub const NativeFn = *const fn (it: *Interp, c: *const Call) Err!Value;

pub const Call = struct {
    this: Value,
    args: []const Value,
    callee: *Object,
    /// Set for `new`.
    new_target: ?*Object = null,

    pub fn arg(c: *const Call, i: usize) Value {
        return if (i < c.args.len) c.args[i] else .undefined;
    }
};

/// A built-in property, made with the others of its object when the
/// object is first used.
pub const Native = struct {
    name: []const u8,
    /// A method of `len` parameters ...
    f: ?NativeFn = null,
    len: u8 = 0,
    /// ... or an accessor ...
    get: ?NativeFn = null,
    set: ?NativeFn = null,
    /// ... or a value.
    value: ?*const fn (it: *Interp) Err!Value = null,
    /// ... or an accessor whose getter and setter are %ThrowTypeError%.
    thrower: bool = false,
    attrs: Attrs = Attrs.hidden,
    /// The function's name when it is not `name` (a symbol key).
    fname: ?[]const u8 = null,
};

/// The `this` of a derived class's constructor: none until super()
/// binds it.
pub const ThisCell = struct { value: Value = .undefined, init: bool = false };

/// What an arrow function takes from the code it is defined in.
pub const Lexical = struct {
    this: Value,
    cell: ?*ThisCell,
    new_target: ?*Object,
    active: ?*Object,
    home: ?*Object,
    in_fn: bool,
};

pub const Func = union(enum) {
    script: struct {
        f: *const ast.Func,
        env: *Env,
        /// The name given by where an anonymous function was defined.
        name: ?[]const u8 = null,
        /// The object a method is defined on ([[HomeObject]], for super).
        home: ?*Object = null,
        /// An arrow function's `this`, new.target and super.
        lex: ?*const Lexical = null,
    },
    native: struct {
        f: NativeFn,
        len: u8 = 0,
        name: []const u8 = "",
        ctor: bool = false,
        /// Data of the function (a bound value).
        data: Value = .undefined,
        /// State of a built-in closure (a promise's resolve functions).
        ctx: ?*anyopaque = null,
    },
    bound: struct { target: *Object, this: Value, args: []const Value },
    host: struct { obj: HRef, name: []const u8 },
};

pub const Data = union(enum) {
    none,
    /// Boolean, Number and String objects.
    prim: Value,
    date: f64,
    regexp: struct { re: *const regex.Regex, source: []const u8, flags: []const u8 },
    func: Func,
    arguments: struct { env: *Env, map: []?u32 },
    host: HRef,
    list: []const HRef,
    /// An array iterator (Array.prototype.keys, values, entries): its
    /// array, null once done.
    array_iter: struct { target: ?*Object, i: u32 = 0, kind: IterKind },
    /// A generator object.
    generator: *exec.Gen,
    /// A string iterator: its string, null once done, and the byte
    /// offset of the next code point.
    string_iter: struct { s: ?[]const u8, i: usize = 0 },
    /// A Map, Set, WeakMap or WeakSet, and an iterator over a Map or Set.
    coll: *b_collection.Coll,
    coll_iter: b_collection.IterState,
    /// A promise.
    promise: *b_promise.Promise,
    /// A proxy's target and handler, both null once revoked; whether it
    /// can be called and constructed is fixed by the target it had.
    proxy: struct { target: ?*Object, handler: ?*Object, call: bool, construct: bool },
    /// Binary data (b_buffer.zig, b_typed.zig).
    array_buffer: *b_buffer.Buffer,
    typed_array: b_buffer.TypedArray,
    data_view: b_buffer.View,
};

pub const IterKind = enum { keys, values, entries };

pub const Object = struct {
    proto: ?*Object = null,
    class: Class = .object,
    extensible: bool = true,
    /// The function's length, name and prototype are not made yet.
    fn_pending: bool = false,
    /// Some key of `props` is an array index.
    index_props: bool = false,
    length_writable: bool = true,
    /// Built-in properties not made yet.
    lazy: []const Native = &.{},
    props: PropMap = .{},
    /// Array elements (null for a hole), and the array length.
    elems: std.ArrayList(?Value) = .empty,
    length: u32 = 0,
    data: Data = .none,

    pub fn callable(o: *const Object) bool {
        return o.data == .func or (o.data == .proxy and o.data.proxy.call);
    }

    pub fn isCtor(o: *const Object) bool {
        return switch (o.data) {
            .func => |f| switch (f) {
                .script => |s| (s.f.kind == .normal or s.f.kind == .ctor) and !s.f.generator,
                .native => |n| n.ctor,
                .bound => |b| b.target.isCtor(),
                .host => false,
            },
            .proxy => |p| p.construct,
            else => false,
        };
    }
};

pub const Binding = struct {
    name: []const u8,
    value: Value = .undefined,
    mutable: bool = true,
    /// Out of its temporal dead zone.
    init: bool = true,
    /// Made by eval: delete removes it.
    deletable: bool = false,
    /// let, const or class.
    lexical: bool = false,
    /// The name of a named function expression: assignment is ignored
    /// in sloppy code.
    silent: bool = false,
    dead: bool = false,
};

pub const Env = struct {
    parent: ?*Env,
    /// An object environment (the global object, `with`).
    obj: ?*Object = null,
    with: bool = false,
    binds: std.ArrayList(Binding) = .empty,
    /// The bindings by name once there are many (a scan for each name
    /// would take time in proportion to them, a step's worth of work
    /// many times over), covering binds[0..indexed]: add keeps it, and
    /// reindex makes it again when binds is set some other way (until
    /// then, find scans).
    index: std.StringHashMapUnmanaged(u32) = .empty,
    indexed: u32 = 0,

    /// Environments with more bindings than this are indexed.
    const scan_max = 8;

    pub fn find(e: *Env, name: []const u8) ?u32 {
        const n = e.binds.items.len;
        if (n > scan_max and e.indexed == n) {
            const i = e.index.get(name) orelse return null;
            const b = &e.binds.items[i];
            // A binding deleted may have one of the same name after it.
            if (!b.dead and std.mem.eql(u8, b.name, name)) return i;
        }
        for (e.binds.items, 0..) |*b, i| {
            if (b.name.ptr == name.ptr and b.name.len == name.len and !b.dead) return @intCast(i);
        }
        for (e.binds.items, 0..) |*b, i| {
            if (!b.dead and std.mem.eql(u8, b.name, name)) return @intCast(i);
        }
        return null;
    }

    pub fn add(e: *Env, a: Allocator, b: Binding) !u32 {
        try e.binds.append(a, b);
        const n: u32 = @intCast(e.binds.items.len);
        if (n > scan_max) {
            if (e.indexed + 1 == n) {
                try e.indexOne(a, n - 1);
                e.indexed = n;
            } else try e.reindex(a);
        }
        return n - 1;
    }

    /// Index the bindings again, after binds was set other than by add.
    pub fn reindex(e: *Env, a: Allocator) !void {
        e.index.clearRetainingCapacity();
        e.indexed = 0;
        const n: u32 = @intCast(e.binds.items.len);
        if (n <= scan_max) return;
        try e.index.ensureTotalCapacity(a, n);
        for (0..n) |i| try e.indexOne(a, @intCast(i));
        e.indexed = n;
    }

    /// The first binding of a name that is not deleted is the one found.
    fn indexOne(e: *Env, a: Allocator, i: u32) !void {
        const b = &e.binds.items[i];
        const gop = try e.index.getOrPut(a, b.name);
        if (!gop.found_existing or e.binds.items[gop.value_ptr.*].dead) gop.value_ptr.* = i;
    }
};

pub const Flow = enum { normal, break_, continue_, return_ };

pub const ErrorKind = enum {
    error_,
    type_error,
    range_error,
    syntax_error,
    reference_error,
    eval_error,
    uri_error,

    pub fn name(k: ErrorKind) []const u8 {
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
};

/// The objects of the language, made when first used.
pub const Intrinsic = enum {
    object_proto,
    function_proto,
    array_proto,
    string_proto,
    number_proto,
    boolean_proto,
    date_proto,
    regexp_proto,
    error_proto,
    type_error_proto,
    range_error_proto,
    syntax_error_proto,
    reference_error_proto,
    eval_error_proto,
    uri_error_proto,
    Object,
    Function,
    Array,
    String,
    Number,
    Boolean,
    Date,
    RegExp,
    Error,
    TypeError,
    RangeError,
    SyntaxError,
    ReferenceError,
    EvalError,
    URIError,
    Math,
    JSON,
    eval,
    throw_type_error,
    console,
    util,
    app,
    list_proto,
    array_iterator_proto,
    /// %IteratorPrototype%, %GeneratorPrototype%, %GeneratorFunction.prototype%
    /// and %GeneratorFunction%.
    iterator_proto,
    generator_proto,
    generator_function_proto,
    GeneratorFunction,
    Symbol,
    symbol_proto,
    string_iterator_proto,
    // Collections and Promise
    Map,
    map_proto,
    Set,
    set_proto,
    WeakMap,
    weakmap_proto,
    WeakSet,
    weakset_proto,
    map_iterator_proto,
    set_iterator_proto,
    Promise,
    promise_proto,
    // Proxy and Reflect
    Proxy,
    Reflect,
    // Binary data
    ArrayBuffer,
    array_buffer_proto,
    DataView,
    data_view_proto,
    TypedArray,
    typed_array_proto,
    Int8Array,
    Uint8Array,
    Uint8ClampedArray,
    Int16Array,
    Uint16Array,
    Int32Array,
    Uint32Array,
    Float32Array,
    Float64Array,
    int8_array_proto,
    uint8_array_proto,
    uint8_clamped_array_proto,
    int16_array_proto,
    uint16_array_proto,
    int32_array_proto,
    uint32_array_proto,
    float32_array_proto,
    float64_array_proto,
    // Library
    parse_int,
    parse_float,
};

pub fn errorProto(k: ErrorKind) Intrinsic {
    return @fromBackingInt(@intCast(@backingInt(Intrinsic.error_proto) + @backingInt(k)));
}

pub fn errorCtor(k: ErrorKind) Intrinsic {
    return @fromBackingInt(@intCast(@backingInt(Intrinsic.Error) + @backingInt(k)));
}

const UnitCache = struct { ptr: usize = 0, len: usize = 0, units: usize = 0, ascii: bool = true, unit: usize = 0, byte: usize = 0 };

const max_proto_chain = 100_000;

pub const Interp = struct {
    a: Allocator,
    host: Host,
    budget: *sandbox.Budget,
    d: *Diag,
    global: *Object,
    /// The global object as an environment, and the top-level lexical
    /// declarations above it.
    global_obj_env: *Env,
    global_env: *Env,
    intrinsics: [std.enums.values(Intrinsic).len]?*Object = @splat(null),

    // The running code.
    this_val: Value = .undefined,
    strict: bool = false,
    /// Evaluating the parameters of a function.
    in_params: bool = false,
    /// Where `var` (and direct eval's var) declarations go.
    var_env: *Env,
    flow: Flow = .normal,
    label: ?[]const u8 = null,
    ret: Value = .undefined,

    /// The exception in flight.
    thrown: Value = .undefined,
    line: u32 = 0,
    throw_line: u32 = 0,
    wrappers: std.AutoHashMapUnmanaged(usize, *Object) = .empty,
    script_objects: std.AutoHashMapUnmanaged(usize, *Object) = .empty,
    /// The template objects of tagged templates, by site.
    templates: std.AutoHashMapUnmanaged(usize, *Object) = .empty,
    seed: u64 = 0x2545F4914F6CDD1D,
    unit_cache: UnitCache = .{},
    /// The scripts of a Context: a top-level let or const may declare
    /// again a name an earlier script declared (as consoles allow), so a
    /// script can run more than once.
    redeclare: bool = false,
    /// The generator whose body runs, and whether it is being resumed:
    /// on the way back to where it stopped (exec.zig).
    gen: ?*exec.Gen = null,
    rewinding: bool = false,
    /// The running function's `this` when it is a derived constructor's,
    /// its new.target, the function itself (for super()), its home
    /// object (for super.x), and whether code runs in a function at all.
    this_cell: ?*ThisCell = null,
    new_target: ?*Object = null,
    active: ?*Object = null,
    home: ?*Object = null,
    in_fn: bool = false,
    /// Every symbol, by number (its key); the well-known ones first.
    symbols: std.ArrayList(*Symbol) = .empty,
    /// Symbol.for's.
    registry: std.StringHashMapUnmanaged(*Symbol) = .empty,
    /// The promise jobs to run when the script is done, from `job_head`.
    jobs: std.ArrayList(b_promise.Job) = .empty,
    job_head: usize = 0,
    /// A Context's: the code eval and the Function constructor parse,
    /// with its functions (ast.Code), so that it can name them.
    code_log: ?*std.ArrayList(ast.Code) = null,

    pub fn init(a: Allocator, host: Host, budget: *sandbox.Budget, d: *Diag) Err!*Interp {
        const it = try a.create(Interp);
        const global = try a.create(Object);
        global.* = .{ .lazy = &builtins.globals };
        const genv = try a.create(Env);
        genv.* = .{ .parent = null, .obj = global };
        const lenv = try a.create(Env);
        lenv.* = .{ .parent = genv };
        it.* = .{ .a = a, .host = host, .budget = budget, .d = d, .global = global, .global_obj_env = genv, .global_env = lenv, .var_env = genv };
        inline for (comptime std.enums.values(WellKnown)) |w| _ = try it.newSymbol("Symbol." ++ @tagName(w));
        global.proto = try it.intrinsic(.object_proto);
        it.this_val = .{ .object = global };
        return it;
    }

    // Errors

    pub fn throwError(it: *Interp, kind: ErrorKind, comptime f: []const u8, args: anytype) Err {
        const msg = try std.fmt.allocPrint(it.a, f, args);
        const o = try it.makeError(kind, msg);
        return it.throwValue(.{ .object = o });
    }

    pub fn throwValue(it: *Interp, v: Value) Err {
        it.thrown = v;
        it.throw_line = it.line;
        return error.Throw;
    }

    pub fn makeError(it: *Interp, kind: ErrorKind, msg: []const u8) Err!*Object {
        const o = try it.newObject(try it.intrinsic(errorProto(kind)));
        o.class = .error_;
        _ = try o.props.add(it.a, .{ .key = "message", .value = .{ .string = msg }, .attrs = Attrs.hidden });
        return o;
    }

    /// A host failure (error.ScriptError, described in the diag) as an
    /// exception scripts can catch.
    pub fn hostError(it: *Interp, e: sandbox.Error) Err {
        if (e != error.ScriptError) return e;
        const msg = it.host.diag().message;
        const text = try ustr.fromUtf8(it.a, if (msg.len > 0) msg else "the form refused the operation");
        return it.throwError(.error_, "{s}", .{text});
    }

    pub fn checkString(it: *Interp, n: usize) Err!void {
        if (n > it.budget.limits.max_string) return it.throwError(.range_error, "string too long", .{});
    }

    pub fn step(it: *Interp, n: u64) Err!void {
        try it.budget.step(n);
    }

    // Work in proportion to a string's length (comparing, hashing,
    // converting, scanning) is counted in steps too, one for every 64
    // bytes: else one step could hide a pass over a megabyte, and a
    // script's runs of millions of steps take hours.

    /// Steps for a pass over `n` bytes.
    pub fn chargeBytes(it: *Interp, n: usize) Err!void {
        if (n >= 64) try it.budget.step(n / 64);
    }

    /// Steps for hashing or comparing a key.
    pub fn chargeKey(it: *Interp, k: Key) Err!void {
        if (k == .str) try it.chargeBytes(k.str.len);
    }

    /// Byte equality of two strings, the bytes compared counted.
    pub fn eqlStr(it: *Interp, x: []const u8, y: []const u8) Err!bool {
        if (x.len != y.len) return false;
        if (x.len < 256 or x.ptr == y.ptr) return std.mem.eql(u8, x, y);
        // A piece at a time, to count only what is compared.
        var i: usize = 0;
        while (i < x.len) {
            const j = @min(x.len, i + 4096);
            if (!std.mem.eql(u8, x[i..j], y[i..j])) {
                try it.chargeBytes(j);
                return false;
            }
            i = j;
        }
        try it.chargeBytes(x.len);
        return true;
    }

    /// Byte (code unit) order of two strings, the bytes compared counted.
    pub fn orderStr(it: *Interp, x: []const u8, y: []const u8) Err!std.math.Order {
        const n = @min(x.len, y.len);
        var i: usize = 0;
        while (n - i > 4096 and std.mem.eql(u8, x[i..][0..4096], y[i..][0..4096])) i += 4096;
        try it.chargeBytes(i + @min(n - i, 4096));
        return std.mem.order(u8, x[i..], y[i..]);
    }

    /// strictEquals, its work counted.
    pub fn strictEq(it: *Interp, x: Value, y: Value) Err!bool {
        if (x == .string and y == .string) return it.eqlStr(x.string, y.string);
        return strictEquals(x, y);
    }

    /// sameValue, its work counted.
    pub fn same(it: *Interp, x: Value, y: Value) Err!bool {
        if (x == .string and y == .string) return it.eqlStr(x.string, y.string);
        return sameValue(x, y);
    }

    /// sameValueZero, its work counted.
    pub fn sameZero(it: *Interp, x: Value, y: Value) Err!bool {
        if (x == .string and y == .string) return it.eqlStr(x.string, y.string);
        return sameValueZero(x, y);
    }

    // Objects

    pub fn intrinsic(it: *Interp, which: Intrinsic) Err!*Object {
        const i = @backingInt(which);
        if (it.intrinsics[i]) |o| return o;
        const o = try it.a.create(Object);
        o.* = .{};
        it.intrinsics[i] = o;
        try builtins.setup(it, which, o);
        return o;
    }

    pub fn newObject(it: *Interp, proto: ?*Object) Err!*Object {
        const o = try it.a.create(Object);
        o.* = .{ .proto = proto };
        return o;
    }

    pub fn newSymbol(it: *Interp, description: ?[]const u8) Err!*Symbol {
        const n: u32 = @intCast(it.symbols.items.len);
        if (n == std.math.maxInt(u32)) return error.OutOfMemory;
        const k = try it.a.alloc(u8, 5);
        k[0..5].* = symKey(n);
        const sy = try it.a.create(Symbol);
        sy.* = .{ .description = description, .key = k };
        try it.symbols.append(it.a, sy);
        return sy;
    }

    pub fn wellKnown(it: *Interp, w: WellKnown) *Symbol {
        return it.symbols.items[@backingInt(w)];
    }

    /// The symbol a key is, if it is one.
    pub fn symbolOf(it: *Interp, k: []const u8) ?*Symbol {
        if (!isSymKey(k)) return null;
        const i = std.mem.readInt(u32, k[1..5], .little);
        if (i >= it.symbols.items.len) return null;
        return it.symbols.items[i];
    }

    /// The name a function defined at `key` takes (SetFunctionName).
    pub fn keyName(it: *Interp, key: Key) Err![]const u8 {
        switch (key) {
            .idx => |i| return std.fmt.allocPrint(it.a, "{d}", .{i}),
            .str => |s| {
                const sy = it.symbolOf(s) orelse return s;
                const d = sy.description orelse return "";
                return std.mem.concat(it.a, u8, &.{ "[", d, "]" });
            },
        }
    }

    /// A key as text for messages.
    pub fn keyText(it: *Interp, key: Key, buf: *[10]u8) []const u8 {
        if (key.isSym()) {
            const sy = it.symbolOf(key.str) orelse return "Symbol()";
            return std.fmt.allocPrint(it.a, "Symbol({s})", .{sy.description orelse ""}) catch "Symbol()";
        }
        return key.text(buf);
    }

    pub fn newPlain(it: *Interp) Err!*Object {
        return it.newObject(try it.intrinsic(.object_proto));
    }

    pub fn newArray(it: *Interp, items: []const Value) Err!*Object {
        if (items.len > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
        const o = try it.newObject(try it.intrinsic(.array_proto));
        o.class = .array;
        try o.elems.ensureTotalCapacityPrecise(it.a, items.len);
        for (items) |v| o.elems.appendAssumeCapacity(v);
        o.length = @intCast(items.len);
        return o;
    }

    pub fn newNative(it: *Interp, f: NativeFn, len: u8, name: []const u8) Err!*Object {
        const o = try it.newObject(try it.intrinsic(.function_proto));
        o.class = .function;
        o.data = .{ .func = .{ .native = .{ .f = f, .len = len, .name = name } } };
        o.fn_pending = true;
        return o;
    }

    pub fn newClosure(it: *Interp, f: *const ast.Func, env: *Env, name: ?[]const u8) Err!*Object {
        const o = try it.newObject(try it.intrinsic(if (f.generator) .generator_function_proto else .function_proto));
        o.class = .function;
        o.data = .{ .func = .{ .script = .{ .f = f, .env = env, .name = name } } };
        if (f.kind == .arrow) {
            const l = try it.a.create(Lexical);
            l.* = .{ .this = it.this_val, .cell = it.this_cell, .new_target = it.new_target, .active = it.active, .home = it.home, .in_fn = it.in_fn };
            o.data.func.script.lex = l;
        }
        o.fn_pending = true;
        return o;
    }

    /// Make the built-in and function properties not made yet.
    pub fn materialize(it: *Interp, o: *Object) Err!void {
        if (o.fn_pending) {
            o.fn_pending = false;
            const f = o.data.func;
            var len: f64 = 0;
            var name: []const u8 = "";
            switch (f) {
                .script => |s| {
                    len = @floatFromInt(s.f.length);
                    name = s.name orelse s.f.name orelse "";
                    if (s.f.kind == .getter or s.f.kind == .setter)
                        name = try std.mem.concat(it.a, u8, &.{ if (s.f.kind == .getter) "get " else "set ", name });
                },
                .native => |n| {
                    len = @floatFromInt(n.len);
                    name = n.name;
                },
                .bound, .host => {},
            }
            const ro: Attrs = .{ .configurable = true };
            if (f != .bound) {
                _ = try o.props.add(it.a, .{ .key = "length", .value = Value.num(len), .attrs = ro });
                _ = try o.props.add(it.a, .{ .key = "name", .value = Value.str(name), .attrs = ro });
            }
            if (f == .script and f.script.f.generator) {
                // The prototype of its generator objects.
                const p = try it.newObject(try it.intrinsic(.generator_proto));
                _ = try o.props.add(it.a, .{ .key = "prototype", .value = .{ .object = p }, .attrs = .{ .writable = true } });
            } else if (f == .script and f.script.f.kind == .normal) {
                const p = try it.newPlain();
                _ = try p.props.add(it.a, .{ .key = "constructor", .value = .{ .object = o }, .attrs = Attrs.hidden });
                _ = try o.props.add(it.a, .{ .key = "prototype", .value = .{ .object = p }, .attrs = .{ .writable = true } });
            }
        }
        if (o.lazy.len > 0) {
            const table = o.lazy;
            o.lazy = &.{};
            for (table) |n| {
                // A property the script set first keeps its value.
                if (o.props.find(n.name) != null) continue;
                var p: Prop = .{ .key = n.name, .attrs = n.attrs };
                const fname = n.fname orelse n.name;
                if (n.f) |f| {
                    p.value = .{ .object = try it.newNative(f, n.len, fname) };
                } else if (n.thrower) {
                    p.attrs.accessor = true;
                    p.attrs.writable = false;
                    const t = try it.intrinsic(.throw_type_error);
                    p.getter = t;
                    p.setter = t;
                } else if (n.get != null or n.set != null) {
                    p.attrs.accessor = true;
                    p.attrs.writable = false;
                    if (n.get) |g| p.getter = try it.newNative(g, 0, try std.mem.concat(it.a, u8, &.{ "get ", fname }));
                    if (n.set) |s| p.setter = try it.newNative(s, 1, try std.mem.concat(it.a, u8, &.{ "set ", fname }));
                } else if (n.value) |make| {
                    p.value = try make(it);
                }
                if (num.arrayIndex(n.name) != null) o.index_props = true;
                _ = try o.props.add(it.a, p);
            }
        }
    }

    // [[GetOwnProperty]]

    pub fn getOwn(it: *Interp, o: *Object, key: Key) Err!?Own {
        // A long key is hashed or compared for each object asked.
        if (key == .str and key.str.len >= 64) try it.chargeBytes(key.str.len);
        if (o.class == .proxy) return b_proxy.getOwn(it, o, key);
        if (o.fn_pending or o.lazy.len > 0) try it.materialize(o);
        switch (o.class) {
            .array => switch (key) {
                .idx => |i| if (i < o.elems.items.len) {
                    if (o.elems.items[i]) |v| return .{ .value = v, .attrs = Attrs.all };
                },
                .str => |s| if (std.mem.eql(u8, s, "length"))
                    return .{ .value = Value.num(@floatFromInt(o.length)), .attrs = .{ .writable = o.length_writable } },
            },
            .string => if (o.data == .prim) {
                const s = o.data.prim.string;
                switch (key) {
                    .idx => |i| if (try it.unitAt(s, i)) |u| return .{ .value = Value.str(try ustr.ofUnit(it.a, u)), .attrs = .{ .enumerable = true } },
                    .str => |k| if (std.mem.eql(u8, k, "length")) return .{ .value = Value.num(@floatFromInt(try it.unitLength(s))), .attrs = .{} },
                }
            },
            .arguments => if (key == .idx) {
                const m = o.data.arguments;
                if (key.idx < m.map.len) if (m.map[key.idx]) |bi| {
                    var buf: [10]u8 = undefined;
                    if (o.props.find(key.text(&buf))) |p| {
                        p.value = m.env.binds.items[bi].value;
                        return .{ .value = p.value, .attrs = p.attrs };
                    }
                };
            },
            .host => {
                var buf: [10]u8 = undefined;
                const k = key.text(&buf);
                if (o.props.find(k)) |p| return ownOf(p);
                const got = it.host.get(it.a, o.data.host, try ustr.toUtf8(it.a, k)) catch |e| return it.hostError(e);
                if (got) |v| return .{ .value = try it.fromHost(v), .attrs = Attrs.all };
                return null;
            },
            .list => {
                const refs = o.data.list;
                switch (key) {
                    .idx => |i| if (i < refs.len) return .{ .value = .{ .object = try it.wrap(refs[i]) }, .attrs = .{ .enumerable = true } },
                    .str => |s| if (std.mem.eql(u8, s, "length")) return .{ .value = Value.num(@floatFromInt(refs.len)), .attrs = .{} },
                }
            },
            .typed_array => if (b_typed.numericIndex(key)) |n| return b_typed.ownElem(o, n),
            else => {},
        }
        if (key == .idx and !o.index_props) return null;
        var buf: [10]u8 = undefined;
        const p = o.props.find(key.text(&buf)) orelse return null;
        return ownOf(p);
    }

    fn ownOf(p: *const Prop) Own {
        return .{ .value = p.value, .getter = p.getter, .setter = p.setter, .attrs = p.attrs };
    }

    const Found = union(enum) { none, own: Own, proxy: *Object };

    /// The property along o's prototype chain, or the proxy on it whose
    /// own [[Get]], [[Set]] or [[HasProperty]] takes over.
    fn lookup(it: *Interp, o0: *Object, key: Key) Err!Found {
        var o: ?*Object = o0;
        var n: usize = 0;
        while (o) |x| : (o = x.proto) {
            if (x.class == .proxy) return .{ .proxy = x };
            if (try it.getOwn(x, key)) |p| return .{ .own = p };
            // A typed array answers for all numeric keys.
            if (x.class == .typed_array and b_typed.numericIndex(key) != null) return .none;
            n += 1;
            if (n % 64 == 0) try it.step(1);
            if (n > max_proto_chain) break;
        }
        return .none;
    }

    /// IsArray: an array, or a proxy for one.
    pub fn isArray(it: *Interp, v: Value) Err!bool {
        if (v != .object) return false;
        var o = v.object;
        while (o.class == .proxy) {
            try it.step(1);
            o = o.data.proxy.target orelse return it.throwError(.type_error, "the proxy is revoked", .{});
        }
        return o.class == .array;
    }

    /// [[GetPrototypeOf]].
    pub fn getProto(it: *Interp, o: *Object) Err!?*Object {
        if (o.class == .proxy) return b_proxy.getProto(it, o);
        return o.proto;
    }

    /// [[IsExtensible]].
    pub fn isExtensible(it: *Interp, o: *Object) Err!bool {
        if (o.class == .proxy) return b_proxy.isExtensible(it, o);
        return o.extensible;
    }

    /// [[PreventExtensions]].
    pub fn preventExtensions(it: *Interp, o: *Object) Err!bool {
        if (o.class == .proxy) return b_proxy.preventExtensions(it, o);
        o.extensible = false;
        return true;
    }

    /// [[SetPrototypeOf]] (ES2015 9.1.2): false when not extensible or
    /// it would make a cycle.
    pub fn setProto(it: *Interp, o: *Object, p: ?*Object) Err!bool {
        if (o.class == .proxy) return b_proxy.setProto(it, o, p);
        if (o.proto == p) return true;
        // %Object.prototype% keeps its (null) prototype.
        if (it.intrinsics[@backingInt(Intrinsic.object_proto)] == o) return false;
        if (!o.extensible) return false;
        var q = p;
        var n: usize = 0;
        while (q) |x| : (q = x.proto) {
            if (x == o) return false;
            // A proxy's prototype is its handler's business.
            if (x.class == .proxy) break;
            n += 1;
            if (n % 64 == 0) try it.step(1);
        }
        o.proto = p;
        return true;
    }

    pub fn hasProperty(it: *Interp, o: *Object, key: Key) Err!bool {
        return switch (try it.lookup(o, key)) {
            .none => false,
            .own => true,
            .proxy => |x| b_proxy.has(it, x, key),
        };
    }

    pub fn hasOwn(it: *Interp, o: *Object, key: Key) Err!bool {
        return (try it.getOwn(o, key)) != null;
    }

    // [[Get]]

    pub fn getWith(it: *Interp, o: *Object, key: Key, receiver: Value) Err!Value {
        // Fast path: an array element.
        if (o.class == .array and key == .idx and key.idx < o.elems.items.len) {
            if (o.elems.items[key.idx]) |v| return v;
        }
        const p = switch (try it.lookup(o, key)) {
            .none => return .undefined,
            .own => |p| p,
            .proxy => |x| return b_proxy.get(it, x, key, receiver),
        };
        if (p.attrs.accessor) {
            const g = p.getter orelse return .undefined;
            return it.call(.{ .object = g }, receiver, &.{});
        }
        return p.value;
    }

    pub fn get(it: *Interp, o: *Object, key: Key) Err!Value {
        return it.getWith(o, key, .{ .object = o });
    }

    pub fn getStr(it: *Interp, o: *Object, key: []const u8) Err!Value {
        return it.get(o, Key.of(key));
    }

    /// GetValue of `base[key]` for any base (primitives through their
    /// prototypes).
    pub fn getV(it: *Interp, base: Value, key: Key) Err!Value {
        switch (base) {
            .object => |o| return it.get(o, key),
            .string => |s| {
                switch (key) {
                    .idx => |i| if (try it.unitAt(s, i)) |u| return Value.str(try ustr.ofUnit(it.a, u)),
                    .str => |k| if (std.mem.eql(u8, k, "length")) return Value.num(@floatFromInt(try it.unitLength(s))),
                }
                return it.getWith(try it.intrinsic(.string_proto), key, base);
            },
            .number => return it.getWith(try it.intrinsic(.number_proto), key, base),
            .boolean => return it.getWith(try it.intrinsic(.boolean_proto), key, base),
            .symbol => return it.getWith(try it.intrinsic(.symbol_proto), key, base),
            .undefined, .null => {
                var buf: [10]u8 = undefined;
                return it.throwError(.type_error, "cannot read property '{s}' of {s}", .{ it.keyText(key, &buf), if (base == .null) "null" else "undefined" });
            },
        }
    }

    // [[DefineOwnProperty]]

    pub fn reject(it: *Interp, throw: bool, key: Key, comptime why: []const u8) Err!bool {
        if (!throw) return false;
        var buf: [10]u8 = undefined;
        return it.throwError(.type_error, "cannot " ++ why ++ " property '{s}'", .{it.keyText(key, &buf)});
    }

    pub fn defineOwn(it: *Interp, o: *Object, key: Key, desc: Desc, throw: bool) Err!bool {
        switch (o.class) {
            .proxy => return b_proxy.defineOwn(it, o, key, desc, throw),
            .typed_array => if (b_typed.numericIndex(key)) |n| return b_typed.defineElem(it, o, key, n, desc, throw),
            .array => {
                if (key.eqlStr("length")) return it.defineArrayLength(o, desc, throw);
                if (key == .idx) {
                    const i = key.idx;
                    if (i >= o.length and !o.length_writable) return it.reject(throw, key, "define");
                    if (!try it.defineGeneric(o, key, desc, throw)) return false;
                    if (i >= o.length) o.length = i + 1;
                    return true;
                }
            },
            .arguments => if (key == .idx) {
                const m = o.data.arguments;
                const mapped = key.idx < m.map.len and m.map[key.idx] != null;
                if (!mapped) return it.defineGeneric(o, key, desc, throw);
                const bi = m.map[key.idx].?;
                // Refresh the value first so the checks see it.
                _ = try it.getOwn(o, key);
                if (!try it.defineGeneric(o, key, desc, throw)) return false;
                if (desc.isAccessor()) {
                    m.map[key.idx] = null;
                } else {
                    if (desc.value) |v| m.env.binds.items[bi].value = v;
                    if (desc.writable == false) m.map[key.idx] = null;
                }
                return true;
            },
            else => {},
        }
        return it.defineGeneric(o, key, desc, throw);
    }

    /// ES5 8.12.9.
    pub fn defineGeneric(it: *Interp, o: *Object, key: Key, desc: Desc, throw: bool) Err!bool {
        const cur = (try it.getOwn(o, key)) orelse {
            if (!o.extensible) return it.reject(throw, key, "add");
            var p: Prop = .{ .key = undefined, .attrs = .{ .enumerable = desc.enumerable orelse false, .configurable = desc.configurable orelse false } };
            if (desc.isAccessor()) {
                p.attrs.accessor = true;
                if (desc.get) |g| p.getter = if (g == .object) g.object else null;
                if (desc.set) |s| p.setter = if (s == .object) s.object else null;
            } else {
                p.value = desc.value orelse .undefined;
                p.attrs.writable = desc.writable orelse false;
            }
            try it.storeNew(o, key, p);
            return true;
        };
        // Nothing to change.
        if (desc.value == null and desc.get == null and desc.set == null and desc.writable == null and desc.enumerable == null and desc.configurable == null) return true;
        const ca = cur.attrs;
        if (!ca.configurable) {
            if (desc.configurable == true) return it.reject(throw, key, "redefine");
            if (desc.enumerable) |e| if (e != ca.enumerable) return it.reject(throw, key, "redefine");
        }
        var next = cur;
        if (desc.isAccessor() or desc.isData()) {
            if (ca.accessor != desc.isAccessor()) {
                if (!ca.configurable) return it.reject(throw, key, "redefine");
                next = .{ .attrs = .{ .enumerable = ca.enumerable, .configurable = ca.configurable, .accessor = desc.isAccessor() } };
            } else if (!ca.accessor) {
                if (!ca.configurable and !ca.writable) {
                    if (desc.writable == true) return it.reject(throw, key, "redefine");
                    if (desc.value) |v| if (!try it.same(v, cur.value)) return it.reject(throw, key, "redefine");
                }
            } else if (!ca.configurable) {
                if (desc.set) |s| if (!sameObj(s, cur.setter)) return it.reject(throw, key, "redefine");
                if (desc.get) |g| if (!sameObj(g, cur.getter)) return it.reject(throw, key, "redefine");
            }
        }
        if (desc.value) |v| next.value = v;
        if (desc.writable) |w| next.attrs.writable = w;
        if (desc.get) |g| next.getter = if (g == .object) g.object else null;
        if (desc.set) |s| next.setter = if (s == .object) s.object else null;
        if (desc.enumerable) |e| next.attrs.enumerable = e;
        if (desc.configurable) |c| next.attrs.configurable = c;
        if (next.attrs.accessor) next.attrs.writable = false;
        try it.storeExisting(o, key, next);
        return true;
    }

    fn sameObj(v: Value, o: ?*Object) bool {
        return if (v == .object) o == v.object else o == null;
    }

    /// Store a new own property.
    fn storeNew(it: *Interp, o: *Object, key: Key, p0: Prop) Err!void {
        var p = p0;
        if (o.class == .array and key == .idx and !p.attrs.accessor and p.attrs.writable and p.attrs.enumerable and p.attrs.configurable) {
            const i = key.idx;
            if (i < o.elems.items.len) {
                o.elems.items[i] = p.value;
                return;
            }
            // Dense up to the cap; past it, and far past the end, an
            // element is a property of its own (a sparse array).
            if ((i <= o.elems.items.len + 64 or i <= o.elems.items.len * 2) and i < it.budget.limits.max_array) {
                try it.step(i + 1 - o.elems.items.len);
                try o.elems.appendNTimes(it.a, null, i - o.elems.items.len);
                try o.elems.append(it.a, p.value);
                return;
            }
        }
        p.key = switch (key) {
            .str => |s| s,
            .idx => |i| blk: {
                if (o.props.list.items.len >= it.budget.limits.max_array) return it.throwError(.range_error, "too many elements", .{});
                o.index_props = true;
                break :blk try std.fmt.allocPrint(it.a, "{d}", .{i});
            },
        };
        _ = try o.props.add(it.a, p);
    }

    /// Store a changed own property.
    fn storeExisting(it: *Interp, o: *Object, key: Key, p: Own) Err!void {
        const default = !p.attrs.accessor and p.attrs.writable and p.attrs.enumerable and p.attrs.configurable;
        switch (o.class) {
            .array => if (key == .idx and key.idx < o.elems.items.len and o.elems.items[key.idx] != null) {
                if (default) {
                    o.elems.items[key.idx] = p.value;
                    return;
                }
                o.elems.items[key.idx] = null;
                return it.storeNew(o, key, .{ .key = undefined, .value = p.value, .getter = p.getter, .setter = p.setter, .attrs = p.attrs });
            },
            .string => if (o.data == .prim) {
                // Index and length properties never change (the checks
                // allowed only what they already are).
                if (key == .idx and key.idx < try it.unitLength(o.data.prim.string)) return;
                if (key.eqlStr("length")) return;
            },
            .host => {
                var buf: [10]u8 = undefined;
                if (o.props.find(key.text(&buf)) == null) {
                    return it.storeNew(o, key, .{ .key = undefined, .value = p.value, .getter = p.getter, .setter = p.setter, .attrs = p.attrs });
                }
            },
            .list => return,
            else => {},
        }
        var buf: [10]u8 = undefined;
        const q = o.props.find(key.text(&buf)) orelse return;
        q.value = p.value;
        q.getter = p.getter;
        q.setter = p.setter;
        q.attrs = p.attrs;
    }

    /// ES5 15.4.5.1 for "length".
    fn defineArrayLength(it: *Interp, o: *Object, desc: Desc, throw: bool) Err!bool {
        const key: Key = .{ .str = "length" };
        const v = desc.value orelse {
            if (desc.isAccessor() or desc.configurable == true or desc.enumerable == true) return it.reject(throw, key, "redefine");
            if (desc.writable == true and !o.length_writable) return it.reject(throw, key, "redefine");
            if (desc.writable == false) o.length_writable = false;
            return true;
        };
        const new_len = try it.toUint32(v);
        if (@as(f64, @floatFromInt(new_len)) != try it.toNumber(v)) return it.throwError(.range_error, "invalid array length", .{});
        if (desc.isAccessor() or desc.configurable == true or desc.enumerable == true) return it.reject(throw, key, "redefine");
        if (!o.length_writable) {
            if (desc.writable == true) return it.reject(throw, key, "redefine");
            if (new_len != o.length) return it.reject(throw, key, "redefine");
            return true;
        }
        const ok = try it.setArrayLength(o, new_len);
        if (desc.writable == false) o.length_writable = false;
        if (!ok) return it.reject(throw, key, "shorten the array past a non-configurable");
        return true;
    }

    /// Set an array's length, deleting the elements past it; false when a
    /// non-configurable element stopped it.
    pub fn setArrayLength(it: *Interp, o: *Object, new_len: u32) Err!bool {
        if (new_len >= o.length) {
            o.length = new_len;
            return true;
        }
        if (o.elems.items.len > new_len) o.elems.items.len = new_len;
        if (o.index_props) {
            // Sparse elements past the new length, from the last.
            try it.step(o.props.list.items.len / 16 + 1);
            var idx: std.ArrayList(u32) = .empty;
            for (o.props.list.items) |p| if (!p.attrs.deleted) if (num.arrayIndex(p.key)) |i| if (i >= new_len) try idx.append(it.a, i);
            std.mem.sort(u32, idx.items, {}, std.sort.desc(u32));
            for (idx.items) |i| {
                var buf: [10]u8 = undefined;
                const k = (Key{ .idx = i }).text(&buf);
                const p = o.props.find(k).?;
                if (!p.attrs.configurable) {
                    o.length = i + 1;
                    return false;
                }
                try it.chargeBytes(try o.props.remove(it.a, k));
            }
        }
        o.length = new_len;
        return true;
    }

    // [[Put]]

    /// ES5 8.12.5 with `receiver` the object written to.
    pub fn put(it: *Interp, o: *Object, key: Key, v: Value, throw: bool) Err!void {
        // Fast paths: a writable array element or own data property.
        if (o.class == .array and key == .idx and key.idx < o.elems.items.len and o.elems.items[key.idx] != null) {
            o.elems.items[key.idx] = v;
            return;
        }
        if (o.class == .typed_array) if (b_typed.numericIndex(key)) |n| return b_typed.setElem(it, o, n, v);
        switch (o.class) {
            .object, .function, .error_, .date, .regexp, .math, .json, .boolean, .number => if (!o.fn_pending and o.lazy.len == 0) {
                var buf: [10]u8 = undefined;
                if (o.props.find(key.text(&buf))) |p| if (!p.attrs.accessor and p.attrs.writable) {
                    p.value = v;
                    return;
                };
            },
            else => {},
        }
        if (o.class == .proxy) {
            if (!try b_proxy.set(it, o, key, v, .{ .object = o })) _ = try it.reject(throw, key, "set");
            return;
        }
        if (o.class == .host) {
            var buf: [10]u8 = undefined;
            const k = key.text(&buf);
            if (o.props.find(k) == null) {
                const hv = try it.toHost(v);
                if (it.host.set(it.a, o.data.host, try ustr.toUtf8(it.a, k), hv) catch |e| return it.hostError(e)) return;
            }
        }
        if (try it.getOwn(o, key)) |own| {
            if (own.attrs.accessor) {
                const s = own.setter orelse {
                    _ = try it.reject(throw, key, "set getter-only");
                    return;
                };
                _ = try it.call(.{ .object = s }, .{ .object = o }, &.{v});
                return;
            }
            if (!own.attrs.writable) {
                _ = try it.reject(throw, key, "assign to read-only");
                return;
            }
            _ = try it.defineOwn(o, key, .{ .value = v }, throw);
            return;
        }
        if (o.proto) |p| if (switch (try it.lookup(p, key)) {
            .none => null,
            .own => |x| x,
            .proxy => |x| {
                if (!try b_proxy.set(it, x, key, v, .{ .object = o })) _ = try it.reject(throw, key, "set");
                return;
            },
        }) |inh| {
            if (inh.attrs.accessor) {
                const s = inh.setter orelse {
                    _ = try it.reject(throw, key, "set getter-only");
                    return;
                };
                _ = try it.call(.{ .object = s }, .{ .object = o }, &.{v});
                return;
            }
            if (!inh.attrs.writable) {
                _ = try it.reject(throw, key, "assign to read-only");
                return;
            }
        } else if (b_typed.stopsSet(p, key)) return;
        if (!o.extensible) {
            _ = try it.reject(throw, key, "add");
            return;
        }
        _ = try it.defineOwn(o, key, Desc.data(v, Attrs.all), throw);
    }

    /// [[Set]](key, v, receiver) (ES2015 9.1.9): false when refused.
    pub fn setWith(it: *Interp, o: *Object, key: Key, v: Value, receiver: Value) Err!bool {
        var cur = o;
        var n: usize = 0;
        const own: Own = while (true) {
            if (cur.class == .proxy) return b_proxy.set(it, cur, key, v, receiver);
            // A typed array's elements (ES2022 10.4.5.5): its own when it
            // is the receiver, nothing when the index is out of range.
            if (cur.class == .typed_array) if (b_typed.numericIndex(key)) |i| {
                if (receiver == .object and receiver.object == cur) {
                    try b_typed.setElem(it, cur, i, v);
                    return true;
                }
                if (!b_typed.validIndex(cur, i)) return true;
            };
            if (try it.getOwn(cur, key)) |p| break p;
            cur = (try it.getProto(cur)) orelse break .{ .attrs = Attrs.all };
            n += 1;
            if (n % 64 == 0) try it.step(1);
        };
        if (own.attrs.accessor) {
            const setter = own.setter orelse return false;
            _ = try it.call(.{ .object = setter }, receiver, &.{v});
            return true;
        }
        if (!own.attrs.writable) return false;
        if (receiver != .object) return false;
        const r = receiver.object;
        if (try it.getOwn(r, key)) |ex| {
            if (ex.attrs.accessor or !ex.attrs.writable) return false;
            return it.defineOwn(r, key, .{ .value = v }, false);
        }
        return it.defineOwn(r, key, Desc.data(v, Attrs.all), false);
    }

    /// PutValue on any base: primitives (ES5 8.7.2).
    pub fn putV(it: *Interp, base: Value, key: Key, v: Value, throw: bool) Err!void {
        switch (base) {
            .object => |o| return it.put(o, key, v, throw),
            .undefined, .null => {
                var buf: [10]u8 = undefined;
                return it.throwError(.type_error, "cannot set property '{s}' of {s}", .{ it.keyText(key, &buf), if (base == .null) "null" else "undefined" });
            },
            else => {
                const o = try it.toObject(base);
                if (try it.getOwn(o, key)) |own| {
                    if (!own.attrs.accessor) {
                        _ = try it.reject(throw, key, "assign to read-only");
                        return;
                    }
                }
                switch (try it.lookup(o, key)) {
                    .none => {},
                    .own => |p| if (p.attrs.accessor) {
                        if (p.setter) |s| {
                            _ = try it.call(.{ .object = s }, base, &.{v});
                            return;
                        }
                    },
                    .proxy => |x| {
                        if (!try b_proxy.set(it, x, key, v, base)) _ = try it.reject(throw, key, "set");
                        return;
                    },
                }
                _ = try it.reject(throw, key, "create");
            },
        }
    }

    // [[Delete]]

    pub fn delete(it: *Interp, o: *Object, key: Key, throw: bool) Err!bool {
        if (o.class == .proxy) return b_proxy.delete(it, o, key, throw);
        if (o.class == .typed_array) if (b_typed.numericIndex(key)) |n| {
            if (!b_typed.validIndex(o, n)) return true;
            return it.reject(throw, key, "delete");
        };
        const own = (try it.getOwn(o, key)) orelse return true;
        if (!own.attrs.configurable) return it.reject(throw, key, "delete");
        switch (o.class) {
            .array => if (key == .idx and key.idx < o.elems.items.len and o.elems.items[key.idx] != null) {
                o.elems.items[key.idx] = null;
                return true;
            },
            .arguments => if (key == .idx) {
                const m = o.data.arguments;
                if (key.idx < m.map.len) m.map[key.idx] = null;
            },
            .host => {},
            else => {},
        }
        var buf: [10]u8 = undefined;
        try it.chargeBytes(try o.props.remove(it.a, key.text(&buf)));
        return true;
    }

    // Own keys, in order: indices ascending, then the other keys as
    // they were added.

    pub fn ownKeys(it: *Interp, o: *Object, only_enumerable: bool) Err![]Key {
        return it.ownKeysOf(o, only_enumerable, false);
    }

    /// [[OwnPropertyKeys]]: indices, strings, then symbols.
    pub fn ownPropertyKeys(it: *Interp, o: *Object) Err![]Key {
        return it.ownKeysOf(o, false, true);
    }

    fn ownKeysOf(it: *Interp, o: *Object, only_enumerable: bool, symbols: bool) Err![]Key {
        if (o.class == .proxy) return b_proxy.ownKeys(it, o, only_enumerable, symbols);
        if (o.fn_pending or o.lazy.len > 0) try it.materialize(o);
        var idx: std.ArrayList(u32) = .empty;
        var strs: std.ArrayList(Key) = .empty;
        switch (o.class) {
            .array => {
                try it.step(o.elems.items.len / 16 + 1);
                for (o.elems.items, 0..) |e, i| if (e != null) try idx.append(it.a, @intCast(i));
                if (!only_enumerable) try strs.append(it.a, .{ .str = "length" });
            },
            .string => if (o.data == .prim) {
                const n = try it.unitLength(o.data.prim.string);
                try it.step(n / 16 + 1);
                for (0..n) |i| try idx.append(it.a, @intCast(i));
                if (!only_enumerable) try strs.append(it.a, .{ .str = "length" });
            },
            .list => {
                for (0..o.data.list.len) |i| try idx.append(it.a, @intCast(i));
                if (!only_enumerable) try strs.append(it.a, .{ .str = "length" });
            },
            .typed_array => {
                const n = b_typed.lengthOf(o);
                try it.step(n / 16 + 1);
                for (0..n) |i| try idx.append(it.a, @intCast(i));
            },
            else => {},
        }
        const dense_end = idx.items.len;
        var syms: usize = 0;
        for (o.props.list.items) |p| {
            if (p.attrs.deleted) continue;
            if (only_enumerable and !p.attrs.enumerable) continue;
            if (isSymKey(p.key)) {
                syms += 1;
                continue;
            }
            if (num.arrayIndex(p.key)) |i| {
                try idx.append(it.a, i);
            } else try strs.append(it.a, .{ .str = p.key });
        }
        if (symbols and syms > 0) for (o.props.list.items) |p| {
            if (!p.attrs.deleted and isSymKey(p.key)) try strs.append(it.a, .{ .str = p.key });
        };
        if (idx.items.len > dense_end) std.mem.sort(u32, idx.items, {}, std.sort.asc(u32));
        const out = try it.a.alloc(Key, idx.items.len + strs.items.len);
        for (idx.items, 0..) |i, k| out[k] = .{ .idx = i };
        @memcpy(out[idx.items.len..], strs.items);
        return out;
    }

    // Conversions

    pub fn toBoolean(v: Value) bool {
        return switch (v) {
            .undefined, .null => false,
            .boolean => |b| b,
            .number => |x| !(x == 0 or std.math.isNan(x)),
            .string => |s| s.len > 0,
            .symbol, .object => true,
        };
    }

    pub const Hint = enum { default, number, string };

    pub fn toPrimitive(it: *Interp, v: Value, hint: Hint) Err!Value {
        const o = switch (v) {
            .object => |o| o,
            else => return v,
        };
        if (o.class == .host) {
            const name = (it.host.get(it.a, o.data.host, "className") catch null) orelse HValue{ .string = "XFAObject" };
            const cls = switch (name) {
                .string => |s| s,
                else => "XFAObject",
            };
            return .{ .string = try std.fmt.allocPrint(it.a, "[object {s}]", .{try ustr.fromUtf8(it.a, cls)}) };
        }
        if (o.class == .list) return .{ .string = "[object XFAObject]" };
        // ES2015 7.1.1: an @@toPrimitive method first.
        const exotic = try it.get(o, Key.sym(.toPrimitive));
        if (exotic != .undefined and exotic != .null) {
            if (!exotic.isCallable()) return it.throwError(.type_error, "Symbol.toPrimitive is not a function", .{});
            const hs: []const u8 = switch (hint) {
                .default => "default",
                .number => "number",
                .string => "string",
            };
            const r = try it.call(exotic, v, &.{Value.str(hs)});
            if (r == .object) return it.throwError(.type_error, "cannot convert object to primitive value", .{});
            return r;
        }
        return it.ordinaryToPrimitive(o, if (hint == .string) .string else .number);
    }

    pub fn ordinaryToPrimitive(it: *Interp, o: *Object, h: Hint) Err!Value {
        const v: Value = .{ .object = o };
        const order = if (h == .string) [2][]const u8{ "toString", "valueOf" } else [2][]const u8{ "valueOf", "toString" };
        for (order) |name| {
            const f = try it.get(o, .{ .str = name });
            if (f.isCallable()) {
                const r = try it.call(f, v, &.{});
                if (r != .object) return r;
            }
        }
        return it.throwError(.type_error, "cannot convert object to primitive value", .{});
    }

    pub fn toNumber(it: *Interp, v: Value) Err!f64 {
        return switch (v) {
            .undefined => std.math.nan(f64),
            .null => 0,
            .boolean => |b| if (b) 1 else 0,
            .number => |x| x,
            .string => |s| blk: {
                try it.chargeBytes(s.len);
                break :blk num.stringToNumber(s);
            },
            .symbol => it.throwError(.type_error, "cannot convert a Symbol value to a number", .{}),
            .object => it.toNumber(try it.toPrimitive(v, .number)),
        };
    }

    pub fn toInteger(it: *Interp, v: Value) Err!f64 {
        return num.toInteger(try it.toNumber(v));
    }

    /// ToLength (ES2015 7.1.15).
    pub fn toLength(it: *Interp, v: Value) Err!f64 {
        const n = try it.toInteger(v);
        if (n <= 0) return 0;
        return @min(n, 9007199254740991.0);
    }

    /// GetPrototypeFromConstructor: the "prototype" of the constructor
    /// `new` was applied to, else the intrinsic one.
    pub fn protoFromCtor(it: *Interp, new_target: *Object, default: Intrinsic) Err!*Object {
        const p = try it.get(new_target, .{ .str = "prototype" });
        if (p == .object) return p.object;
        // GetFunctionRealm: through proxies, which must not be revoked.
        var o = new_target;
        while (o.class == .proxy) {
            try it.step(1);
            o = o.data.proxy.target orelse return it.throwError(.type_error, "the proxy is revoked", .{});
        }
        return it.intrinsic(default);
    }

    pub fn toInt32(it: *Interp, v: Value) Err!i32 {
        if (v == .number) return num.int32(v.number);
        return num.int32(try it.toNumber(v));
    }

    pub fn toUint32(it: *Interp, v: Value) Err!u32 {
        if (v == .number) return num.uint32(v.number);
        return num.uint32(try it.toNumber(v));
    }

    pub fn toString(it: *Interp, v: Value) Err![]const u8 {
        return switch (v) {
            .undefined => "undefined",
            .null => "null",
            .boolean => |b| if (b) "true" else "false",
            .number => |x| try num.toString(it.a, x),
            .string => |s| s,
            .symbol => it.throwError(.type_error, "cannot convert a Symbol value to a string", .{}),
            .object => it.toString(try it.toPrimitive(v, .string)),
        };
    }

    pub fn toObject(it: *Interp, v: Value) Err!*Object {
        switch (v) {
            .object => |o| return o,
            .undefined, .null => return it.throwError(.type_error, "cannot convert {s} to object", .{if (v == .null) "null" else "undefined"}),
            .boolean => {
                const o = try it.newObject(try it.intrinsic(.boolean_proto));
                o.class = .boolean;
                o.data = .{ .prim = v };
                return o;
            },
            .number => {
                const o = try it.newObject(try it.intrinsic(.number_proto));
                o.class = .number;
                o.data = .{ .prim = v };
                return o;
            },
            .string => {
                const o = try it.newObject(try it.intrinsic(.string_proto));
                o.class = .string;
                o.data = .{ .prim = v };
                return o;
            },
            .symbol => {
                const o = try it.newObject(try it.intrinsic(.symbol_proto));
                o.class = .symbol;
                o.data = .{ .prim = v };
                return o;
            },
        }
    }

    pub fn toKey(it: *Interp, v: Value) Err!Key {
        switch (v) {
            .number => |x| {
                if (x >= 0 and x < 4294967295.0 and @trunc(x) == x) return .{ .idx = @intFromFloat(x) };
                return Key.of(try num.toString(it.a, x));
            },
            .string => |s| {
                // Hashed and compared wherever it is looked up.
                try it.chargeBytes(s.len);
                return Key.of(s);
            },
            .symbol => |sy| return .{ .str = sy.key },
            else => {
                const p = try it.toPrimitive(v, .string);
                if (p == .symbol) return .{ .str = p.symbol.key };
                return Key.of(try it.toString(p));
            },
        }
    }

    pub fn keyValue(it: *Interp, k: Key) Err!Value {
        return switch (k) {
            .str => |s| if (it.symbolOf(s)) |sy| .{ .symbol = sy } else Value.str(s),
            .idx => |i| Value.str(try std.fmt.allocPrint(it.a, "{d}", .{i})),
        };
    }

    pub fn typeOf(v: Value) []const u8 {
        return switch (v) {
            .undefined => "undefined",
            .null => "object",
            .boolean => "boolean",
            .number => "number",
            .string => "string",
            .symbol => "symbol",
            .object => |o| if (o.callable()) "function" else "object",
        };
    }

    // Strings by code unit

    /// Facts about the last string indexed, so loops over a string stay
    /// linear.
    fn unitInfo(it: *Interp, s: []const u8) Err!*UnitCache {
        const c = &it.unit_cache;
        if (c.ptr != @intFromPtr(s.ptr) or c.len != s.len) {
            // Counted before it is kept: counting the units reads it all.
            try it.step(s.len / 64);
            c.* = .{ .ptr = @intFromPtr(s.ptr), .len = s.len };
            var units: usize = 0;
            for (s) |b| {
                if (b & 0xC0 != 0x80) units += 1;
            }
            c.units = units;
            c.ascii = units == s.len;
        }
        return c;
    }

    pub fn unitLength(it: *Interp, s: []const u8) Err!usize {
        if (s.len < 16) return if (ustr.isAscii(s)) s.len else ustr.length(s);
        return (try it.unitInfo(s)).units;
    }

    /// The code unit at index `i`, null past the end.
    pub fn unitAt(it: *Interp, s: []const u8, i: usize) Err!?u16 {
        if (i >= s.len) return null;
        const off = (try it.unitOffset(s, i)) orelse return null;
        return ustr.unitAt(s, off)[0];
    }

    /// The byte offset of unit `i` (null past the end).
    pub fn unitOffset(it: *Interp, s: []const u8, i: usize) Err!?usize {
        if (s.len < 16 and ustr.isAscii(s)) return if (i < s.len) i else null;
        const c = try it.unitInfo(s);
        if (c.ascii) return if (i < s.len) i else null;
        if (i >= c.units) return null;
        var unit: usize = 0;
        var byte: usize = 0;
        if (i >= c.unit) {
            unit = c.unit;
            byte = c.byte;
        }
        try it.step((i - unit) / 64 + 1);
        while (unit < i and byte < s.len) {
            _, const n = ustr.unitAt(s, byte);
            byte += n;
            unit += 1;
        }
        c.unit = unit;
        c.byte = byte;
        return byte;
    }

    /// Units `from..to` of `s`.
    pub fn unitSlice(it: *Interp, s: []const u8, from: usize, to: usize) Err![]const u8 {
        if (from >= to) return "";
        const i = (try it.unitOffset(s, from)) orelse return "";
        const j = (try it.unitOffset(s, to)) orelse s.len;
        return s[i..j];
    }

    pub fn concat(it: *Interp, x: []const u8, y: []const u8) Err![]const u8 {
        if (x.len == 0) return y;
        if (y.len == 0) return x;
        try it.checkString(x.len + y.len);
        return std.mem.concat(it.a, u8, &.{ x, y });
    }

    // Calls

    pub fn call(it: *Interp, fv: Value, this: Value, args: []const Value) Err!Value {
        if (fv != .object or !fv.object.callable()) return it.throwError(.type_error, "not a function", .{});
        return it.callObj(fv.object, this, args, null);
    }

    pub fn construct(it: *Interp, f: *Object, args: []const Value) Err!Value {
        return it.constructWith(f, args, f);
    }

    /// [[Construct]](args, newTarget).
    pub fn constructWith(it: *Interp, f: *Object, args: []const Value, new_target: *Object) Err!Value {
        if (!f.isCtor()) return it.throwError(.type_error, "not a constructor", .{});
        return it.callObj(f, .undefined, args, new_target);
    }

    fn callObj(it: *Interp, fo: *Object, this: Value, args: []const Value, new_target: ?*Object) Err!Value {
        try it.budget.step(1);
        try it.budget.checkStack();
        try it.budget.enterCall();
        defer it.budget.leaveCall();
        const line = it.line;
        defer it.line = line;
        if (fo.data == .proxy) {
            if (new_target) |nt| return b_proxy.construct(it, fo, args, nt);
            return b_proxy.call(it, fo, this, args);
        }
        switch (fo.data.func) {
            .native => |n| {
                var c: Call = .{ .this = this, .args = args, .callee = fo, .new_target = new_target };
                return n.f(it, &c);
            },
            .bound => |b| {
                const all = try std.mem.concat(it.a, Value, &.{ b.args, args });
                if (new_target) |nt| return it.constructWith(b.target, all, if (nt == fo) b.target else nt);
                return it.callObj(b.target, b.this, all, null);
            },
            .host => |m| {
                const hargs = try it.a.alloc(HValue, args.len);
                for (args, 0..) |x, i| hargs[i] = try it.toHost(x);
                const r = it.host.call(it.a, m.obj, m.name, hargs) catch |e| return it.hostError(e);
                const v = r orelse return it.throwError(.type_error, "{s} is not a function", .{m.name});
                return it.fromHost(v);
            },
            .script => |s| {
                if (new_target) |nt| {
                    if (s.f.derived) {
                        if (s.f.implicit) {
                            // constructor(...args) { super(...args); }
                            const parent = try it.getProto(fo);
                            if (parent == null or !parent.?.isCtor()) return it.throwError(.type_error, "the parent class is not a constructor", .{});
                            return it.constructWith(parent.?, args, nt);
                        }
                        const cell = try it.a.create(ThisCell);
                        cell.* = .{};
                        const r = try exec.callScriptIn(it, fo, s.f, s.env, .undefined, args, .{ .new_target = nt, .cell = cell });
                        if (r == .object) return r;
                        if (r != .undefined) return it.throwError(.type_error, "a derived constructor returned neither an object nor undefined", .{});
                        if (!cell.init) return it.throwError(.reference_error, "a derived constructor must call super() before it returns", .{});
                        return cell.value;
                    }
                    const proto = try it.protoFromCtor(nt, .object_proto);
                    const obj = try it.newObject(proto);
                    const r = try exec.callScriptIn(it, fo, s.f, s.env, .{ .object = obj }, args, .{ .new_target = nt });
                    return if (r == .object) r else .{ .object = obj };
                }
                if (s.f.kind == .ctor) return it.throwError(.type_error, "a class constructor cannot be called without new", .{});
                return exec.callScript(it, fo, s.f, s.env, this, args);
            },
        }
    }

    /// InstanceofOperator (ES2015 12.9.4): @@hasInstance first.
    pub fn instanceOf(it: *Interp, v: Value, f: Value) Err!bool {
        if (f != .object) return it.throwError(.type_error, "right-hand side of instanceof is not an object", .{});
        const h = try it.get(f.object, Key.sym(.hasInstance));
        if (h != .undefined and h != .null) {
            if (!h.isCallable()) return it.throwError(.type_error, "Symbol.hasInstance is not a function", .{});
            return toBoolean(try it.call(h, f, &.{v}));
        }
        if (!f.object.callable()) return it.throwError(.type_error, "right-hand side of instanceof is not callable", .{});
        return it.ordinaryHasInstance(f, v);
    }

    pub fn ordinaryHasInstance(it: *Interp, f: Value, v: Value) Err!bool {
        if (!f.isCallable()) return false;
        const fo = f.object;
        if (fo.data == .func and fo.data.func == .bound) return it.instanceOf(v, .{ .object = fo.data.func.bound.target });
        if (v != .object) return false;
        const pv = try it.get(fo, .{ .str = "prototype" });
        if (pv != .object) return it.throwError(.type_error, "function has non-object prototype in instanceof check", .{});
        var o = try it.getProto(v.object);
        var n: usize = 0;
        while (o) |x| : (o = try it.getProto(x)) {
            if (x == pv.object) return true;
            n += 1;
            if (n > max_proto_chain) break;
            if (n % 64 == 0) try it.step(1);
        }
        return false;
    }

    // Arrays and array-likes

    pub fn lengthOf(it: *Interp, o: *Object) Err!u32 {
        if (o.class == .array) return o.length;
        return it.toUint32(try it.get(o, .{ .str = "length" }));
    }

    /// The elements of an array-like (for apply and spread).
    pub fn listOf(it: *Interp, v: Value) Err![]Value {
        if (v == .undefined or v == .null) return &.{};
        if (v != .object) return it.throwError(.type_error, "argument list is not an object", .{});
        const o = v.object;
        const n = try it.lengthOf(o);
        if (n > it.budget.limits.max_array) return it.throwError(.range_error, "too many arguments", .{});
        const out = try it.a.alloc(Value, n);
        try it.step(n / 8 + 1);
        for (out, 0..) |*x, i| x.* = try it.get(o, .{ .idx = @intCast(i) });
        return out;
    }

    // Property descriptors as objects

    pub fn fromDesc(it: *Interp, p: Own) Err!Value {
        const o = try it.newPlain();
        if (p.attrs.accessor) {
            try it.addData(o, "get", if (p.getter) |g| Value.obj(g) else .undefined);
            try it.addData(o, "set", if (p.setter) |s| Value.obj(s) else .undefined);
        } else {
            try it.addData(o, "value", p.value);
            try it.addData(o, "writable", Value.bool_(p.attrs.writable));
        }
        try it.addData(o, "enumerable", Value.bool_(p.attrs.enumerable));
        try it.addData(o, "configurable", Value.bool_(p.attrs.configurable));
        return .{ .object = o };
    }

    /// Add an enumerable data property to a fresh object.
    pub fn addData(it: *Interp, o: *Object, key: []const u8, v: Value) Err!void {
        _ = try it.defineOwn(o, Key.of(key), Desc.data(v, Attrs.all), false);
    }

    pub fn toDesc(it: *Interp, v: Value) Err!Desc {
        if (v != .object) return it.throwError(.type_error, "property description must be an object", .{});
        const o = v.object;
        var d: Desc = .{};
        if (try it.hasProperty(o, .{ .str = "enumerable" })) d.enumerable = toBoolean(try it.get(o, .{ .str = "enumerable" }));
        if (try it.hasProperty(o, .{ .str = "configurable" })) d.configurable = toBoolean(try it.get(o, .{ .str = "configurable" }));
        if (try it.hasProperty(o, .{ .str = "value" })) d.value = try it.get(o, .{ .str = "value" });
        if (try it.hasProperty(o, .{ .str = "writable" })) d.writable = toBoolean(try it.get(o, .{ .str = "writable" }));
        if (try it.hasProperty(o, .{ .str = "get" })) {
            const g = try it.get(o, .{ .str = "get" });
            if (g != .undefined and !g.isCallable()) return it.throwError(.type_error, "getter must be a function", .{});
            d.get = g;
        }
        if (try it.hasProperty(o, .{ .str = "set" })) {
            const s = try it.get(o, .{ .str = "set" });
            if (s != .undefined and !s.isCallable()) return it.throwError(.type_error, "setter must be a function", .{});
            d.set = s;
        }
        if (d.isAccessor() and d.isData()) return it.throwError(.type_error, "a property cannot both have accessors and a value or writable", .{});
        return d;
    }

    // The host

    pub fn wrap(it: *Interp, r: HRef) Err!*Object {
        const key = @intFromPtr(r.ptr) ^ (@as(usize, r.kind) << 1);
        if (it.wrappers.get(key)) |o| if (o.data.host.eql(r)) return o;
        const o = try it.newPlain();
        o.class = .host;
        o.data = .{ .host = r };
        try it.wrappers.put(it.a, key, o);
        return o;
    }

    pub fn fromHost(it: *Interp, v: HValue) Err!Value {
        return switch (v) {
            .undefined => .undefined,
            .null => .null,
            .boolean => |b| .{ .boolean = b },
            .number => |x| .{ .number = x },
            .string => |s| blk: {
                // A pass over the text (and maybe a copy) for every value
                // a host gives.
                try it.chargeBytes(s.len);
                break :blk .{ .string = try ustr.fromUtf8(it.a, s) };
            },
            .ref => |r| .{ .object = try it.wrap(r) },
            .list => |refs| blk: {
                const o = try it.newObject(try it.intrinsic(.list_proto));
                o.class = .list;
                o.data = .{ .list = refs };
                break :blk .{ .object = o };
            },
            .method => |m| blk: {
                const o = try it.newObject(try it.intrinsic(.function_proto));
                o.class = .function;
                o.data = .{ .func = .{ .host = .{ .obj = m.obj, .name = m.name } } };
                break :blk .{ .object = o };
            },
            .script => |so| .{ .object = try exec.scriptObject(it, so.key, so.text, so.javascript) },
            .array => |items| blk: {
                try it.step(items.len / 16);
                const o = try it.newArray(&.{});
                if (items.len > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
                try o.elems.ensureTotalCapacityPrecise(it.a, items.len);
                for (items) |x| try o.elems.append(it.a, try it.fromHost(x));
                o.length = @intCast(items.len);
                break :blk .{ .object = o };
            },
            .object => |members| blk: {
                try it.step(members.len / 16);
                const o = try it.newPlain();
                for (members) |m| {
                    const key = Key.of(try ustr.fromUtf8(it.a, m.key));
                    _ = try it.defineOwn(o, key, Desc.data(try it.fromHost(m.value), Attrs.all), true);
                }
                break :blk .{ .object = o };
            },
        };
    }

    pub fn toHost(it: *Interp, v: Value) Err!HValue {
        return switch (v) {
            .undefined => .undefined,
            .null => .null,
            .boolean => |b| .{ .boolean = b },
            .number => |x| .{ .number = x },
            .string => |s| blk: {
                // A pass over the text (and maybe a copy) for every value
                // handed to the host.
                try it.chargeBytes(s.len);
                break :blk .{ .string = try ustr.toUtf8(it.a, s) };
            },
            .symbol => it.throwError(.type_error, "cannot convert a Symbol value to a string", .{}),
            .object => |o| switch (o.data) {
                .host => |r| .{ .ref = r },
                .list => |refs| .{ .list = refs },
                .func => |f| switch (f) {
                    .host => |m| .{ .method = .{ .obj = m.obj, .name = m.name } },
                    else => try it.toHost(.{ .string = try it.toString(v) }),
                },
                else => if (it.host.vt.structured and (o.class == .array or o.class == .object))
                    try it.toHostStructured(o, 0)
                else
                    try it.toHost(.{ .string = try it.toString(v) }),
            },
        };
    }

    /// An array or plain object by value, for hosts that take them
    /// (VTable.structured); nested ones down to a depth of 8 (deeper
    /// ones, and cycles, end as undefined). An object gives its own
    /// enumerable properties in order.
    fn toHostStructured(it: *Interp, o: *Object, depth: usize) Err!HValue {
        if (depth >= 8) return .undefined;
        if (o.class == .array) {
            const n = o.length;
            if (n > it.budget.limits.max_array) return it.throwError(.range_error, "array too long", .{});
            try it.step(1 + n / 16);
            const out = try it.a.alloc(HValue, n);
            for (out, 0..) |*y, i| y.* = try it.elementToHost(try it.get(o, .{ .idx = @intCast(i) }), depth + 1);
            return .{ .array = out };
        }
        const keys = try it.ownKeys(o, true);
        try it.step(1 + keys.len / 16);
        const out = try it.a.alloc(sandbox.Member, keys.len);
        for (keys, out) |k, *m| {
            var buf: [10]u8 = undefined;
            const text = switch (k) {
                .str => |t| try ustr.toUtf8(it.a, t),
                .idx => try it.a.dupe(u8, k.text(&buf)),
            };
            m.* = .{ .key = text, .value = try it.elementToHost(try it.get(o, k), depth + 1) };
        }
        return .{ .object = out };
    }

    fn elementToHost(it: *Interp, v: Value, depth: usize) Err!HValue {
        if (v == .object and (v.object.class == .array or v.object.class == .object))
            return it.toHostStructured(v.object, depth);
        return it.toHost(v);
    }
};

pub fn sameValue(x: Value, y: Value) bool {
    if (x == .number and y == .number) {
        const a = x.number;
        const b = y.number;
        if (std.math.isNan(a)) return std.math.isNan(b);
        if (a == 0 and b == 0) return std.math.signbit(a) == std.math.signbit(b);
        return a == b;
    }
    return strictEquals(x, y);
}

pub fn sameValueZero(x: Value, y: Value) bool {
    if (x == .number and y == .number and std.math.isNan(x.number)) return std.math.isNan(y.number);
    return strictEquals(x, y);
}

pub fn strictEquals(x: Value, y: Value) bool {
    return switch (x) {
        .undefined => y == .undefined,
        .null => y == .null,
        .boolean => |b| y == .boolean and y.boolean == b,
        .number => |n| y == .number and y.number == n,
        .string => |s| y == .string and std.mem.eql(u8, s, y.string),
        .symbol => |sy| y == .symbol and y.symbol == sy,
        .object => |o| y == .object and y.object == o,
    };
}
