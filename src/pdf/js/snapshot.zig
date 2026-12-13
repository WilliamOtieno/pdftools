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
//! shared objects and cycles as they were; and Math.random's state.
//!
//! Host objects are kept as references, which the host names for a
//! context of its own made again (Hosts); the properties scripts set on
//! them are kept too. A function is named by the code it was parsed from
//! (a script run in the context, or what eval or the Function
//! constructor parsed) and its place in it, so that another context finds
//! it again by parsing the same code (Names).
//!
//! A save is whole or nothing: past its limits it keeps none of the
//! graph, and says which limit. A restore in the context saved puts its
//! objects back in place (they keep their identity: what was not changed
//! is not touched); in another context it makes them again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sandbox = @import("../sandbox.zig");
const ast = @import("ast.zig");
const parse = @import("parse.zig");
const interp = @import("interp.zig");
const regex = @import("regex.zig");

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

const intrinsic_count = std.enums.values(Intrinsic).len;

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
        if (s.funcs.len < 2) return;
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

    pub const Over = enum { values, bytes };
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
    /// An array's hole.
    hole,
};

pub const SProp = struct {
    key: []const u8,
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
    script: struct { f: *const ast.Func, code: ?u32, ord: u32, env: u32, this: Slot, name: ?[]const u8 },
    native: struct { f: NativeFn, len: u8, name: []const u8, ctor: bool, data: Slot },
    bound: struct { target: u32, this: Slot, args: []const Slot },
    host: struct { obj: u32, name: []const u8 },
};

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
            .object => |o| .{ .object = try sv.object(o) },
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
                    .this = try sv.slot(s.this),
                    .name = if (s.name) |n| try sv.text(n) else null,
                } };
            },
            .native => |n| .{ .native = .{ .f = n.f, .len = n.len, .name = try sv.text(n.name), .ctor = n.ctor, .data = try sv.slot(n.data) } },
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
            props[i] = .{
                .key = try sv.text(p.key),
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
        var next_object: usize = 0;
        var next_env: usize = 0;
        while (next_object < sv.objects.items.len or next_env < sv.envs.items.len) {
            while (next_object < sv.objects.items.len) : (next_object += 1) try sv.fill(next_object);
            while (next_env < sv.envs.items.len) : (next_env += 1) try sv.fillEnv(next_env);
        }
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
pub const Restore = struct { hosts_gone: usize = 0, functions_gone: usize = 0 };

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
        };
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
            .script => |s| s.f == sf.script.f and s.env == r.envs[sf.script.env] and r.holds(s.this, sf.script.this) and
                deepEql(?[]const u8, s.name, sf.script.name),
            .native => |n| n.f == sf.native.f and n.len == sf.native.len and n.ctor == sf.native.ctor and
                std.mem.eql(u8, n.name, sf.native.name) and r.holds(n.data, sf.native.data),
            .bound => |b| b.target == r.objects[sf.bound.target] and r.holds(b.this, sf.bound.this) and r.holdsAll(b.args, sf.bound.args),
            .host => |h| r.refs[sf.host.obj] != null and h.obj.eql(r.refs[sf.host.obj].?) and std.mem.eql(u8, h.name, sf.host.name),
        };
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
            if (@as(u8, @bitCast(p.attrs)) != @as(u8, @bitCast(sp.attrs)) or !std.mem.eql(u8, p.key, sp.key) or !r.holds(p.value, sp.value) or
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
            const was = old.get(sp.key);
            _ = try o.props.add(a, .{
                .key = if (was) |w| w.key else try a.dupe(u8, sp.key),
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
                    .this = try r.value(s.this, null),
                    .name = if (s.name) |n| try a.dupe(u8, n) else null,
                } };
            },
            .native => |n| .{ .native = .{ .f = n.f, .len = n.len, .name = try a.dupe(u8, n.name), .ctor = n.ctor, .data = try r.value(n.data, null) } },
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
                    .function => fs: {
                        var fs: []const *ast.Func = &.{};
                        _ = parse.parseFunction(a, params, text, &d, null, &fs) catch |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => return null,
                        };
                        break :fs fs;
                    },
                    else => (parse.parse(a, text, &d, .{ .strict = c.kind == .strict_eval, .name_funcs = true }) catch |e| switch (e) {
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
        for (0..saved.objects.len) |k| try r.putObject(k);
        for (0..saved.envs.len) |k| try r.putEnv(k);
        it.seed = saved.seed;
    }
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
        error.Throw => error.ScriptError,
        else => |x| x,
    };
    return r.out;
}
