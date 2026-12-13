//! Promise (ES2015 25.4, with the later amendments test262 checks) and
//! the job queue its reactions run from: the jobs run when the script is
//! done (drainJobs, from js.zig), each counted in the step budget, so a
//! script whose jobs keep making jobs stops at the step limit.

const std = @import("std");
const I = @import("interp.zig");
const B = @import("builtins.zig");
const exec = @import("exec.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Err = I.Err;
const Key = I.Key;
const method = B.method;

pub const State = enum { pending, fulfilled, rejected };

pub const Promise = struct {
    state: State = .pending,
    result: Value = .undefined,
    fulfill: std.ArrayList(*Reaction) = .empty,
    reject: std.ArrayList(*Reaction) = .empty,
};

/// A PromiseCapability record.
pub const Capability = struct {
    promise: Value = .undefined,
    resolve: Value = .undefined,
    reject: Value = .undefined,
};

pub const Reaction = struct {
    cap: *Capability,
    fulfill: bool,
    /// Callable, or undefined for the identity (or thrower).
    handler: Value,
};

/// A job: a reaction to run with an argument, or a thenable to resolve
/// a promise with (PromiseResolveThenableJob).
pub const Job = union(enum) {
    reaction: struct { r: *Reaction, arg: Value },
    thenable: struct { promise: *Object, thenable: Value, then: Value },
};

/// The shared alreadyResolved of a promise's resolve functions.
pub const Resolving = struct { promise: *Object, done: bool = false };

/// The state of an element function of Promise.all.
pub const AllElement = struct {
    called: bool = false,
    index: usize,
    all: *AllState,
};

pub const AllState = struct {
    values: std.ArrayList(Value) = .empty,
    remaining: usize = 1,
    cap: *Capability,
};

pub const statics = [_]Native{
    B.protoRef(.promise_proto),
    method("all", all, 1),
    method("race", race, 1),
    method("reject", reject, 1),
    method("resolve", resolve, 1),
    B.species,
};

pub const proto = [_]Native{
    B.ctorRef(.Promise),
    method("then", then, 2),
    method("catch", catch_, 1),
    B.tag("Promise"),
};

// The job queue

fn enqueue(it: *Interp, job: Job) Err!void {
    const pending = it.jobs.items.len - it.job_head;
    if (pending >= it.budget.limits.max_array) return it.throwError(.range_error, "too many pending promise jobs", .{});
    // Reuse the space of the jobs done.
    if (it.job_head > 64 and it.job_head * 2 > it.jobs.items.len) {
        const rest = it.jobs.items[it.job_head..];
        std.mem.copyForwards(Job, it.jobs.items[0..rest.len], rest);
        it.jobs.items.len = rest.len;
        it.job_head = 0;
    }
    try it.jobs.append(it.a, job);
}

/// Run the jobs queued (and those they queue) until none are left. An
/// exception in a job is not the script's (an unhandled rejection is
/// ignored); the limits are.
pub fn drainJobs(it: *Interp) Err!void {
    while (it.job_head < it.jobs.items.len) {
        const job = it.jobs.items[it.job_head];
        it.job_head += 1;
        try it.step(1);
        runJob(it, job) catch |e| switch (e) {
            error.Throw => {},
            else => return e,
        };
    }
    it.jobs.clearRetainingCapacity();
    it.job_head = 0;
}

fn runJob(it: *Interp, job: Job) Err!void {
    switch (job) {
        .reaction => |j| {
            const r = j.r;
            var result: Value = undefined;
            var ok = true;
            if (r.handler == .undefined) {
                result = j.arg;
                ok = r.fulfill;
            } else if (it.call(r.handler, .undefined, &.{j.arg})) |v| {
                result = v;
            } else |e| {
                if (e != error.Throw) return e;
                result = it.thrown;
                ok = false;
            }
            _ = try it.call(if (ok) r.cap.resolve else r.cap.reject, .undefined, &.{result});
        },
        .thenable => |j| {
            const fns = try resolvingFunctions(it, j.promise);
            _ = it.call(j.then, j.thenable, &.{ fns[0], fns[1] }) catch |e| {
                if (e != error.Throw) return e;
                _ = try it.call(fns[1], .undefined, &.{it.thrown});
            };
        },
    }
}

// Promise objects

fn promiseOf(v: Value) ?*Promise {
    if (v == .object and v.object.data == .promise) return v.object.data.promise;
    return null;
}

/// CreateResolvingFunctions: resolve and reject, sharing alreadyResolved.
fn resolvingFunctions(it: *Interp, p: *Object) Err![2]Value {
    const st = try it.a.create(Resolving);
    st.* = .{ .promise = p };
    const res = try it.newNative(resolveFunction, 1, "");
    res.data.func.native.ctx = st;
    const rej = try it.newNative(rejectFunction, 1, "");
    rej.data.func.native.ctx = st;
    return .{ .{ .object = res }, .{ .object = rej } };
}

fn ctxOf(comptime T: type, c: *const Call) *T {
    return @ptrCast(@alignCast(c.callee.data.func.native.ctx.?));
}

pub fn resolveFunction(it: *Interp, c: *const Call) Err!Value {
    const st = ctxOf(Resolving, c);
    if (st.done) return .undefined;
    st.done = true;
    try resolvePromise(it, st.promise, c.arg(0));
    return .undefined;
}

pub fn rejectFunction(it: *Interp, c: *const Call) Err!Value {
    const st = ctxOf(Resolving, c);
    if (st.done) return .undefined;
    st.done = true;
    try settle(it, st.promise.data.promise, .rejected, c.arg(0));
    return .undefined;
}

/// Promise Resolve Functions, after alreadyResolved: fulfil, reject, or
/// queue the thenable's then.
fn resolvePromise(it: *Interp, po: *Object, resolution: Value) Err!void {
    const p = po.data.promise;
    if (resolution == .object and resolution.object == po)
        return settle(it, p, .rejected, .{ .object = try it.makeError(.type_error, "a promise cannot be resolved with itself") });
    if (resolution != .object) return settle(it, p, .fulfilled, resolution);
    const t = it.get(resolution.object, .{ .str = "then" }) catch |e| {
        if (e != error.Throw) return e;
        return settle(it, p, .rejected, it.thrown);
    };
    if (!t.isCallable()) return settle(it, p, .fulfilled, resolution);
    try enqueue(it, .{ .thenable = .{ .promise = po, .thenable = resolution, .then = t } });
}

/// FulfillPromise and RejectPromise: the reactions are queued.
fn settle(it: *Interp, p: *Promise, state: State, v: Value) Err!void {
    if (p.state != .pending) return;
    const list = if (state == .fulfilled) p.fulfill.items else p.reject.items;
    p.state = state;
    p.result = v;
    for (list) |r| try enqueue(it, .{ .reaction = .{ .r = r, .arg = v } });
    p.fulfill = .empty;
    p.reject = .empty;
}

/// Promise(executor).
pub fn construct(it: *Interp, c: *const Call) Err!Value {
    const nt = c.new_target orelse return it.throwError(.type_error, "Promise constructor requires 'new'", .{});
    const executor = c.arg(0);
    if (!executor.isCallable()) return it.throwError(.type_error, "Promise resolver is not a function", .{});
    const o = try it.newObject(try it.protoFromCtor(nt, .promise_proto));
    const p = try it.a.create(Promise);
    p.* = .{};
    o.data = .{ .promise = p };
    const fns = try resolvingFunctions(it, o);
    _ = it.call(executor, .undefined, &fns) catch |e| {
        if (e != error.Throw) return e;
        _ = try it.call(fns[1], .undefined, &.{it.thrown});
    };
    return .{ .object = o };
}

/// NewPromiseCapability(C).
fn newCapability(it: *Interp, c: Value) Err!*Capability {
    if (c != .object or !c.object.isCtor()) return it.throwError(.type_error, "the promise constructor is not a constructor", .{});
    const cap = try it.a.create(Capability);
    cap.* = .{};
    const exe = try it.newNative(capabilityExecutor, 2, "");
    exe.data.func.native.ctx = cap;
    cap.promise = try it.construct(c.object, &.{.{ .object = exe }});
    if (!cap.resolve.isCallable()) return it.throwError(.type_error, "the promise's resolve is not a function", .{});
    if (!cap.reject.isCallable()) return it.throwError(.type_error, "the promise's reject is not a function", .{});
    return cap;
}

/// GetCapabilitiesExecutor Functions.
pub fn capabilityExecutor(it: *Interp, c: *const Call) Err!Value {
    const cap = ctxOf(Capability, c);
    if (cap.resolve != .undefined) return it.throwError(.type_error, "the promise's resolve is already set", .{});
    if (cap.reject != .undefined) return it.throwError(.type_error, "the promise's reject is already set", .{});
    cap.resolve = c.arg(0);
    cap.reject = c.arg(1);
    return .undefined;
}

/// SpeciesConstructor(O, %Promise%).
fn speciesConstructor(it: *Interp, o: *Object) Err!Value {
    const ctor = try it.get(o, .{ .str = "constructor" });
    if (ctor == .undefined) return .{ .object = try it.intrinsic(.Promise) };
    if (ctor != .object) return it.throwError(.type_error, "the constructor of a promise is not an object", .{});
    const s = try it.get(ctor.object, Key.sym(.species));
    if (s == .undefined or s == .null) return .{ .object = try it.intrinsic(.Promise) };
    if (s == .object and s.object.isCtor()) return s;
    return it.throwError(.type_error, "the species of a promise is not a constructor", .{});
}

/// PerformPromiseThen.
fn performThen(it: *Interp, po: *Object, on_fulfilled: Value, on_rejected: Value, cap: *Capability) Err!void {
    const p = po.data.promise;
    const f = try it.a.create(Reaction);
    f.* = .{ .cap = cap, .fulfill = true, .handler = if (on_fulfilled.isCallable()) on_fulfilled else .undefined };
    const r = try it.a.create(Reaction);
    r.* = .{ .cap = cap, .fulfill = false, .handler = if (on_rejected.isCallable()) on_rejected else .undefined };
    switch (p.state) {
        .pending => {
            try p.fulfill.append(it.a, f);
            try p.reject.append(it.a, r);
        },
        .fulfilled => try enqueue(it, .{ .reaction = .{ .r = f, .arg = p.result } }),
        .rejected => try enqueue(it, .{ .reaction = .{ .r = r, .arg = p.result } }),
    }
}

fn then(it: *Interp, c: *const Call) Err!Value {
    if (promiseOf(c.this) == null) return it.throwError(.type_error, "Promise.prototype.then called on a non-promise", .{});
    const ctor = try speciesConstructor(it, c.this.object);
    const cap = try newCapability(it, ctor);
    try performThen(it, c.this.object, c.arg(0), c.arg(1), cap);
    return cap.promise;
}

fn catch_(it: *Interp, c: *const Call) Err!Value {
    const f = try it.getV(c.this, .{ .str = "then" });
    return it.call(f, c.this, &.{ .undefined, c.arg(0) });
}

/// PromiseResolve(C, x).
fn promiseResolve(it: *Interp, ctor: Value, x: Value) Err!Value {
    if (promiseOf(x) != null) {
        const xc = try it.get(x.object, .{ .str = "constructor" });
        if (I.sameValue(xc, ctor)) return x;
    }
    const cap = try newCapability(it, ctor);
    _ = try it.call(cap.resolve, .undefined, &.{x});
    return cap.promise;
}

fn resolve(it: *Interp, c: *const Call) Err!Value {
    if (c.this != .object) return it.throwError(.type_error, "Promise.resolve called on a non-object", .{});
    return promiseResolve(it, c.this, c.arg(0));
}

fn reject(it: *Interp, c: *const Call) Err!Value {
    const cap = try newCapability(it, c.this);
    _ = try it.call(cap.reject, .undefined, &.{c.arg(0)});
    return cap.promise;
}

/// IfAbruptRejectPromise: an exception rejects the capability's promise.
fn rejectWith(it: *Interp, cap: *Capability, e: Err) Err!Value {
    if (e != error.Throw) return e;
    _ = try it.call(cap.reject, .undefined, &.{it.thrown});
    return cap.promise;
}

fn all(it: *Interp, c: *const Call) Err!Value {
    return combine(it, c, true);
}

fn race(it: *Interp, c: *const Call) Err!Value {
    return combine(it, c, false);
}

/// Promise.all and Promise.race: the capability first, then C.resolve,
/// then the iterator; an exception rejects the promise.
fn combine(it: *Interp, c: *const Call, is_all: bool) Err!Value {
    const cap = try newCapability(it, c.this);
    const res = it.get(c.this.object, .{ .str = "resolve" }) catch |e| return rejectWith(it, cap, e);
    if (!res.isCallable()) return rejectWith(it, cap, it.throwError(.type_error, "the resolve of the promise constructor is not a function", .{}));
    var iter = exec.iterate(it, c.arg(0)) catch |e| return rejectWith(it, cap, e);
    const r = (if (is_all) performAll(it, c.this, res, cap, &iter) else performRace(it, c.this, res, cap, &iter)) catch |e|
        return rejectWith(it, cap, iter.closeOn(it, e));
    return r;
}

fn performAll(it: *Interp, ctor: Value, res: Value, cap: *Capability, iter: *exec.Iter) Err!Value {
    const st = try it.a.create(AllState);
    st.* = .{ .cap = cap };
    var index: usize = 0;
    while (try iter.next(it)) |v| {
        if (st.values.items.len >= it.budget.limits.max_array) return it.throwError(.range_error, "too many promises", .{});
        try st.values.append(it.a, .undefined);
        const next = try it.call(res, ctor, &.{v});
        const el = try it.a.create(AllElement);
        el.* = .{ .index = index, .all = st };
        const f = try it.newNative(allElement, 1, "");
        f.data.func.native.ctx = el;
        st.remaining += 1;
        const t = try it.getV(next, .{ .str = "then" });
        _ = try it.call(t, next, &.{ .{ .object = f }, cap.reject });
        index += 1;
    }
    st.remaining -= 1;
    if (st.remaining == 0) _ = try it.call(cap.resolve, .undefined, &.{.{ .object = try it.newArray(st.values.items) }});
    return cap.promise;
}

pub fn allElement(it: *Interp, c: *const Call) Err!Value {
    const el = ctxOf(AllElement, c);
    if (el.called) return .undefined;
    el.called = true;
    const st = el.all;
    st.values.items[el.index] = c.arg(0);
    st.remaining -= 1;
    if (st.remaining == 0) return it.call(st.cap.resolve, .undefined, &.{.{ .object = try it.newArray(st.values.items) }});
    return .undefined;
}

fn performRace(it: *Interp, ctor: Value, res: Value, cap: *Capability, iter: *exec.Iter) Err!Value {
    while (try iter.next(it)) |v| {
        const next = try it.call(res, ctor, &.{v});
        const t = try it.getV(next, .{ .str = "then" });
        _ = try it.call(t, next, &.{ cap.resolve, cap.reject });
    }
    return cap.promise;
}
