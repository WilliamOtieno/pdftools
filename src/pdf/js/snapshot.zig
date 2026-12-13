//! A Context's state, copied out of it and put back (Context.save and
//! Context.restore in js.zig): the graph of all its scripts reach from
//! the global scope. That is the global object and the global let and
//! const, the built-in objects, and all they hold: objects and arrays
//! (holes, and the index properties of sparse ones), objects made by
//! constructors with their prototype links, functions with the scopes
//! they close over (and `arguments`), bound functions, getters and
//! setters, every property's attributes (non-writable, non-enumerable,
//! non-configurable; frozen, sealed and non-extensible objects stay so),
//! dates, regular expressions, boxed values and array iterators, with
//! shared objects and cycles as they were; and Math.random's state. And
//! what ES2015 added: symbols (as values and as property keys, with the
//! Symbol.for registry), classes (constructors, home objects for super,
//! arrow functions' this, new.target and super), Map and Set (their
//! entries in order, and iterators over them), WeakMap and WeakSet (the
//! entries whose keys are reached otherwise), promises (state, value,
//! reactions, the functions that settle them, Promise.all's elements,
//! and the jobs not run yet), proxies (revoked ones too), ArrayBuffers
//! (their bytes, detached or not), typed arrays and DataViews, string
//! and collection iterators, and generators with their suspended frames
//! (a frame names its place in the function by its node's position in
//! the syntax tree: GenNodes).
//!
//! Host objects are kept as references, which the host names for a
//! context of its own made again (Hosts); the properties scripts set on
//! them are kept too. A function is named by the code it was parsed from
//! (a script run in the context, or what eval or the Function
//! constructor parsed) and its place in it, so that another context finds
//! it again by parsing the same code (Names).
//!
//! A save is whole or nothing: past its limits, or with a state it cannot
//! copy exactly (Saved.Over.unsupported), it keeps none of the graph, and
//! says why. A restore in the context saved puts its
//! objects back in place (they keep their identity: what was not changed
//! is not touched); in another context it makes them again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sandbox = @import("../sandbox.zig");
const ast = @import("ast.zig");
const parse = @import("parse.zig");
const interp = @import("interp.zig");
const regex = @import("regex.zig");
const exec = @import("exec.zig");
const b_collection = @import("b_collection.zig");
const b_promise = @import("b_promise.zig");
const b_buffer = @import("b_buffer.zig");

const Interp = interp.Interp;
const Object = interp.Object;
const Env = interp.Env;
const Value = interp.Value;
const Prop = interp.Prop;
const Attrs = interp.Attrs;
const Binding = interp.Binding;
const Native = interp.Native;
const NativeFn = interp.NativeFn;
const Class = interp.Class;
const Intrinsic = interp.Intrinsic;
const Ref = sandbox.Ref;
const Err = interp.Err;
const Key = interp.Key;
const Symbol = interp.Symbol;
const ThisCell = interp.ThisCell;

const intrinsic_count = std.enums.values(Intrinsic).len;
const well_known_count = std.enums.values(interp.WellKnown).len;

/// Numbers the contexts (Context.serial): a save knows the context it was
/// taken in.
var context_serial: std.atomic.Value(u64) = .init(0);

pub fn nextSerial() u64 {
    return context_serial.fetchAdd(1, .monotonic) + 1;
}

/// Where the functions of a context come from: the code run in it with
/// functions (scripts, and what eval and the Function constructor parsed:
/// Interp.code_log adds those), each function by its code and its place
/// in the code (ast.Script.funcs).
pub const Names = struct {
    codes: std.ArrayList(ast.Code) = .empty,
    /// How many of `codes` are in `funcs` and `texts`.
    indexed: usize = 0,
    funcs: std.AutoHashMapUnmanaged(*const ast.Func, At) = .empty,
    /// The first code of each text.
    texts: std.StringHashMapUnmanaged(u32) = .empty,

    const At = struct { code: u32, ord: u32 };

    /// Know the functions of a script run in the context (once).
    pub fn script(n: *Names, a: Allocator, s: ast.Script) error{OutOfMemory}!void {
        if (s.funcs.len < 2 and !s.tagged) return;
        try n.index(a);
        if (n.funcs.contains(s.top)) return;
        try n.codes.append(a, .{ .kind = .script, .text = s.source, .funcs = s.funcs });
    }

    fn index(n: *Names, a: Allocator) error{OutOfMemory}!void {
        while (n.indexed < n.codes.items.len) {
            const k: u32 = @intCast(n.indexed);
            const code = n.codes.items[k];
            try n.funcs.ensureUnusedCapacity(a, @intCast(code.funcs.len));
            try n.texts.ensureUnusedCapacity(a, 1);
            for (code.funcs, 0..) |f, ord| n.funcs.putAssumeCapacity(f, .{ .code = k, .ord = @intCast(ord) });
            const gop = n.texts.getOrPutAssumeCapacity(code.text);
            if (!gop.found_existing) gop.value_ptr.* = k;
            n.indexed += 1;
        }
    }

    /// The script of `text` known (run, or parsed again by a restore):
    /// null when none.
    pub fn known(n: *Names, a: Allocator, text: []const u8) error{OutOfMemory}!?ast.Script {
        try n.index(a);
        const k = n.find(.{ .kind = .script, .text = text }) orelse return null;
        const c = n.codes.items[k];
        if (c.funcs.len == 0) return null;
        // Named with fewer than two functions: for a tagged template.
        return .{ .top = c.funcs[c.funcs.len - 1], .funcs = c.funcs, .source = c.text, .tagged = c.funcs.len < 2 };
    }

    /// The code known that is `c` (null: none).
    fn find(n: *const Names, c: SCode) ?u32 {
        const first = n.texts.get(c.text) orelse return null;
        if (n.codes.items[first].kind == c.kind and std.mem.eql(u8, n.codes.items[first].params, c.params)) return first;
        for (n.codes.items[0..n.indexed], 0..) |x, k| {
            if (x.kind == c.kind and std.mem.eql(u8, x.text, c.text) and std.mem.eql(u8, x.params, c.params)) return @intCast(k);
        }
        return null;
    }
};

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

/// A context's state, copied out of it (see the file's comment). Live
/// pointers in it are only followed in the context it was taken in.
pub const Saved = struct {
    /// The context it was taken in (Context.serial).
    serial: u64 = 0,
    complete: bool = false,
    over: ?Over = null,
    /// The global object first.
    objects: []const SObject = &.{},
    /// The global object's scope, then the scope of the global let and
    /// const, then the others.
    envs: []const SEnv = &.{},
    hosts: []const SHost = &.{},
    /// The code the functions come from.
    codes: []const SCode = &.{},
    /// The built-in objects made, in `objects`.
    intrinsics: [intrinsic_count]?u32 = @splat(null),
    /// Math.random's state.
    seed: u64 = 0,
    /// The symbols reached (the well-known ones by their number).
    symbols: []const SSymbol = &.{},
    /// Derived constructors' `this`, as their arrow functions share it.
    cells: []const SCell = &.{},
    colls: []const SColl = &.{},
    caps: []const SCap = &.{},
    reactions: []const SReaction = &.{},
    resolvings: []const SResolving = &.{},
    alls: []const SAll = &.{},
    elements: []const SElement = &.{},
    /// The promise jobs not run yet, in order.
    jobs: []const SJob = &.{},
    /// The tagged templates' strings objects kept, by their sites.
    templates: []const STemplate = &.{},

    /// What stopped a save: too many values, too many bytes, or a state
    /// it cannot copy exactly (a generator running, a built-in closure
    /// it does not know).
    pub const Over = enum { values, bytes, unsupported };
    /// Most values (objects, scopes, properties, elements and variables)
    /// and bytes (of text: strings, names, and the code of the functions
    /// kept) a save copies.
    pub const Limits = struct { values: usize = 1 << 16, bytes: usize = 4 << 20 };

    /// A copy in `a` (`tmp` for the work); the texts saved once are copied
    /// once, the host's own (Hosts.lasting) not at all.
    pub fn dupe(s: *const Saved, a: Allocator, tmp: Allocator) error{OutOfMemory}!Saved {
        var c: Copier = .{ .a = a, .tmp = tmp };
        var out = s.*;
        out.objects = try c.deep([]const SObject, s.objects);
        out.envs = try c.deep([]const SEnv, s.envs);
        out.hosts = try c.deep([]const SHost, s.hosts);
        out.symbols = try c.deep([]const SSymbol, s.symbols);
        out.cells = try c.deep([]const SCell, s.cells);
        out.colls = try c.deep([]const SColl, s.colls);
        out.caps = try c.deep([]const SCap, s.caps);
        out.reactions = try c.deep([]const SReaction, s.reactions);
        out.resolvings = try c.deep([]const SResolving, s.resolvings);
        out.alls = try c.deep([]const SAll, s.alls);
        out.elements = try c.deep([]const SElement, s.elements);
        out.jobs = try c.deep([]const SJob, s.jobs);
        out.templates = try c.deep([]const STemplate, s.templates);
        const codes = try a.alloc(SCode, s.codes.len);
        for (s.codes, codes) |x, *y| y.* = if (x.lasting) x else .{ .kind = x.kind, .text = try c.text(x.text), .params = try c.text(x.params) };
        out.codes = codes;
        return out;
    }

    /// The same state (saved from the same context): what a restore of
    /// either makes is the same.
    pub fn eql(x: *const Saved, y: *const Saved) bool {
        return deepEql(Saved, x.*, y.*);
    }
};

/// A value in a Saved.
pub const Slot = union(enum) {
    undefined,
    null,
    boolean: bool,
    number: f64,
    string: []const u8,
    /// In Saved.objects.
    object: u32,
    /// In Saved.symbols.
    symbol: u32,
    /// An array's hole.
    hole,
};

/// A property key: a symbol by its place in Saved.symbols.
pub const SKey = union(enum) { idx: u32, str: []const u8, sym: u32 };

pub const SProp = struct {
    /// Empty for a symbol's (`sym`).
    key: []const u8,
    sym: ?u32 = null,
    value: Slot = .undefined,
    getter: ?u32 = null,
    setter: ?u32 = null,
    attrs: Attrs,
};

pub const SBinding = struct {
    name: []const u8,
    value: Slot,
    mutable: bool,
    init: bool,
    deletable: bool,
    lexical: bool,
    silent: bool,
    dead: bool,
};

pub const SHost = struct { ref: Ref, key: ?[]const u8 };

pub const SCode = struct {
    kind: ast.Code.Kind,
    text: []const u8,
    params: []const u8 = "",
    /// The host's own (Hosts.lasting), not copied.
    lasting: bool = false,
};

pub const SFun = union(enum) {
    /// `code` and `ord` find `f` in another context (null: its code is
    /// not known there).
    script: struct { f: *const ast.Func, code: ?u32, ord: u32, env: u32, name: ?[]const u8, home: ?u32, lex: ?SLex },
    native: struct { f: NativeFn, len: u8, name: []const u8, ctor: bool, data: Slot, ctx: SCtx },
    bound: struct { target: u32, this: Slot, args: []const Slot },
    host: struct { obj: u32, name: []const u8 },
};

/// An arrow function's this, new.target and super (interp.Lexical).
pub const SLex = struct { this: Slot, cell: ?u32, new_target: ?u32, active: ?u32, home: ?u32, in_fn: bool };

/// The state of a built-in closure (Func.native.ctx), by the function.
pub const SCtx = union(enum) { none, resolving: u32, capability: u32, element: u32 };

pub const SSymbol = struct { live: *Symbol, index: u32, description: ?[]const u8, registered: bool };
pub const SCell = struct { live: *ThisCell, value: Slot, init: bool };
pub const SEntry = struct { key: Slot, value: Slot, live: bool };
/// A Map's or Set's entries with the places of those deleted (where its
/// iterators are counts); a WeakMap's or WeakSet's live ones only.
pub const SColl = struct { live: *b_collection.Coll, kind: b_collection.Kind, entries: []const SEntry };
pub const SPromise = struct { live: *b_promise.Promise, state: b_promise.State, result: Slot, fulfill: []const u32, reject: []const u32 };
pub const SCap = struct { live: *b_promise.Capability, promise: Slot, resolve: Slot, reject: Slot };
pub const SReaction = struct { live: *b_promise.Reaction, cap: u32, fulfill: bool, handler: Slot };
pub const SResolving = struct { live: *b_promise.Resolving, promise: u32, done: bool };
pub const SAll = struct { live: *b_promise.AllState, values: []const Slot, remaining: usize, cap: u32 };
pub const SElement = struct { live: *b_promise.AllElement, called: bool, index: usize, all: u32 };
pub const SJob = union(enum) {
    reaction: struct { r: u32, arg: Slot },
    thenable: struct { promise: u32, thenable: Slot, then: Slot },
};

/// An entry of the template registry (Interp.templates): the strings
/// object, and its site by its place (GenNodes) in function `ord` of
/// `code` (null: in code not known).
pub const STemplate = struct { object: u32, code: ?u32, ord: u32, at: u32 };

/// A generator: its function as a script function's, and its frames.
pub const SGen = struct {
    live: *exec.Gen,
    state: @FieldType(exec.Gen, "state"),
    f: *const ast.Func,
    code: ?u32,
    ord: u32,
    env: u32,
    this: Slot,
    home: ?u32,
    active: ?u32,
    frames: []const SFrame,
    mode: exec.Resume,
    sent: Slot,
    out: Slot,
    out_raw: bool,
    ret: Slot,
};

/// A suspended generator's frame (exec.Frame): `node` in the context
/// saved, `at` its place in the function's tree (GenNodes) elsewhere.
pub const SFrame = struct {
    node: *const anyopaque,
    at: u32,
    site: exec.Site,
    i: usize,
    j: usize,
    phase: u8,
    flag: bool,
    a: Slot,
    b: Slot,
    opt: ?Slot,
    env: ?u32,
    ref: SRef,
    lref: ?SLRef,
    key: SKey,
    iter: SIter,
    /// .hole for an element not given.
    vals: []const Slot,
    args: []const Slot,
    keys: []const SKey,
    flow: interp.Flow,
    label: ?[]const u8,
    line: u32,
};

pub const SRef = union(enum) {
    binding: struct { env: u32, i: u32 },
    object: struct { obj: u32, with: bool },
    unresolved,
};

pub const SLRef = union(enum) {
    ident: struct { ref: SRef, name: []const u8 },
    prop: struct { base: Slot, key: Slot },
    super_: struct { base: ?u32, kv: Slot, key: ?SKey, this: Slot },
    other: struct { node: *const ast.Expr, at: u32 },
};

pub const SIter = struct { obj: ?u32, str: []const u8, iter: ?u32, next_fn: Slot, i: usize, done: bool };

pub const SData = union(enum) {
    none,
    prim: Slot,
    date: f64,
    regexp: struct { live: *const regex.Regex, source: []const u8, flags: []const u8 },
    func: SFun,
    arguments: struct { env: u32, map: []const ?u32 },
    /// In Saved.hosts.
    host: u32,
    list: []const u32,
    array_iter: struct { target: ?u32, i: u32, kind: interp.IterKind },
    generator: SGen,
    string_iter: struct { s: ?[]const u8, i: usize },
    /// In Saved.colls.
    coll: u32,
    coll_iter: struct { coll: ?u32, i: usize, kind: interp.IterKind, set: bool },
    promise: SPromise,
    proxy: struct { target: ?u32, handler: ?u32, call: bool, construct: bool },
    array_buffer: struct { live: *b_buffer.Buffer, bytes: []const u8, detached: bool },
    typed_array: struct { buffer: u32, kind: b_buffer.Kind, offset: usize, length: usize },
    data_view: struct { buffer: u32, offset: usize, length: usize },
};

pub const SObject = struct {
    /// The object in the context saved.
    live: *Object,
    proto: ?u32 = null,
    class: Class = .object,
    extensible: bool = true,
    fn_pending: bool = false,
    index_props: bool = false,
    length_writable: bool = true,
    lazy: []const Native = &.{},
    props: []const SProp = &.{},
    elems: []const Slot = &.{},
    length: u32 = 0,
    data: SData = .none,
};

pub const SEnv = struct {
    live: *Env,
    parent: ?u32 = null,
    obj: ?u32 = null,
    with: bool = false,
    binds: []const SBinding = &.{},
};

fn sameNumber(x: f64, y: f64) bool {
    return @as(u64, @bitCast(x)) == @as(u64, @bitCast(y)) or (std.math.isNan(x) and std.math.isNan(y));
}

/// Equality of the parts of a Saved: texts by content, pointers by
/// address, built-in tables by where they are.
fn deepEql(comptime T: type, x: T, y: T) bool {
    switch (@typeInfo(T)) {
        .void => return true,
        .float => return sameNumber(x, y),
        .pointer => |p| {
            if (p.size != .slice) return x == y;
            if (x.len != y.len) return false;
            if (p.child == u8) return std.mem.eql(u8, x, y);
            if (p.child == Native) return x.ptr == y.ptr;
            for (x, y) |a, b| if (!deepEql(p.child, a, b)) return false;
            return true;
        },
        .optional => |o| {
            if (x == null or y == null) return x == null and y == null;
            return deepEql(o.child, x.?, y.?);
        },
        .array => |arr| {
            for (x, y) |a, b| if (!deepEql(arr.child, a, b)) return false;
            return true;
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") return @as(s.backing_integer.?, @bitCast(x)) == @as(s.backing_integer.?, @bitCast(y));
            inline for (s.field_names, s.field_types) |name, F| if (!deepEql(F, @field(x, name), @field(y, name))) return false;
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
            switch (x) {
                inline else => |v, tag| return deepEql(@TypeOf(v), v, @field(y, @tagName(tag))),
            }
        },
        else => return x == y,
    }
}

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

    fn deep(c: *Copier, comptime T: type, x: T) error{OutOfMemory}!T {
        switch (@typeInfo(T)) {
            .pointer => |p| {
                if (p.size != .slice) return x;
                if (p.child == u8) return c.text(x);
                if (p.child == Native) return x;
                const out = try c.a.alloc(p.child, x.len);
                for (x, out) |v, *o| o.* = try c.deep(p.child, v);
                return out;
            },
            .optional => |o| return if (x) |v| try c.deep(o.child, v) else null,
            .@"struct" => |s| {
                if (s.layout == .@"packed") return x;
                var out = x;
                inline for (s.field_names, s.field_types) |name, F| @field(out, name) = try c.deep(F, @field(x, name));
                return out;
            },
            .@"union" => switch (x) {
                inline else => |v, tag| return @unionInit(T, @tagName(tag), try c.deep(@TypeOf(v), v)),
            },
            else => return x,
        }
    }
};

/// The places of a function's syntax tree a generator's frames point at
/// (exec.Frame.node, LRef.other): its nodes in the order of a walk of
/// the tree, the function itself first. The same code parsed again
/// gives the same order, so a place found by its number is the same
/// place. The functions inside are not walked (they are their own).
///
/// The walk keeps the nodes still to visit on a list of its own, not on
/// the native stack: a tree may be deeper than the stack is (the parser
/// builds `a.b.b.b...` and `1+1+1...` in loops, whatever their length).
const GenNodes = struct {
    nodes: std.ArrayList(usize) = .empty,
    ids: std.AutoHashMapUnmanaged(usize, u32) = .empty,

    const Error = error{OutOfMemory};

    /// A node still to visit: one of the syntax tree's node types, or a
    /// statement list (a place too: exec.zig's execList).
    const Kind = enum { expr, stmt, pattern, scope, template, class, regex, list };
    const Item = struct { kind: Kind, p: usize, len: usize = 0 };

    fn kindOf(comptime C: type) ?Kind {
        return switch (C) {
            ast.Expr => .expr,
            ast.Stmt => .stmt,
            ast.Pattern => .pattern,
            ast.Scope => .scope,
            ast.Template => .template,
            ast.Class => .class,
            ast.RegexLit => .regex,
            else => null,
        };
    }

    fn of(a: Allocator, f: *const ast.Func) Error!GenNodes {
        var w: GenNodes = .{};
        _ = try w.add(a, @intFromPtr(f));
        var stack: std.ArrayList(Item) = .empty;
        defer stack.deinit(a);
        var kids: std.ArrayList(Item) = .empty;
        defer kids.deinit(a);
        try children(a, ast.Func, f.*, &kids);
        try push(a, &stack, kids.items);
        while (stack.pop()) |item| {
            kids.clearRetainingCapacity();
            switch (item.kind) {
                .list => {
                    // Numbered, and its statements visited, every time it
                    // is met (as a recursive walk does).
                    _ = try w.add(a, item.p);
                    const list: [*]const *ast.Stmt = @ptrFromInt(item.p);
                    for (list[0..item.len]) |st| try kids.append(a, .{ .kind = .stmt, .p = @intFromPtr(st) });
                },
                // A regular expression literal's compiled form is no node.
                .regex => {
                    _ = try w.add(a, item.p);
                    continue;
                },
                inline else => |k| {
                    if (!try w.add(a, item.p)) continue;
                    const C = switch (k) {
                        .expr => ast.Expr,
                        .stmt => ast.Stmt,
                        .pattern => ast.Pattern,
                        .scope => ast.Scope,
                        .template => ast.Template,
                        .class => ast.Class,
                        else => unreachable,
                    };
                    const x: *const C = @ptrFromInt(item.p);
                    try children(a, C, x.*, &kids);
                },
            }
            try push(a, &stack, kids.items);
        }
        return w;
    }

    /// Onto the stack so that the first child is visited first.
    fn push(a: Allocator, stack: *std.ArrayList(Item), kids: []const Item) Error!void {
        var i = kids.len;
        while (i > 0) {
            i -= 1;
            try stack.append(a, kids[i]);
        }
    }

    fn at(w: *const GenNodes, p: *const anyopaque) ?u32 {
        return w.ids.get(@intFromPtr(p));
    }

    fn node(w: *const GenNodes, k: u32) ?usize {
        return if (k < w.nodes.items.len) w.nodes.items[k] else null;
    }

    /// The first time `p` is met: numbered.
    fn add(w: *GenNodes, a: Allocator, p: usize) Error!bool {
        const gop = try w.ids.getOrPut(a, p);
        if (gop.found_existing) return false;
        gop.value_ptr.* = @intCast(w.nodes.items.len);
        try w.nodes.append(a, p);
        return true;
    }

    /// The nodes and statement lists in `x` (a node's contents), in
    /// order. The recursion here is through the parts of one node only
    /// (bounded by the types), never into another node.
    fn children(a: Allocator, comptime T: type, x: T, out: *std.ArrayList(Item)) Error!void {
        switch (@typeInfo(T)) {
            .pointer => |p| switch (p.size) {
                .one => if (comptime kindOf(p.child)) |k| {
                    try out.append(a, .{ .kind = k, .p = @intFromPtr(x) });
                },
                .slice => if (p.child != u8) {
                    if (p.child == *ast.Stmt or p.child == *const ast.Stmt) {
                        if (x.len > 0) try out.append(a, .{ .kind = .list, .p = @intFromPtr(x.ptr), .len = x.len });
                    } else for (x) |e| try children(a, p.child, e, out);
                },
                else => {},
            },
            .optional => |o| if (x) |v| try children(a, o.child, v, out),
            .@"struct" => |st| inline for (st.field_names, st.field_types) |name, F| try children(a, F, @field(x, name), out),
            .@"union" => |u| if (u.tag_type != null) switch (x) {
                inline else => |v| try children(a, @TypeOf(v), v, out),
            },
            else => {},
        }
    }
};

const Saver = struct {
    it: *Interp,
    names: *Names,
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
    codes: std.ArrayList(SCode) = .empty,
    object_ids: std.AutoHashMapUnmanaged(*Object, u32) = .empty,
    env_ids: std.AutoHashMapUnmanaged(*Env, u32) = .empty,
    host_ids: std.AutoHashMapUnmanaged(struct { usize, u8 }, u32) = .empty,
    code_ids: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    texts: std.AutoHashMapUnmanaged(struct { usize, usize }, []const u8) = .empty,
    symbols: std.ArrayList(SSymbol) = .empty,
    cells: std.ArrayList(SCell) = .empty,
    colls: std.ArrayList(SColl) = .empty,
    caps: std.ArrayList(SCap) = .empty,
    reactions: std.ArrayList(SReaction) = .empty,
    resolvings: std.ArrayList(SResolving) = .empty,
    alls: std.ArrayList(SAll) = .empty,
    elements: std.ArrayList(SElement) = .empty,
    /// The other things shared, by address.
    ids: std.AutoHashMapUnmanaged(usize, u32) = .empty,
    /// The WeakMaps and WeakSets met, in `colls`.
    weak: std.ArrayList(u32) = .empty,
    gen_nodes: std.AutoHashMapUnmanaged(*const ast.Func, GenNodes) = .empty,

    const Fail = error{ OutOfMemory, Over };

    fn unsupported(sv: *Saver) Fail {
        sv.over = .unsupported;
        return error.Over;
    }

    /// The number of the thing at `p` in `list` (whose items are of type
    /// T), and whether it is new: then it is added with `item`, to be
    /// filled in.
    fn shared(sv: *Saver, comptime T: type, list: *std.ArrayList(T), p: *const anyopaque, item: T) Fail!struct { u32, bool } {
        const gop = try sv.ids.getOrPut(sv.tmp, @intFromPtr(p));
        if (gop.found_existing) return .{ gop.value_ptr.*, false };
        try sv.charge(1);
        const k: u32 = @intCast(list.items.len);
        gop.value_ptr.* = k;
        try list.append(sv.tmp, item);
        return .{ k, true };
    }

    fn symbol(sv: *Saver, sy: *Symbol) Fail!u32 {
        const k, const new = try sv.shared(SSymbol, &sv.symbols, sy, .{ .live = sy, .index = 0, .description = null, .registered = sy.registered });
        if (new) {
            sv.symbols.items[k].index = std.mem.readInt(u32, sy.key[1..5], .little);
            if (sy.description) |d| {
                const t = try sv.text(d);
                sv.symbols.items[k].description = t;
            }
        }
        return k;
    }

    fn cell(sv: *Saver, c: *ThisCell) Fail!u32 {
        const k, const new = try sv.shared(SCell, &sv.cells, c, .{ .live = c, .value = .undefined, .init = c.init });
        if (new) {
            // Not into the list while `slot` may add to it.
            const v = try sv.slot(c.value);
            sv.cells.items[k].value = v;
        }
        return k;
    }

    fn coll(sv: *Saver, c: *b_collection.Coll) Fail!u32 {
        const k, const new = try sv.shared(SColl, &sv.colls, c, .{ .live = c, .kind = c.kind, .entries = &.{} });
        if (!new) return k;
        if (c.kind == .weakmap or c.kind == .weakset) {
            // Filled once the rest is reached (weakPass).
            try sv.weak.append(sv.tmp, k);
            return k;
        }
        try sv.charge(c.entries.items.len);
        const es = try sv.a.alloc(SEntry, c.entries.items.len);
        for (c.entries.items, es) |e, *se| se.* = if (e.live)
            .{ .key = try sv.slot(e.key), .value = try sv.slot(e.value), .live = true }
        else
            .{ .key = .undefined, .value = .undefined, .live = false };
        sv.colls.items[k].entries = es;
        return k;
    }

    /// The entries of the WeakMaps and WeakSets whose keys are reached
    /// (which may reach more keys): whether any were added.
    fn weakPass(sv: *Saver) Fail!bool {
        var more = false;
        for (sv.weak.items) |k| {
            const c = sv.colls.items[k].live;
            var n: usize = 0;
            for (c.entries.items) |e| n += @intFromBool(e.live and sv.reached(e.key));
            const had = sv.colls.items[k].entries.len;
            if (n == had) continue;
            try sv.charge(n - had);
            const es = try sv.a.alloc(SEntry, n);
            var i: usize = 0;
            for (c.entries.items) |e| if (e.live and sv.reached(e.key)) {
                es[i] = .{ .key = try sv.slot(e.key), .value = try sv.slot(e.value), .live = true };
                i += 1;
            };
            sv.colls.items[k].entries = es;
            more = true;
        }
        return more;
    }

    fn reached(sv: *const Saver, v: Value) bool {
        return switch (v) {
            .object => |o| sv.object_ids.contains(o),
            .symbol => |sy| sv.ids.contains(@intFromPtr(sy)),
            else => true,
        };
    }

    fn cap(sv: *Saver, c: *b_promise.Capability) Fail!u32 {
        const k, const new = try sv.shared(SCap, &sv.caps, c, .{ .live = c, .promise = .undefined, .resolve = .undefined, .reject = .undefined });
        if (new) {
            const promise = try sv.slot(c.promise);
            const resolve = try sv.slot(c.resolve);
            const reject = try sv.slot(c.reject);
            sv.caps.items[k] = .{ .live = c, .promise = promise, .resolve = resolve, .reject = reject };
        }
        return k;
    }

    fn reaction(sv: *Saver, r: *b_promise.Reaction) Fail!u32 {
        const k, const new = try sv.shared(SReaction, &sv.reactions, r, .{ .live = r, .cap = 0, .fulfill = r.fulfill, .handler = .undefined });
        if (new) {
            const c = try sv.cap(r.cap);
            const h = try sv.slot(r.handler);
            sv.reactions.items[k].cap = c;
            sv.reactions.items[k].handler = h;
        }
        return k;
    }

    fn reactionList(sv: *Saver, rs: []const *b_promise.Reaction) Fail![]const u32 {
        try sv.charge(rs.len);
        const out = try sv.a.alloc(u32, rs.len);
        for (rs, out) |r, *x| x.* = try sv.reaction(r);
        return out;
    }

    fn resolving(sv: *Saver, x: *b_promise.Resolving) Fail!u32 {
        const k, const new = try sv.shared(SResolving, &sv.resolvings, x, .{ .live = x, .promise = 0, .done = x.done });
        if (new) {
            const p = try sv.object(x.promise);
            sv.resolvings.items[k].promise = p;
        }
        return k;
    }

    fn all(sv: *Saver, x: *b_promise.AllState) Fail!u32 {
        const k, const new = try sv.shared(SAll, &sv.alls, x, .{ .live = x, .values = &.{}, .remaining = x.remaining, .cap = 0 });
        if (new) {
            const vs = try sv.slots(x.values.items);
            const c = try sv.cap(x.cap);
            sv.alls.items[k].values = vs;
            sv.alls.items[k].cap = c;
        }
        return k;
    }

    fn element(sv: *Saver, x: *b_promise.AllElement) Fail!u32 {
        const k, const new = try sv.shared(SElement, &sv.elements, x, .{ .live = x, .called = x.called, .index = x.index, .all = 0 });
        if (new) {
            const st = try sv.all(x.all);
            sv.elements.items[k].all = st;
        }
        return k;
    }

    fn nativeCtx(sv: *Saver, f: NativeFn, ctx: ?*anyopaque) Fail!SCtx {
        const p = ctx orelse return .none;
        if (f == &b_promise.resolveFunction or f == &b_promise.rejectFunction) return .{ .resolving = try sv.resolving(@ptrCast(@alignCast(p))) };
        if (f == &b_promise.capabilityExecutor) return .{ .capability = try sv.cap(@ptrCast(@alignCast(p))) };
        if (f == &b_promise.allElement) return .{ .element = try sv.element(@ptrCast(@alignCast(p))) };
        return sv.unsupported();
    }

    fn propKey(sv: *Saver, key: []const u8) Fail!struct { []const u8, ?u32 } {
        if (interp.isSymKey(key)) if (sv.it.symbolOf(key)) |sy| return .{ "", try sv.symbol(sy) };
        return .{ try sv.text(key), null };
    }

    fn skey(sv: *Saver, k: Key) Fail!SKey {
        return switch (k) {
            .idx => |i| .{ .idx = i },
            .str => |t| if (interp.isSymKey(t) and sv.it.symbolOf(t) != null)
                .{ .sym = try sv.symbol(sv.it.symbolOf(t).?) }
            else
                .{ .str = try sv.text(t) },
        };
    }

    fn skeys(sv: *Saver, ks: []const Key) Fail![]const SKey {
        try sv.charge(ks.len);
        const out = try sv.a.alloc(SKey, ks.len);
        for (ks, out) |k, *x| x.* = try sv.skey(k);
        return out;
    }

    fn ref(sv: *Saver, r: exec.Ref) Fail!SRef {
        return switch (r) {
            .binding => |b| .{ .binding = .{ .env = try sv.env(b.env), .i = b.i } },
            .object => |o| .{ .object = .{ .obj = try sv.object(o.obj), .with = o.with } },
            .unresolved => .unresolved,
        };
    }

    /// The template registry's entries whose strings objects are kept,
    /// in the order of the objects, each site found in the functions
    /// named (a walk of each, as GenNodes numbers a generator's places).
    fn templates(sv: *Saver) Fail![]const STemplate {
        const Found = struct { object: u32, code: ?u32 = null, ord: u32 = 0, at: u32 = 0 };
        var want: std.AutoHashMapUnmanaged(usize, u32) = .empty;
        var reg = sv.it.templates.iterator();
        while (reg.next()) |e| if (sv.object_ids.get(e.value_ptr.*)) |k| try want.put(sv.tmp, e.key_ptr.*, k);
        if (want.count() == 0) return &.{};
        try sv.charge(want.count());
        const found = try sv.tmp.alloc(Found, want.count());
        var n: usize = 0;
        var fs = sv.names.funcs.iterator();
        while (fs.next()) |fe| {
            if (want.count() == 0) break;
            var w = try GenNodes.of(sv.tmp, fe.key_ptr.*);
            defer w.nodes.deinit(sv.tmp);
            defer w.ids.deinit(sv.tmp);
            for (w.nodes.items, 0..) |node, at| if (want.fetchRemove(node)) |kv| {
                found[n] = .{ .object = kv.value, .code = fe.value_ptr.code, .ord = fe.value_ptr.ord, .at = @intCast(at) };
                n += 1;
            };
        }
        var rest = want.iterator();
        while (rest.next()) |e| {
            found[n] = .{ .object = e.value_ptr.* };
            n += 1;
        }
        std.mem.sort(Found, found, {}, struct {
            fn less(_: void, x: Found, y: Found) bool {
                return x.object < y.object;
            }
        }.less);
        // The codes numbered in that order, as the same state gives it.
        const out = try sv.a.alloc(STemplate, found.len);
        for (found, out) |f, *t| t.* = .{ .object = f.object, .code = if (f.code) |c| try sv.code(c) else null, .ord = f.ord, .at = f.at };
        return out;
    }

    fn genNodes(sv: *Saver, f: *const ast.Func) Fail!*const GenNodes {
        const gop = try sv.gen_nodes.getOrPut(sv.tmp, f);
        if (!gop.found_existing) gop.value_ptr.* = try GenNodes.of(sv.tmp, f);
        return gop.value_ptr;
    }

    fn gen(sv: *Saver, g: *exec.Gen) Fail!SGen {
        // Between runs no generator runs; one that does is not copied.
        if (g.state == .running) return sv.unsupported();
        const at = sv.names.funcs.get(g.f);
        try sv.charge(g.frames.items.len);
        const frames = try sv.a.alloc(SFrame, g.frames.items.len);
        if (frames.len > 0) {
            const w = try sv.genNodes(g.f);
            for (g.frames.items, frames) |*fr, *sf| sf.* = try sv.frame(w, fr);
        }
        return .{
            .live = g,
            .state = g.state,
            .f = g.f,
            .code = if (at) |x| try sv.code(x.code) else null,
            .ord = if (at) |x| x.ord else 0,
            .env = try sv.env(g.env),
            .this = try sv.slot(g.this),
            .home = try sv.objectOpt(g.home),
            .active = try sv.objectOpt(g.active),
            .frames = frames,
            .mode = g.mode,
            .sent = try sv.slot(g.sent),
            .out = try sv.slot(g.out),
            .out_raw = g.out_raw,
            .ret = try sv.slot(g.ret),
        };
    }

    fn frame(sv: *Saver, w: *const GenNodes, fr: *const exec.Frame) Fail!SFrame {
        const at = w.at(fr.node) orelse return sv.unsupported();
        try sv.charge(fr.vals.items.len);
        const vals = try sv.a.alloc(Slot, fr.vals.items.len);
        for (fr.vals.items, vals) |v, *x| x.* = if (v) |y| try sv.slot(y) else .hole;
        return .{
            .node = fr.node,
            .at = at,
            .site = fr.site,
            .i = fr.i,
            .j = fr.j,
            .phase = fr.phase,
            .flag = fr.flag,
            .a = try sv.slot(fr.a),
            .b = try sv.slot(fr.b),
            .opt = if (fr.opt) |v| try sv.slot(v) else null,
            .env = if (fr.env) |e| try sv.env(e) else null,
            .ref = try sv.ref(fr.ref),
            .lref = if (fr.lref) |l| switch (l) {
                .ident => |x| .{ .ident = .{ .ref = try sv.ref(x.ref), .name = try sv.text(x.name) } },
                .prop => |x| .{ .prop = .{ .base = try sv.slot(x.base), .key = try sv.slot(x.key) } },
                .super_ => |x| .{ .super_ = .{
                    .base = try sv.objectOpt(x.base),
                    .kv = try sv.slot(x.kv),
                    .key = if (x.key) |k| try sv.skey(k) else null,
                    .this = try sv.slot(x.this),
                } },
                .other => |e| .{ .other = .{ .node = e, .at = w.at(e) orelse return sv.unsupported() } },
            } else null,
            .key = try sv.skey(fr.key),
            .iter = .{
                .obj = try sv.objectOpt(fr.iter.obj),
                .str = try sv.text(fr.iter.str),
                .iter = try sv.objectOpt(fr.iter.iter),
                .next_fn = try sv.slot(fr.iter.next_fn),
                .i = fr.iter.i,
                .done = fr.iter.done,
            },
            .vals = vals,
            .args = try sv.slots(fr.args.items),
            .keys = try sv.skeys(fr.keys),
            .flow = fr.flow,
            .label = if (fr.label) |l| try sv.text(l) else null,
            .line = fr.line,
        };
    }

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
            .object => |o| .{ .object = try sv.object(o) },
            .symbol => |sy| .{ .symbol = try sv.symbol(sy) },
        };
    }

    fn slots(sv: *Saver, vs: []const Value) Fail![]const Slot {
        try sv.charge(vs.len);
        const out = try sv.a.alloc(Slot, vs.len);
        for (vs, out) |v, *s| s.* = try sv.slot(v);
        return out;
    }

    fn objectOpt(sv: *Saver, o: ?*Object) Fail!?u32 {
        return if (o) |x| try sv.object(x) else null;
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

    fn code(sv: *Saver, at: u32) Fail!u32 {
        const gop = try sv.code_ids.getOrPut(sv.tmp, at);
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = sv.code_ids.remove(at);
        const k: u32 = @intCast(sv.codes.items.len);
        const c = sv.names.codes.items[at];
        const lasting = if (sv.hosts) |h| (if (h.lasting) |f| (if (c.kind == .script) f(h.ctx, c.text) else null) else null) else null;
        try sv.codes.append(sv.tmp, if (lasting) |t|
            .{ .kind = c.kind, .text = t, .lasting = true }
        else
            .{ .kind = c.kind, .text = try sv.text(c.text), .params = try sv.text(c.params) });
        gop.value_ptr.* = k;
        return k;
    }

    fn fun(sv: *Saver, f: interp.Func) Fail!SFun {
        return switch (f) {
            .script => |s| blk: {
                const at = sv.names.funcs.get(s.f);
                break :blk .{ .script = .{
                    .f = s.f,
                    .code = if (at) |x| try sv.code(x.code) else null,
                    .ord = if (at) |x| x.ord else 0,
                    .env = try sv.env(s.env),
                    .name = if (s.name) |n| try sv.text(n) else null,
                    .home = try sv.objectOpt(s.home),
                    .lex = if (s.lex) |l| .{
                        .this = try sv.slot(l.this),
                        .cell = if (l.cell) |c| try sv.cell(c) else null,
                        .new_target = try sv.objectOpt(l.new_target),
                        .active = try sv.objectOpt(l.active),
                        .home = try sv.objectOpt(l.home),
                        .in_fn = l.in_fn,
                    } else null,
                } };
            },
            .native => |n| .{ .native = .{
                .f = n.f,
                .len = n.len,
                .name = try sv.text(n.name),
                .ctor = n.ctor,
                .data = try sv.slot(n.data),
                .ctx = try sv.nativeCtx(n.f, n.ctx),
            } },
            .bound => |b| .{ .bound = .{ .target = try sv.object(b.target), .this = try sv.slot(b.this), .args = try sv.slots(b.args) } },
            .host => |h| .{ .host = .{ .obj = try sv.host(h.obj), .name = try sv.text(h.name) } },
        };
    }

    /// The object `k` is: what it holds (which numbers what it reaches).
    fn fill(sv: *Saver, k: usize) Fail!void {
        const o = sv.objects.items[k].live;
        var so: SObject = .{
            .live = o,
            .class = o.class,
            .extensible = o.extensible,
            .fn_pending = o.fn_pending,
            .index_props = o.index_props,
            .length_writable = o.length_writable,
            .lazy = o.lazy,
            .length = o.length,
        };
        so.proto = try sv.objectOpt(o.proto);
        var n: usize = 0;
        for (o.props.list.items) |p| n += @intFromBool(!p.attrs.deleted);
        try sv.charge(n);
        const props = try sv.a.alloc(SProp, n);
        var i: usize = 0;
        for (o.props.list.items) |p| if (!p.attrs.deleted) {
            const key, const sym = try sv.propKey(p.key);
            props[i] = .{
                .key = key,
                .sym = sym,
                .value = try sv.slot(p.value),
                .getter = try sv.objectOpt(p.getter),
                .setter = try sv.objectOpt(p.setter),
                .attrs = p.attrs,
            };
            i += 1;
        };
        so.props = props;
        try sv.charge(o.elems.items.len);
        const elems = try sv.a.alloc(Slot, o.elems.items.len);
        for (o.elems.items, elems) |v, *s| s.* = if (v) |x| try sv.slot(x) else .hole;
        so.elems = elems;
        so.data = switch (o.data) {
            .none => .none,
            .prim => |v| .{ .prim = try sv.slot(v) },
            .date => |t| .{ .date = t },
            .regexp => |x| .{ .regexp = .{ .live = x.re, .source = try sv.text(x.source), .flags = try sv.text(x.flags) } },
            .func => |f| .{ .func = try sv.fun(f) },
            .arguments => |m| blk: {
                try sv.charge(m.map.len);
                break :blk .{ .arguments = .{ .env = try sv.env(m.env), .map = try sv.a.dupe(?u32, m.map) } };
            },
            .host => |r| .{ .host = try sv.host(r) },
            .list => |refs| blk: {
                try sv.charge(refs.len);
                const out = try sv.a.alloc(u32, refs.len);
                for (refs, out) |r, *x| x.* = try sv.host(r);
                break :blk .{ .list = out };
            },
            .array_iter => |x| .{ .array_iter = .{ .target = try sv.objectOpt(x.target), .i = x.i, .kind = x.kind } },
            .generator => |g| .{ .generator = try sv.gen(g) },
            .string_iter => |x| .{ .string_iter = .{ .s = if (x.s) |t| try sv.text(t) else null, .i = x.i } },
            .coll => |c| .{ .coll = try sv.coll(c) },
            .coll_iter => |x| .{ .coll_iter = .{ .coll = if (x.coll) |c| try sv.coll(c) else null, .i = x.i, .kind = x.kind, .set = x.set } },
            .promise => |p| .{ .promise = .{
                .live = p,
                .state = p.state,
                .result = try sv.slot(p.result),
                .fulfill = try sv.reactionList(p.fulfill.items),
                .reject = try sv.reactionList(p.reject.items),
            } },
            .proxy => |x| .{ .proxy = .{ .target = try sv.objectOpt(x.target), .handler = try sv.objectOpt(x.handler), .call = x.call, .construct = x.construct } },
            .array_buffer => |b| .{ .array_buffer = .{ .live = b, .bytes = try sv.text(b.bytes), .detached = b.detached } },
            .typed_array => |x| .{ .typed_array = .{ .buffer = try sv.object(x.buffer), .kind = x.kind, .offset = x.offset, .length = x.length } },
            .data_view => |x| .{ .data_view = .{ .buffer = try sv.object(x.buffer), .offset = x.offset, .length = x.length } },
        };
        sv.objects.items[k] = so;
    }

    fn fillEnv(sv: *Saver, k: usize) Fail!void {
        const e = sv.envs.items[k].live;
        var se: SEnv = .{ .live = e, .with = e.with };
        se.parent = if (e.parent) |p| try sv.env(p) else null;
        se.obj = try sv.objectOpt(e.obj);
        try sv.charge(e.binds.items.len);
        const binds = try sv.a.alloc(SBinding, e.binds.items.len);
        for (e.binds.items, binds) |b, *sb| sb.* = .{
            .name = try sv.text(b.name),
            .value = try sv.slot(b.value),
            .mutable = b.mutable,
            .init = b.init,
            .deletable = b.deletable,
            .lexical = b.lexical,
            .silent = b.silent,
            .dead = b.dead,
        };
        se.binds = binds;
        sv.envs.items[k] = se;
    }

    fn run(sv: *Saver, serial: u64) Fail!Saved {
        const it = sv.it;
        try sv.names.index(it.a);
        var out: Saved = .{ .serial = serial, .complete = true, .seed = it.seed };
        _ = try sv.object(it.global);
        _ = try sv.env(it.global_obj_env);
        _ = try sv.env(it.global_env);
        for (it.intrinsics, &out.intrinsics) |o, *k| k.* = try sv.objectOpt(o);
        // The promise jobs not run yet (a run that failed leaves them).
        try sv.charge(it.jobs.items.len - it.job_head);
        const jobs = try sv.a.alloc(SJob, it.jobs.items.len - it.job_head);
        for (it.jobs.items[it.job_head..], jobs) |j, *x| x.* = switch (j) {
            .reaction => |r| .{ .reaction = .{ .r = try sv.reaction(r.r), .arg = try sv.slot(r.arg) } },
            .thenable => |t| .{ .thenable = .{ .promise = try sv.object(t.promise), .thenable = try sv.slot(t.thenable), .then = try sv.slot(t.then) } },
        };
        var next_object: usize = 0;
        var next_env: usize = 0;
        while (true) {
            while (next_object < sv.objects.items.len or next_env < sv.envs.items.len) {
                while (next_object < sv.objects.items.len) : (next_object += 1) try sv.fill(next_object);
                while (next_env < sv.envs.items.len) : (next_env += 1) try sv.fillEnv(next_env);
            }
            if (!try sv.weakPass()) break;
        }
        out.jobs = jobs;
        out.templates = try sv.templates();
        out.symbols = try sv.a.dupe(SSymbol, sv.symbols.items);
        out.cells = try sv.a.dupe(SCell, sv.cells.items);
        out.colls = try sv.a.dupe(SColl, sv.colls.items);
        out.caps = try sv.a.dupe(SCap, sv.caps.items);
        out.reactions = try sv.a.dupe(SReaction, sv.reactions.items);
        out.resolvings = try sv.a.dupe(SResolving, sv.resolvings.items);
        out.alls = try sv.a.dupe(SAll, sv.alls.items);
        out.elements = try sv.a.dupe(SElement, sv.elements.items);
        out.objects = try sv.a.dupe(SObject, sv.objects.items);
        out.envs = try sv.a.dupe(SEnv, sv.envs.items);
        out.hosts = try sv.a.dupe(SHost, sv.host_list.items);
        out.codes = try sv.a.dupe(SCode, sv.codes.items);
        return out;
    }
};

/// Copy the state of the context of `it` (whose functions `names` names,
/// numbered `serial`) into `a`, within `limits`; `tmp` for the work.
pub fn save(it: *Interp, names: *Names, serial: u64, a: Allocator, tmp: Allocator, limits: Saved.Limits, hosts: ?Hosts) error{OutOfMemory}!Saved {
    var sv: Saver = .{ .it = it, .names = names, .a = a, .tmp = tmp, .hosts = hosts, .values = limits.values, .bytes = limits.bytes };
    return sv.run(serial) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Over => .{ .serial = serial, .complete = false, .over = sv.over },
    };
}

/// What a restore could not put back: host objects the host no longer has
/// (plain objects stand for them), and functions whose code is not known
/// (they throw when called).
pub const Restore = struct { hosts_gone: usize = 0, functions_gone: usize = 0, templates_gone: usize = 0 };

const Restorer = struct {
    it: *Interp,
    names: *Names,
    saved: *const Saved,
    tmp: Allocator,
    /// In the context saved: the objects are put back in place.
    same: bool,
    objects: []*Object,
    envs: []*Env,
    refs: []?Ref,
    /// The functions of Saved.codes in this context, when looked up.
    codes: []?[]const *ast.Func,
    out: Restore = .{},
    syms: []*Symbol = &.{},
    cells: []*ThisCell = &.{},
    colls: []*b_collection.Coll = &.{},
    caps: []*b_promise.Capability = &.{},
    reactions: []*b_promise.Reaction = &.{},
    resolvings: []*b_promise.Resolving = &.{},
    alls: []*b_promise.AllState = &.{},
    elements: []*b_promise.AllElement = &.{},
    gen_nodes: std.AutoHashMapUnmanaged(*const ast.Func, GenNodes) = .empty,

    fn symKey(r: *const Restorer, sp: SProp) []const u8 {
        return if (sp.sym) |k| r.syms[k].key else sp.key;
    }

    fn key(r: *Restorer, k: SKey) error{OutOfMemory}!Key {
        return switch (k) {
            .idx => |i| .{ .idx = i },
            .str => |t| .{ .str = try r.it.a.dupe(u8, t) },
            .sym => |x| .{ .str = r.syms[x].key },
        };
    }

    fn obj(r: *const Restorer, k: ?u32) ?*Object {
        return if (k) |x| r.objects[x] else null;
    }

    /// A value of the copy, in the context; `was` is the value there now
    /// (its text is kept when it is the same).
    fn value(r: *Restorer, s: Slot, was: ?Value) Err!Value {
        return switch (s) {
            .undefined, .hole => .undefined,
            .null => .null,
            .boolean => |b| .{ .boolean = b },
            .number => |x| .{ .number = x },
            .string => |t| blk: {
                if (was) |w| if (w == .string and std.mem.eql(u8, w.string, t)) break :blk w;
                break :blk .{ .string = try r.it.a.dupe(u8, t) };
            },
            .object => |k| .{ .object = r.objects[k] },
            .symbol => |k| .{ .symbol = r.syms[k] },
        };
    }

    fn values(r: *Restorer, ss: []const Slot) Err![]Value {
        const out = try r.it.a.alloc(Value, ss.len);
        for (ss, out) |x, *v| v.* = try r.value(x, null);
        return out;
    }

    /// `v` is what `s` stands for (in the context saved).
    fn holds(r: *const Restorer, v: Value, s: Slot) bool {
        return switch (s) {
            .undefined => v == .undefined,
            .null => v == .null,
            .boolean => |b| v == .boolean and v.boolean == b,
            .number => |x| v == .number and sameNumber(v.number, x),
            .string => |t| v == .string and std.mem.eql(u8, v.string, t),
            .object => |k| v == .object and v.object == r.objects[k],
            .symbol => |k| v == .symbol and v.symbol == r.syms[k],
            .hole => false,
        };
    }

    fn holdsAll(r: *const Restorer, vs: []const Value, ss: []const Slot) bool {
        if (vs.len != ss.len) return false;
        for (vs, ss) |v, s| if (!r.holds(v, s)) return false;
        return true;
    }

    fn sameFun(r: *const Restorer, f: interp.Func, sf: SFun) bool {
        if (!std.mem.eql(u8, @tagName(std.meta.activeTag(f)), @tagName(std.meta.activeTag(sf)))) return false;
        return switch (f) {
            .script => |s| s.f == sf.script.f and s.env == r.envs[sf.script.env] and deepEql(?[]const u8, s.name, sf.script.name) and
                s.home == r.obj(sf.script.home) and r.sameLex(s.lex, sf.script.lex),
            .native => |n| n.f == sf.native.f and n.len == sf.native.len and n.ctor == sf.native.ctor and
                std.mem.eql(u8, n.name, sf.native.name) and r.holds(n.data, sf.native.data) and n.ctx == r.ctx(sf.native.ctx),
            .bound => |b| b.target == r.objects[sf.bound.target] and r.holds(b.this, sf.bound.this) and r.holdsAll(b.args, sf.bound.args),
            .host => |h| r.refs[sf.host.obj] != null and h.obj.eql(r.refs[sf.host.obj].?) and std.mem.eql(u8, h.name, sf.host.name),
        };
    }

    fn sameLex(r: *const Restorer, l: ?*const interp.Lexical, sl: ?SLex) bool {
        const x = l orelse return sl == null;
        const y = sl orelse return false;
        return r.holds(x.this, y.this) and x.cell == r.cell(y.cell) and x.new_target == r.obj(y.new_target) and
            x.active == r.obj(y.active) and x.home == r.obj(y.home) and x.in_fn == y.in_fn;
    }

    fn cell(r: *const Restorer, k: ?u32) ?*ThisCell {
        return if (k) |x| r.cells[x] else null;
    }

    fn ctx(r: *const Restorer, c: SCtx) ?*anyopaque {
        return switch (c) {
            .none => null,
            .resolving => |k| r.resolvings[k],
            .capability => |k| r.caps[k],
            .element => |k| r.elements[k],
        };
    }

    fn lexical(r: *Restorer, sl: ?SLex) Err!?*const interp.Lexical {
        const y = sl orelse return null;
        const l = try r.it.a.create(interp.Lexical);
        l.* = .{
            .this = try r.value(y.this, null),
            .cell = r.cell(y.cell),
            .new_target = r.obj(y.new_target),
            .active = r.obj(y.active),
            .home = r.obj(y.home),
            .in_fn = y.in_fn,
        };
        return l;
    }

    fn sameData(r: *const Restorer, d: interp.Data, sd: SData) bool {
        if (!std.mem.eql(u8, @tagName(std.meta.activeTag(d)), @tagName(std.meta.activeTag(sd)))) return false;
        return switch (d) {
            .none => true,
            .prim => |v| r.holds(v, sd.prim),
            .date => |t| sameNumber(t, sd.date),
            .regexp => |x| x.re == sd.regexp.live,
            .func => |f| r.sameFun(f, sd.func),
            .arguments => |m| m.env == r.envs[sd.arguments.env] and deepEql([]const ?u32, m.map, sd.arguments.map),
            .host => |h| r.refs[sd.host] != null and h.eql(r.refs[sd.host].?),
            .list => |refs| blk: {
                if (refs.len != sd.list.len) break :blk false;
                for (refs, sd.list) |x, k| if (r.refs[k] == null or !x.eql(r.refs[k].?)) break :blk false;
                break :blk true;
            },
            .array_iter => |x| x.target == r.obj(sd.array_iter.target) and x.i == sd.array_iter.i and x.kind == sd.array_iter.kind,
            // What these hold is put back on its own (putInner).
            .generator => |g| g == sd.generator.live,
            .promise => |p| p == sd.promise.live,
            .array_buffer => |b| b == sd.array_buffer.live,
            .coll => |c| c == r.colls[sd.coll],
            .string_iter => |x| x.i == sd.string_iter.i and deepEql(?[]const u8, x.s, sd.string_iter.s),
            .coll_iter => |x| x.coll == (if (sd.coll_iter.coll) |k| r.colls[k] else null) and x.i == sd.coll_iter.i and
                x.kind == sd.coll_iter.kind and x.set == sd.coll_iter.set,
            .proxy => |x| x.target == r.obj(sd.proxy.target) and x.handler == r.obj(sd.proxy.handler) and
                x.call == sd.proxy.call and x.construct == sd.proxy.construct,
            .typed_array => |x| x.buffer == r.objects[sd.typed_array.buffer] and x.kind == sd.typed_array.kind and
                x.offset == sd.typed_array.offset and x.length == sd.typed_array.length,
            .data_view => |x| x.buffer == r.objects[sd.data_view.buffer] and x.offset == sd.data_view.offset and x.length == sd.data_view.length,
        };
    }

    /// Object `o` is as `so` says (nothing to put back).
    fn unchanged(r: *const Restorer, o: *Object, so: *const SObject) bool {
        if (o.proto != r.obj(so.proto) or o.class != so.class or o.extensible != so.extensible or o.fn_pending != so.fn_pending or
            o.index_props != so.index_props or o.length_writable != so.length_writable or o.length != so.length) return false;
        if (o.lazy.ptr != so.lazy.ptr or o.lazy.len != so.lazy.len) return false;
        var i: usize = 0;
        for (o.props.list.items) |p| if (!p.attrs.deleted) {
            if (i == so.props.len) return false;
            const sp = so.props[i];
            i += 1;
            if (@as(u8, @bitCast(p.attrs)) != @as(u8, @bitCast(sp.attrs)) or !std.mem.eql(u8, p.key, r.symKey(sp)) or !r.holds(p.value, sp.value) or
                p.getter != r.obj(sp.getter) or p.setter != r.obj(sp.setter)) return false;
        };
        if (i != so.props.len or o.elems.items.len != so.elems.len) return false;
        for (o.elems.items, so.elems) |v, s| {
            if (v) |x| {
                if (!r.holds(x, s)) return false;
            } else if (s != .hole) return false;
        }
        return r.sameData(o.data, so.data);
    }

    fn putObject(r: *Restorer, k: usize) Err!void {
        const so = &r.saved.objects[k];
        const o = r.objects[k];
        if (r.same and r.unchanged(o, so)) return;
        const a = r.it.a;
        o.proto = r.obj(so.proto);
        o.class = so.class;
        o.extensible = so.extensible;
        o.fn_pending = so.fn_pending;
        o.index_props = so.index_props;
        o.length_writable = so.length_writable;
        o.lazy = so.lazy;
        o.length = so.length;

        // The properties, their keys and texts kept where they are the same.
        var old: std.StringHashMapUnmanaged(Prop) = .empty;
        for (o.props.list.items) |p| if (!p.attrs.deleted) try old.put(r.tmp, p.key, p);
        o.props.list.clearRetainingCapacity();
        o.props.index.clearRetainingCapacity();
        o.props.dead = 0;
        o.props.recent = @splat(.{});
        try o.props.list.ensureTotalCapacity(a, so.props.len);
        for (so.props) |sp| {
            const pk = r.symKey(sp);
            const was = old.get(pk);
            _ = try o.props.add(a, .{
                .key = if (was) |w| w.key else if (sp.sym != null) pk else try a.dupe(u8, pk),
                .value = try r.value(sp.value, if (was) |w| w.value else null),
                .getter = r.obj(sp.getter),
                .setter = r.obj(sp.setter),
                .attrs = sp.attrs,
            });
        }

        const old_elems = try r.tmp.dupe(?Value, o.elems.items);
        o.elems.clearRetainingCapacity();
        try o.elems.ensureTotalCapacity(a, so.elems.len);
        for (so.elems, 0..) |s, i| {
            const was = if (i < old_elems.len) old_elems[i] else null;
            o.elems.appendAssumeCapacity(if (s == .hole) null else try r.value(s, was));
        }

        o.data = switch (so.data) {
            .none => .none,
            .prim => |s| .{ .prim = try r.value(s, if (o.data == .prim) o.data.prim else null) },
            .date => |t| .{ .date = t },
            .regexp => |x| .{ .regexp = .{
                .re = if (r.same) x.live else try compileRegex(a, x.source, x.flags),
                .source = try a.dupe(u8, x.source),
                .flags = try a.dupe(u8, x.flags),
            } },
            .func => |sf| .{ .func = try r.fun(sf) },
            .arguments => |m| .{ .arguments = .{ .env = r.envs[m.env], .map = try a.dupe(?u32, m.map) } },
            .host => |h| if (r.refs[h]) |ref| .{ .host = ref } else blk: {
                // Gone: a plain object stands for it.
                r.out.hosts_gone += 1;
                o.class = .object;
                break :blk .none;
            },
            .list => |hs| blk: {
                const refs = try a.alloc(Ref, hs.len);
                var n: usize = 0;
                for (hs) |h| if (r.refs[h]) |ref| {
                    refs[n] = ref;
                    n += 1;
                } else {
                    r.out.hosts_gone += 1;
                };
                break :blk .{ .list = refs[0..n] };
            },
            .array_iter => |x| .{ .array_iter = .{ .target = r.obj(x.target), .i = x.i, .kind = x.kind } },
            // Filled in by putInner.
            .generator => |g| .{ .generator = if (r.same) g.live else blk: {
                const x = try a.create(exec.Gen);
                x.* = .{ .f = &gone_func, .env = r.envs[g.env], .this = .undefined };
                break :blk x;
            } },
            .promise => |p| .{ .promise = if (r.same) p.live else blk: {
                const x = try a.create(b_promise.Promise);
                x.* = .{};
                break :blk x;
            } },
            .array_buffer => |b| .{ .array_buffer = if (r.same) b.live else blk: {
                const x = try a.create(b_buffer.Buffer);
                x.* = .{ .bytes = &.{} };
                break :blk x;
            } },
            .string_iter => |x| .{ .string_iter = .{ .s = if (x.s) |t| try a.dupe(u8, t) else null, .i = x.i } },
            .coll => |c| .{ .coll = r.colls[c] },
            .coll_iter => |x| .{ .coll_iter = .{ .coll = if (x.coll) |c| r.colls[c] else null, .i = x.i, .kind = x.kind, .set = x.set } },
            .proxy => |x| .{ .proxy = .{ .target = r.obj(x.target), .handler = r.obj(x.handler), .call = x.call, .construct = x.construct } },
            .typed_array => |x| .{ .typed_array = .{ .buffer = r.objects[x.buffer], .kind = x.kind, .offset = x.offset, .length = x.length } },
            .data_view => |x| .{ .data_view = .{ .buffer = r.objects[x.buffer], .offset = x.offset, .length = x.length } },
        };
    }

    /// What a generator, a promise or an ArrayBuffer holds (in place in
    /// the context saved).
    fn putInner(r: *Restorer, k: usize) Err!void {
        const a = r.it.a;
        const o = r.objects[k];
        switch (r.saved.objects[k].data) {
            .generator => |sg| try r.putGen(o.data.generator, &sg),
            .promise => |sp| {
                const p = o.data.promise;
                p.state = sp.state;
                p.result = try r.value(sp.result, p.result);
                p.fulfill = .empty;
                p.reject = .empty;
                for (sp.fulfill) |x| try p.fulfill.append(a, r.reactions[x]);
                for (sp.reject) |x| try p.reject.append(a, r.reactions[x]);
            },
            .array_buffer => |sb| {
                const b = o.data.array_buffer;
                if (b.bytes.len == sb.bytes.len) @memcpy(b.bytes, sb.bytes) else b.bytes = try a.dupe(u8, sb.bytes);
                b.detached = sb.detached;
            },
            else => {},
        }
    }

    fn putGen(r: *Restorer, g: *exec.Gen, sg: *const SGen) Err!void {
        const a = r.it.a;
        const f: *const ast.Func = if (r.same) sg.f else (try r.func(sg.code, sg.ord)) orelse {
            // Its code is gone: a generator that is done.
            r.out.functions_gone += 1;
            g.* = .{ .state = .done, .f = &gone_func, .env = r.envs[sg.env], .this = .undefined };
            return;
        };
        const w: ?*const GenNodes = if (r.same or sg.frames.len == 0) null else try r.genNodes(f);
        var frames: std.ArrayList(exec.Frame) = .empty;
        try frames.ensureTotalCapacity(a, sg.frames.len);
        for (sg.frames) |*sf| {
            const fr = (try r.frame(w, sf)) orelse {
                r.out.functions_gone += 1;
                g.* = .{ .state = .done, .f = &gone_func, .env = r.envs[sg.env], .this = .undefined };
                return;
            };
            frames.appendAssumeCapacity(fr);
        }
        g.* = .{
            .state = sg.state,
            .f = f,
            .env = r.envs[sg.env],
            .this = try r.value(sg.this, null),
            .home = r.obj(sg.home),
            .active = r.obj(sg.active),
            .frames = frames,
            .mode = sg.mode,
            .sent = try r.value(sg.sent, null),
            .out = try r.value(sg.out, null),
            .out_raw = sg.out_raw,
            .ret = try r.value(sg.ret, null),
        };
    }

    fn genNodes(r: *Restorer, f: *const ast.Func) error{OutOfMemory}!*const GenNodes {
        const gop = try r.gen_nodes.getOrPut(r.tmp, f);
        if (!gop.found_existing) gop.value_ptr.* = try GenNodes.of(r.tmp, f);
        return gop.value_ptr;
    }

    fn sref(r: *const Restorer, s: SRef) exec.Ref {
        return switch (s) {
            .binding => |b| .{ .binding = .{ .env = r.envs[b.env], .i = b.i } },
            .object => |o| .{ .object = .{ .obj = r.objects[o.obj], .with = o.with } },
            .unresolved => .unresolved,
        };
    }

    /// A frame of the generator; null when its place is not in the code
    /// parsed again (`w`: in another context).
    fn frame(r: *Restorer, w: ?*const GenNodes, sf: *const SFrame) Err!?exec.Frame {
        const a = r.it.a;
        const node: *const anyopaque = if (w) |x| @ptrFromInt(x.node(sf.at) orelse return null) else sf.node;
        var vals: std.ArrayList(?Value) = .empty;
        try vals.ensureTotalCapacity(a, sf.vals.len);
        for (sf.vals) |x| vals.appendAssumeCapacity(if (x == .hole) null else try r.value(x, null));
        var args: std.ArrayList(Value) = .empty;
        try args.ensureTotalCapacity(a, sf.args.len);
        for (sf.args) |x| args.appendAssumeCapacity(try r.value(x, null));
        const keys = try a.alloc(Key, sf.keys.len);
        for (sf.keys, keys) |x, *k| k.* = try r.key(x);
        return .{
            .node = node,
            .site = sf.site,
            .i = sf.i,
            .j = sf.j,
            .phase = sf.phase,
            .flag = sf.flag,
            .a = try r.value(sf.a, null),
            .b = try r.value(sf.b, null),
            .opt = if (sf.opt) |x| try r.value(x, null) else null,
            .env = if (sf.env) |e| r.envs[e] else null,
            .ref = r.sref(sf.ref),
            .lref = if (sf.lref) |l| switch (l) {
                .ident => |x| .{ .ident = .{ .ref = r.sref(x.ref), .name = try a.dupe(u8, x.name) } },
                .prop => |x| .{ .prop = .{ .base = try r.value(x.base, null), .key = try r.value(x.key, null) } },
                .super_ => |x| .{ .super_ = .{
                    .base = r.obj(x.base),
                    .kv = try r.value(x.kv, null),
                    .key = if (x.key) |k| try r.key(k) else null,
                    .this = try r.value(x.this, null),
                } },
                .other => |x| .{ .other = if (w) |nw| @ptrFromInt(nw.node(x.at) orelse return null) else x.node },
            } else null,
            .key = try r.key(sf.key),
            .iter = .{
                .obj = r.obj(sf.iter.obj),
                .str = try a.dupe(u8, sf.iter.str),
                .iter = r.obj(sf.iter.iter),
                .next_fn = try r.value(sf.iter.next_fn, null),
                .i = sf.iter.i,
                .done = sf.iter.done,
            },
            .vals = vals,
            .args = args,
            .keys = keys,
            .flow = sf.flow,
            .label = if (sf.label) |l| try a.dupe(u8, l) else null,
            .line = sf.line,
        };
    }

    fn fun(r: *Restorer, sf: SFun) Err!interp.Func {
        const a = r.it.a;
        return switch (sf) {
            .script => |s| blk: {
                const f: *const ast.Func = if (r.same) s.f else (try r.func(s.code, s.ord)) orelse {
                    r.out.functions_gone += 1;
                    break :blk gone;
                };
                break :blk .{ .script = .{
                    .f = f,
                    .env = r.envs[s.env],
                    .name = if (s.name) |n| try a.dupe(u8, n) else null,
                    .home = r.obj(s.home),
                    .lex = try r.lexical(s.lex),
                } };
            },
            .native => |n| .{ .native = .{
                .f = n.f,
                .len = n.len,
                .name = try a.dupe(u8, n.name),
                .ctor = n.ctor,
                .data = try r.value(n.data, null),
                .ctx = r.ctx(n.ctx),
            } },
            .bound => |b| blk: {
                const args = try a.alloc(Value, b.args.len);
                for (b.args, args) |s, *v| v.* = try r.value(s, null);
                break :blk .{ .bound = .{ .target = r.objects[b.target], .this = try r.value(b.this, null), .args = args } };
            },
            .host => |h| if (r.refs[h.obj]) |ref| .{ .host = .{ .obj = ref, .name = try a.dupe(u8, h.name) } } else blk: {
                r.out.functions_gone += 1;
                break :blk gone;
            },
        };
    }

    const gone: interp.Func = .{ .native = .{ .f = goneFn, .name = "gone" } };

    fn putEnv(r: *Restorer, k: usize) Err!void {
        const se = &r.saved.envs[k];
        const e = r.envs[k];
        const parent = if (se.parent) |p| r.envs[p] else null;
        const o = r.obj(se.obj);
        if (r.same and e.parent == parent and e.obj == o and e.with == se.with and e.binds.items.len == se.binds.len) same: {
            for (e.binds.items, se.binds) |b, sb| {
                if (!std.mem.eql(u8, b.name, sb.name) or !r.holds(b.value, sb.value) or b.mutable != sb.mutable or b.init != sb.init or
                    b.deletable != sb.deletable or b.lexical != sb.lexical or b.silent != sb.silent or b.dead != sb.dead) break :same;
            }
            return;
        }
        const a = r.it.a;
        var old: std.StringHashMapUnmanaged(Binding) = .empty;
        for (e.binds.items) |b| if (!b.dead) try old.put(r.tmp, b.name, b);
        e.parent = parent;
        e.obj = o;
        e.with = se.with;
        e.binds.clearRetainingCapacity();
        try e.binds.ensureTotalCapacity(a, se.binds.len);
        for (se.binds) |sb| {
            const was = old.get(sb.name);
            e.binds.appendAssumeCapacity(.{
                .name = if (was) |w| w.name else try a.dupe(u8, sb.name),
                .value = try r.value(sb.value, if (was) |w| w.value else null),
                .mutable = sb.mutable,
                .init = sb.init,
                .deletable = sb.deletable,
                .lexical = sb.lexical,
                .silent = sb.silent,
                .dead = sb.dead,
            });
        }
        try e.reindex(a);
    }

    /// The function `ord` of the code `k` of the save, in this context
    /// (the code is parsed when it is not known here yet).
    fn func(r: *Restorer, k: ?u32, ord: u32) Err!?*const ast.Func {
        const i = k orelse return null;
        const funcs = r.codes[i] orelse blk: {
            const c = r.saved.codes[i];
            const a = r.it.a;
            try r.names.index(a);
            const funcs: []const *ast.Func = if (r.names.find(c)) |at| r.names.codes.items[at].funcs else parsed: {
                var d: sandbox.Diag = .{};
                const text = try a.dupe(u8, c.text);
                const params = try a.dupe(u8, c.params);
                const got: []const *ast.Func = switch (c.kind) {
                    .function, .generator_function => fs: {
                        var fs: []const *ast.Func = &.{};
                        _ = parse.parseFunction(a, params, text, &d, null, c.kind == .generator_function, &fs) catch |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => return null,
                        };
                        break :fs fs;
                    },
                    // Eval code parses as it did: super and new.target as
                    // the code it was in allowed (they change no tree).
                    .eval, .strict_eval => (parse.parse(a, text, &d, .{
                        .strict = c.kind == .strict_eval,
                        .name_funcs = true,
                        .super_prop = true,
                        .super_call = true,
                        .new_target = true,
                    }) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return null,
                    }).funcs,
                    .script => (parse.parse(a, text, &d, .{ .name_funcs = true }) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return null,
                    }).funcs,
                };
                try r.names.codes.append(a, .{ .kind = c.kind, .text = text, .params = params, .funcs = got });
                break :parsed got;
            };
            r.codes[i] = funcs;
            break :blk funcs;
        };
        return if (ord < funcs.len) funcs[ord] else null;
    }

    fn run(r: *Restorer) Err!void {
        const it = r.it;
        const saved = r.saved;
        if (r.same) {
            for (saved.objects, r.objects) |so, *o| o.* = so.live;
            for (saved.envs, r.envs) |se, *e| e.* = se.live;
        } else {
            var made: std.DynamicBitSetUnmanaged = try .initEmpty(r.tmp, saved.objects.len);
            r.objects[0] = it.global;
            made.set(0);
            for (saved.intrinsics, 0..) |k, i| if (k) |x| {
                r.objects[x] = try it.intrinsic(@fromBackingInt(@intCast(i)));
                made.set(x);
            };
            for (saved.objects, r.objects, 0..) |so, *o, k| if (!made.isSet(k)) {
                // A host object: the host's in this context, as its own
                // scripts see it.
                if (so.data == .host) if (r.refs[so.data.host]) |ref| {
                    o.* = try it.wrap(ref);
                    continue;
                };
                o.* = try it.newObject(null);
            };
            for (saved.envs, r.envs, 0..) |_, *e, k| e.* = switch (k) {
                0 => it.global_obj_env,
                1 => it.global_env,
                else => blk: {
                    const x = try it.a.create(Env);
                    x.* = .{ .parent = null };
                    break :blk x;
                },
            };
        }
        try r.makeShared();
        for (0..saved.objects.len) |k| try r.putObject(k);
        for (0..saved.envs.len) |k| try r.putEnv(k);
        try r.putShared();
        for (0..saved.objects.len) |k| try r.putInner(k);
        // The iterators over Maps and Sets, which their collections move.
        for (saved.objects, r.objects) |so, o| if (so.data == .coll_iter and o.data == .coll_iter) {
            if (o.data.coll_iter.coll) |c| try c.register(it, &o.data.coll_iter);
        };
        // In another context, the sites of the template strings kept.
        if (!r.same) for (saved.templates) |t| {
            const f = (try r.func(t.code, t.ord)) orelse {
                r.out.templates_gone += 1;
                continue;
            };
            const site = (try r.genNodes(f)).node(t.at) orelse {
                r.out.templates_gone += 1;
                continue;
            };
            try it.templates.put(it.a, site, r.objects[t.object]);
        };
        it.jobs.clearRetainingCapacity();
        it.job_head = 0;
        try it.jobs.ensureTotalCapacity(it.a, saved.jobs.len);
        for (saved.jobs) |j| it.jobs.appendAssumeCapacity(switch (j) {
            .reaction => |x| .{ .reaction = .{ .r = r.reactions[x.r], .arg = try r.value(x.arg, null) } },
            .thenable => |x| .{ .thenable = .{ .promise = r.objects[x.promise], .thenable = try r.value(x.thenable, null), .then = try r.value(x.then, null) } },
        });
        it.seed = saved.seed;
    }

    /// The symbols and the other things shared: those of the context
    /// saved, or made (a symbol of Symbol.for is the registry's).
    fn makeShared(r: *Restorer) Err!void {
        const it = r.it;
        const saved = r.saved;
        const tmp = r.tmp;
        r.syms = try tmp.alloc(*Symbol, saved.symbols.len);
        for (saved.symbols, r.syms) |ss, *sy| sy.* = if (r.same) ss.live else if (ss.index < well_known_count)
            it.symbols.items[ss.index]
        else if (ss.registered) blk: {
            const d = ss.description orelse "";
            if (it.registry.get(d)) |x| break :blk x;
            const desc = try it.a.dupe(u8, d);
            const x = try it.newSymbol(desc);
            x.registered = true;
            try it.registry.put(it.a, desc, x);
            break :blk x;
        } else try it.newSymbol(if (ss.description) |d| try it.a.dupe(u8, d) else null);
        r.cells = try r.madeAll(ThisCell, SCell, saved.cells, .{});
        r.colls = try tmp.alloc(*b_collection.Coll, saved.colls.len);
        for (saved.colls, r.colls) |sc, *c| c.* = if (r.same) sc.live else blk: {
            const x = try it.a.create(b_collection.Coll);
            x.* = .{ .kind = sc.kind };
            break :blk x;
        };
        r.caps = try r.madeAll(b_promise.Capability, SCap, saved.caps, .{});
        r.reactions = try r.madeAll(b_promise.Reaction, SReaction, saved.reactions, null);
        r.resolvings = try r.madeAll(b_promise.Resolving, SResolving, saved.resolvings, null);
        r.alls = try r.madeAll(b_promise.AllState, SAll, saved.alls, null);
        r.elements = try r.madeAll(b_promise.AllElement, SElement, saved.elements, null);
    }

    /// The things of type T saved as `list`: those of the context saved,
    /// or new ones (`init` or undefined until putShared).
    fn madeAll(r: *Restorer, comptime T: type, comptime S: type, list: []const S, init: ?T) Err![]*T {
        const out = try r.tmp.alloc(*T, list.len);
        for (list, out) |x, *p| p.* = if (r.same) x.live else blk: {
            const y = try r.it.a.create(T);
            if (init) |v| y.* = v;
            break :blk y;
        };
        return out;
    }

    fn putShared(r: *Restorer) Err!void {
        const a = r.it.a;
        const saved = r.saved;
        for (saved.cells, r.cells) |sc, c| c.* = .{ .value = try r.value(sc.value, c.value), .init = sc.init };
        for (saved.colls, r.colls) |sc, c| {
            c.entries = .empty;
            c.index = .empty;
            c.iters = .empty;
            c.size = 0;
            try c.entries.ensureTotalCapacity(a, sc.entries.len);
            for (sc.entries) |e| {
                if (!e.live) {
                    c.entries.appendAssumeCapacity(.{ .key = .undefined, .live = false });
                    continue;
                }
                const k = try r.value(e.key, null);
                c.entries.appendAssumeCapacity(.{ .key = k, .value = try r.value(e.value, null) });
                try c.index.put(a, k, @intCast(c.entries.items.len - 1));
                c.size += 1;
            }
        }
        for (saved.caps, r.caps) |sc, c| c.* = .{
            .promise = try r.value(sc.promise, null),
            .resolve = try r.value(sc.resolve, null),
            .reject = try r.value(sc.reject, null),
        };
        for (saved.reactions, r.reactions) |sr, x| x.* = .{ .cap = r.caps[sr.cap], .fulfill = sr.fulfill, .handler = try r.value(sr.handler, null) };
        for (saved.resolvings, r.resolvings) |sr, x| x.* = .{ .promise = r.objects[sr.promise], .done = sr.done };
        for (saved.alls, r.alls) |sa, x| {
            var vs: std.ArrayList(Value) = .empty;
            try vs.appendSlice(a, try r.values(sa.values));
            x.* = .{ .values = vs, .remaining = sa.remaining, .cap = r.caps[sa.cap] };
        }
        for (saved.elements, r.elements) |se, x| x.* = .{ .called = se.called, .index = se.index, .all = r.alls[se.all] };
    }
};

/// The function of a generator whose code is gone (it is done, and never
/// runs it).
const gone_func: ast.Func = .{
    .name = null,
    .kind = .normal,
    .params = &.{},
    .body = &.{},
    .strict = true,
    .simple = true,
    .param_names = &.{},
    .vars = &.{},
    .funcs = &.{},
    .lex = &.{},
    .uses_args = false,
    .has_eval = false,
    .line = 0,
    .src = "",
    .length = 0,
    .generator = true,
};

fn goneFn(it: *Interp, _: *const interp.Call) Err!Value {
    return it.throwError(.reference_error, "this function was lost: its script is no longer known", .{});
}

fn compileRegex(a: Allocator, source: []const u8, flags: []const u8) Err!*const regex.Regex {
    var msg: []const u8 = "";
    return (try regex.compile(a, try a.dupe(u8, source), try a.dupe(u8, flags), &msg)) orelse error.OutOfMemory;
}

/// Put back the state `save` copied, in the context of `it` (`names`,
/// numbered `serial`); nothing when it is not complete. What the scripts
/// made since and what is not in it (variables, properties, functions
/// defined since) is gone. `tmp` for the work.
pub fn restore(it: *Interp, names: *Names, serial: u64, saved: *const Saved, tmp: Allocator, hosts: ?Hosts) sandbox.Error!Restore {
    if (!saved.complete or saved.objects.len == 0 or saved.envs.len < 2) return .{};
    const same = saved.serial == serial;
    const refs = try tmp.alloc(?Ref, saved.hosts.len);
    for (saved.hosts, refs) |h, *x| x.* = if (same) h.ref else if (hosts) |hs| (if (h.key) |key| try hs.ref(hs.ctx, key) else null) else null;
    const codes = try tmp.alloc(?[]const *ast.Func, saved.codes.len);
    @memset(codes, null);
    var r: Restorer = .{
        .it = it,
        .names = names,
        .saved = saved,
        .tmp = tmp,
        .same = same,
        .objects = try tmp.alloc(*Object, saved.objects.len),
        .envs = try tmp.alloc(*Env, saved.envs.len),
        .refs = refs,
        .codes = codes,
    };
    r.run() catch |e| return switch (e) {
        error.Throw, error.Yield, error.GenReturn => error.ScriptError,
        else => |x| x,
    };
    return r.out;
}
