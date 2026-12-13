//! Limits for the form script interpreters (FormCalc, JavaScript): a
//! script may only compute, and only so much. Every interpreter step
//! counts against a budget, recursion is bounded both in calls and in
//! native stack, and memory comes from an allocator with a ceiling, so
//! a hostile or broken script stops with an error instead of hanging or
//! exhausting the machine. Scripts get no I/O and no access to anything
//! but the values their host hands them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Limits = struct {
    /// Interpreter steps one script run may take.
    steps_per_run: u64 = 2_000_000,
    /// Steps all runs together may take (one fill or import).
    total_steps: u64 = 50_000_000,
    /// Nested function calls.
    max_calls: u32 = 200,
    /// Native stack one run may use, in bytes. Recursion in the
    /// interpreters is checked against it, whatever the frame sizes of
    /// the build.
    stack_bytes: usize = 1 << 20,
    /// Memory one run may hold, in bytes.
    run_memory: usize = 64 << 20,
    /// Longest string a script may build, in bytes.
    max_string: usize = 1 << 20,
    /// Longest array a script may build in one piece (a literal, the
    /// arguments of a call), and the most elements an array holds in
    /// order; as many again may be set apart (a sparse array).
    max_array: usize = 1 << 20,
};

/// Why a script stopped before finishing, other than an error it raised.
pub const Stop = error{
    /// The step budget ran out (an endless loop, or too much work).
    StepLimit,
    /// Calls or expressions nested too deeply.
    TooDeep,
    /// The memory ceiling was reached.
    OutOfMemory,
};

pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.StepLimit => "the script ran too long (step limit reached)",
        error.TooDeep => "the script nests or recurses too deeply",
        error.OutOfMemory => "the script used too much memory",
        error.TooLong => "a string or array grew too long",
        else => "the script failed",
    };
}

pub const Budget = struct {
    limits: Limits = .{},
    /// Steps taken by the current run and by all runs.
    steps: u64 = 0,
    total: u64 = 0,
    calls: u32 = 0,
    /// Stack address where the current run started (0: not checked).
    stack_base: usize = 0,

    /// Start a run: fresh per-run counters.
    pub fn begin(b: *Budget) void {
        b.steps = 0;
        b.calls = 0;
        var marker: u8 = 0;
        b.stack_base = @intFromPtr(&marker);
        std.mem.doNotOptimizeAway(&marker);
    }

    /// Count `n` steps.
    pub fn step(b: *Budget, n: u64) Stop!void {
        b.steps += n;
        b.total += n;
        if (b.steps > b.limits.steps_per_run or b.total > b.limits.total_steps) return error.StepLimit;
    }

    /// Whether the budget of all runs is spent.
    pub fn exhausted(b: *const Budget) bool {
        return b.total >= b.limits.total_steps;
    }

    /// Check the native stack before recursing.
    pub fn checkStack(b: *const Budget) Stop!void {
        if (b.stack_base == 0) return;
        var marker: u8 = 0;
        const here = @intFromPtr(&marker);
        std.mem.doNotOptimizeAway(&marker);
        // The stack grows down on every supported target.
        const used = if (b.stack_base > here) b.stack_base - here else here - b.stack_base;
        if (used > b.limits.stack_bytes) return error.TooDeep;
    }

    /// Enter a function call.
    pub fn enterCall(b: *Budget) Stop!void {
        if (b.calls >= b.limits.max_calls) return error.TooDeep;
        try b.checkStack();
        b.calls += 1;
    }

    pub fn leaveCall(b: *Budget) void {
        b.calls -|= 1;
    }
};

/// Errors a script run ends with: one it raised or met (`ScriptError`,
/// described in `Diag`), or a limit.
pub const Error = error{ScriptError} || Stop;

/// What went wrong in a script: the message and the line (1-based, 0
/// when unknown).
pub const Diag = struct {
    message: []const u8 = "",
    line: u32 = 0,
};

// The interface between the interpreters and the object model they run
// against (the XFA form, see xfascript.zig). An object of the host is an
// opaque `Ref`; the interpreters hold and pass them, the host gives them
// meaning.

pub const Ref = struct {
    ptr: *anyopaque,
    kind: u8 = 0,

    pub fn eql(x: Ref, y: Ref) bool {
        return x.ptr == y.ptr and x.kind == y.kind;
    }
};

/// A value crossing the interface.
pub const Value = union(enum) {
    undefined,
    null,
    boolean: bool,
    number: f64,
    string: []const u8,
    ref: Ref,
    /// Several objects (`Item[*]`).
    list: []const Ref,
    /// A method of an object, called through Host.call.
    method: struct { obj: Ref, name: []const u8 },
    /// A script object (XFA `<variables><script name=...>`): its source,
    /// which the interpreter of its language runs once per run to make
    /// an object of its variables and functions.
    script: struct { key: *const anyopaque, text: []const u8, javascript: bool },
    /// A script's array, element by element. Only hosts that ask for
    /// them (VTable.structured) are handed arrays and objects; others get
    /// their text, as scripts would print them. Acrobat's methods take
    /// arrays (`setItems`, `resetForm`) and return them (colours).
    array: []const Value,
    /// A script's plain object: its own enumerable properties, in order
    /// (Acrobat's named parameters, `submitForm({cURL: ...})`).
    object: []const Member,
};

/// A property of an object crossing the interface.
pub const Member = struct { key: []const u8, value: Value };

/// An index in a SOM step: none given, `[*]`, `[n]`, `[+n]`/`[-n]`.
pub const Index = union(enum) {
    none,
    all,
    abs: i64,
    rel: i64,
};

/// One step of a SOM expression after the first: `.name[i]`, `.#class[i]`,
/// `..name[i]` or `.*`.
pub const Step = struct {
    kind: Kind = .name,
    name: []const u8 = "",
    index: Index = .none,

    pub const Kind = enum { name, class, descendant, all };
};

pub const Host = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        /// The object the script belongs to (`this`, `$`).
        this: *const fn (ctx: *anyopaque) ?Ref,
        /// A name not otherwise known: the XFA roots (`$form`, `xfa`,
        /// `!` ...), host globals (`util`) and form objects in scope
        /// from `this` (with `index`, inferred when `.none`).
        lookup: *const fn (ctx: *anyopaque, a: Allocator, name: []const u8, index: Index) Error!?Value,
        /// The objects one step leads to from `obj` (possibly none).
        step: *const fn (ctx: *anyopaque, a: Allocator, obj: Ref, s: Step) Error![]const Ref,
        /// A property (or, failing that, a child) of `obj`; null when it
        /// has neither.
        get: *const fn (ctx: *anyopaque, a: Allocator, obj: Ref, name: []const u8) Error!?Value,
        /// Set a property; false when `obj` has no such property.
        set: *const fn (ctx: *anyopaque, a: Allocator, obj: Ref, name: []const u8, v: Value) Error!bool,
        /// The value of an object used as a value (a field's rawValue);
        /// null when it has none.
        value: *const fn (ctx: *anyopaque, a: Allocator, obj: Ref) Error!?Value,
        /// Assign to an object (a field's rawValue); false when it holds
        /// no value.
        assign: *const fn (ctx: *anyopaque, a: Allocator, obj: Ref, v: Value) Error!bool,
        /// Call a method of `obj`; null when it has no such method.
        call: *const fn (ctx: *anyopaque, a: Allocator, obj: Ref, name: []const u8, args: []const Value) Error!?Value,
        /// Current time, milliseconds since 1970-01-01 UTC.
        now: *const fn (ctx: *anyopaque) i64,
        /// Where the host reports why it raised error.ScriptError.
        diag: *const fn (ctx: *anyopaque) *Diag,
        /// A message for the user from a script (an alert, a message
        /// box, console output): recorded, never shown.
        note: *const fn (ctx: *anyopaque, text: []const u8) void,
        /// Hand the host a script's arrays and plain objects as
        /// Value.array and Value.object instead of their text.
        structured: bool = false,
    };

    pub fn this(h: Host) ?Ref {
        return h.vt.this(h.ctx);
    }
    pub fn lookup(h: Host, a: Allocator, name: []const u8, index: Index) Error!?Value {
        return h.vt.lookup(h.ctx, a, name, index);
    }
    pub fn step(h: Host, a: Allocator, obj: Ref, s: Step) Error![]const Ref {
        return h.vt.step(h.ctx, a, obj, s);
    }
    pub fn get(h: Host, a: Allocator, obj: Ref, name: []const u8) Error!?Value {
        return h.vt.get(h.ctx, a, obj, name);
    }
    pub fn set(h: Host, a: Allocator, obj: Ref, name: []const u8, v: Value) Error!bool {
        return h.vt.set(h.ctx, a, obj, name, v);
    }
    pub fn value(h: Host, a: Allocator, obj: Ref) Error!?Value {
        return h.vt.value(h.ctx, a, obj);
    }
    pub fn assign(h: Host, a: Allocator, obj: Ref, v: Value) Error!bool {
        return h.vt.assign(h.ctx, a, obj, v);
    }
    pub fn call(h: Host, a: Allocator, obj: Ref, name: []const u8, args: []const Value) Error!?Value {
        return h.vt.call(h.ctx, a, obj, name, args);
    }
    pub fn now(h: Host) i64 {
        return h.vt.now(h.ctx);
    }
    pub fn diag(h: Host) *Diag {
        return h.vt.diag(h.ctx);
    }
    pub fn note(h: Host, text: []const u8) void {
        h.vt.note(h.ctx, text);
    }
};

/// A host with no objects, for scripts that only compute (and tests).
pub const NullHost = struct {
    d: Diag = .{},
    time: i64 = 0,
    /// The last note.
    last_note: []const u8 = "",

    pub fn host(self: *NullHost) Host {
        return .{ .ctx = self, .vt = &vt };
    }

    pub const vt: Host.VTable = .{
        .this = struct {
            fn f(_: *anyopaque) ?Ref {
                return null;
            }
        }.f,
        .lookup = struct {
            fn f(_: *anyopaque, _: Allocator, _: []const u8, _: Index) Error!?Value {
                return null;
            }
        }.f,
        .step = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref, _: Step) Error![]const Ref {
                return &.{};
            }
        }.f,
        .get = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref, _: []const u8) Error!?Value {
                return null;
            }
        }.f,
        .set = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref, _: []const u8, _: Value) Error!bool {
                return false;
            }
        }.f,
        .value = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref) Error!?Value {
                return null;
            }
        }.f,
        .assign = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref, _: Value) Error!bool {
                return false;
            }
        }.f,
        .call = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref, _: []const u8, _: []const Value) Error!?Value {
                return null;
            }
        }.f,
        .now = struct {
            fn f(ctx: *anyopaque) i64 {
                const self: *NullHost = @ptrCast(@alignCast(ctx));
                return self.time;
            }
        }.f,
        .diag = struct {
            fn f(ctx: *anyopaque) *Diag {
                const self: *NullHost = @ptrCast(@alignCast(ctx));
                return &self.d;
            }
        }.f,
        .note = struct {
            fn f(ctx: *anyopaque, text: []const u8) void {
                const self: *NullHost = @ptrCast(@alignCast(ctx));
                self.last_note = text;
            }
        }.f,
    };
};

/// An allocator that fails once `limit` bytes are outstanding.
pub const LimitedAllocator = struct {
    backing: Allocator,
    limit: usize,
    used: usize = 0,

    pub fn init(backing: Allocator, limit: usize) LimitedAllocator {
        return .{ .backing = backing, .limit = limit };
    }

    pub fn allocator(self: *LimitedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn fits(self: *LimitedAllocator, more: usize) bool {
        return more <= self.limit and self.used <= self.limit - more;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (!self.fits(len)) return null;
        const p = self.backing.rawAlloc(len, alignment, ret) orelse return null;
        self.used += len;
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret: usize) bool {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.fits(new_len - memory.len)) return false;
        if (!self.backing.rawResize(memory, alignment, new_len, ret)) return false;
        self.used = self.used - memory.len + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.fits(new_len - memory.len)) return null;
        const p = self.backing.rawRemap(memory, alignment, new_len, ret) orelse return null;
        self.used = self.used - memory.len + new_len;
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret: usize) void {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret);
        self.used -= memory.len;
    }
};

test "budget stops runaway work" {
    var b: Budget = .{ .limits = .{ .steps_per_run = 10, .total_steps = 15 } };
    b.begin();
    try b.step(10);
    try std.testing.expectError(error.StepLimit, b.step(1));
    b.begin();
    try b.step(4);
    try std.testing.expectError(error.StepLimit, b.step(1));
    try std.testing.expect(b.exhausted());
}

test "limited allocator" {
    var la: LimitedAllocator = .init(std.testing.allocator, 100);
    const a = la.allocator();
    const x = try a.alloc(u8, 60);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 41));
    a.free(x);
    const y = try a.alloc(u8, 100);
    a.free(y);
    try std.testing.expectEqual(@as(usize, 0), la.used);
}

test "stack check" {
    var b: Budget = .{ .limits = .{ .stack_bytes = 4096 } };
    b.begin();
    try b.checkStack();
    try std.testing.expectError(error.TooDeep, deep(&b, 0));
}

fn deep(b: *const Budget, n: usize) Stop!void {
    var pad: [256]u8 = undefined;
    pad[n % 256] = @truncate(n);
    std.mem.doNotOptimizeAway(&pad);
    try b.checkStack();
    if (n > 100_000) return;
    return deep(b, n + 1);
}
