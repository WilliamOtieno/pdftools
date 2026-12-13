//! PDF functions (ISO 32000-1 §7.10): type 0 (sampled), 2 (exponential
//! interpolation), 3 (stitching) and 4 (PostScript calculator).
//!
//! `load` builds a function from a dictionary or stream; arrays of
//! single-output functions (as allowed for shadings and tint transforms)
//! are combined into one function with several outputs. Everything is
//! allocated from the arena passed in. A function object used several
//! times in one function (stitching functions listing the same function)
//! is loaded once, and with a `Cache` once for all the loads sharing it.
//! Sampled functions hold at most max_samples values, and no more than
//! their data holds; `Function.cost` estimates the work of one evaluation,
//! for callers that budget it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("../document.zig");
const Document = document.Document;
const object = @import("../object.zig");
const Object = object.Object;
const Dict = object.Dict;

pub const max_io = 32;

/// Most sample values (samples times outputs) of a sampled function: 32
/// MiB of them. Tables of real files are far smaller (a 33x33x33 grid of 4
/// outputs is 144k).
pub const max_samples = 1 << 22;

pub const Error = error{InvalidFunction} || document.Error;

/// Functions already loaded, by object number, kept in `arena` (which
/// outlives everything that uses the cache). Failures are remembered too.
/// Only indirect objects are cached: direct ones may be parsed from a
/// content stream, in memory freed with its page.
pub const Cache = struct {
    arena: Allocator,
    map: std.AutoHashMapUnmanaged(usize, Error!*const Function) = .empty,
};

pub const Function = struct {
    n_in: usize,
    n_out: usize,
    domain: [][2]f64,
    range: ?[][2]f64 = null,
    kind: Kind,
    /// Work of one evaluation, in units of about one pixel painted
    /// (PostScript instructions, sample corners, sub-functions).
    cost: u64 = 1,

    const Kind = union(enum) {
        sampled: Sampled,
        exponential: Exponential,
        stitching: Stitching,
        postscript: PostScript,
        /// Several single-output functions side by side.
        array: []*const Function,
    };

    /// Evaluate: `in` has n_in values, `out` receives n_out values.
    pub fn eval(f: *const Function, in: []const f64, out: []f64) void {
        var x: [max_io]f64 = undefined;
        const n = @min(f.n_in, max_io);
        for (0..n) |i| {
            const v = if (i < in.len) in[i] else 0;
            const d = f.domain[i];
            x[i] = std.math.clamp(if (std.math.isNan(v)) d[0] else v, @min(d[0], d[1]), @max(d[0], d[1]));
        }
        switch (f.kind) {
            .sampled => |*s| s.eval(f, x[0..n], out),
            .exponential => |*e| e.eval(x[0], out),
            .stitching => |*s| s.eval(x[0], out),
            .postscript => |*p| p.eval(x[0..n], out[0..@min(out.len, f.n_out)]),
            .array => |fs| for (fs, 0..) |sub, i| {
                if (i >= out.len) break;
                var o: [max_io]f64 = undefined;
                sub.eval(x[0..n], o[0..@max(1, sub.n_out)]);
                out[i] = o[0];
            },
        }
        if (f.range) |r| {
            for (0..@min(f.n_out, r.len, out.len)) |i| {
                out[i] = std.math.clamp(if (std.math.isNan(out[i])) r[i][0] else out[i], @min(r[i][0], r[i][1]), @max(r[i][0], r[i][1]));
            }
        }
    }
};

const Sampled = struct {
    size: []u32,
    bps: u32,
    encode: [][2]f64,
    decode: [][2]f64,
    samples: []const f64,

    fn eval(s: *const Sampled, f: *const Function, x: []const f64, out: []f64) void {
        const m = x.len;
        const n = f.n_out;
        // Map inputs to sample coordinates.
        var e: [max_io]f64 = undefined;
        var lo: [max_io]usize = undefined;
        var frac: [max_io]f64 = undefined;
        for (0..m) |i| {
            const d = f.domain[i];
            const enc = s.encode[i];
            const span = d[1] - d[0];
            var v = if (span == 0) enc[0] else enc[0] + (x[i] - d[0]) * (enc[1] - enc[0]) / span;
            const max_idx: f64 = @floatFromInt(s.size[i] - 1);
            v = std.math.clamp(v, 0, max_idx);
            e[i] = v;
            const l = @floor(v);
            lo[i] = @intFromFloat(@min(l, @max(0, max_idx - 1)));
            frac[i] = v - @as(f64, @floatFromInt(lo[i]));
            if (s.size[i] == 1) {
                lo[i] = 0;
                frac[i] = 0;
            }
        }
        // Multilinear interpolation over the 2^m corners (m is small).
        const corners: usize = if (m <= 8) @as(usize, 1) << @intCast(m) else 1;
        for (0..@min(n, out.len)) |j| {
            var acc: f64 = 0;
            for (0..corners) |c| {
                var w: f64 = 1;
                var idx: usize = 0;
                var stride: usize = 1;
                for (0..m) |i| {
                    const bit = (c >> @intCast(i)) & 1;
                    const pos = @min(lo[i] + bit, s.size[i] - 1);
                    w *= if (bit == 1) frac[i] else 1 - frac[i];
                    idx += pos * stride;
                    stride *= s.size[i];
                }
                if (w == 0) continue;
                const k = idx * n + j;
                const v = if (k < s.samples.len) s.samples[k] else 0;
                acc += w * v;
            }
            const dec = s.decode[j];
            const maxv: f64 = @floatFromInt((@as(u64, 1) << @intCast(s.bps)) - 1);
            out[j] = dec[0] + acc * (dec[1] - dec[0]) / maxv;
        }
    }
};

const Exponential = struct {
    c0: []f64,
    c1: []f64,
    n: f64,

    fn eval(e: *const Exponential, x: f64, out: []f64) void {
        const p = if (e.n == 1) x else std.math.pow(f64, x, e.n);
        for (0..@min(e.c0.len, out.len)) |i| out[i] = e.c0[i] + p * (e.c1[i] - e.c0[i]);
    }
};

const Stitching = struct {
    funcs: []*const Function,
    bounds: []f64,
    encode: [][2]f64,
    d0: f64,
    d1: f64,

    fn eval(s: *const Stitching, x: f64, out: []f64) void {
        const k = s.funcs.len;
        var i: usize = 0;
        while (i < s.bounds.len and x >= s.bounds[i]) : (i += 1) {}
        if (i >= k) i = k - 1;
        const lo = if (i == 0) s.d0 else s.bounds[i - 1];
        const hi = if (i == k - 1) s.d1 else s.bounds[i];
        const enc = s.encode[i];
        const t = if (hi == lo) enc[0] else enc[0] + (x - lo) * (enc[1] - enc[0]) / (hi - lo);
        s.funcs[i].eval(&.{t}, out);
    }
};

// PostScript calculator

const PsOp = enum(u8) {
    abs,
    add,
    atan,
    ceiling,
    cos,
    cvi,
    cvr,
    div,
    exp,
    floor,
    idiv,
    ln,
    log,
    mod,
    mul,
    neg,
    round,
    sin,
    sqrt,
    sub,
    truncate,
    @"and",
    bitshift,
    eq,
    false,
    ge,
    gt,
    le,
    lt,
    ne,
    not,
    @"or",
    true,
    xor,
    copy,
    dup,
    exch,
    index,
    pop,
    roll,
    // Control: operands index into the code array.
    @"if",
    ifelse,
};

const PsInstr = union(enum) {
    num: f64,
    op: PsOp,
    /// Conditional: skip forward unless the popped boolean is true. Then
    /// branch: jump forward unconditionally.
    jump_if_false: u32,
    jump: u32,
};

const PsVal = union(enum) {
    num: f64,
    boolean: bool,

    fn toNum(v: PsVal) f64 {
        return switch (v) {
            .num => |n| n,
            .boolean => |b| if (b) 1 else 0,
        };
    }

    fn toBool(v: PsVal) bool {
        return switch (v) {
            .num => |n| n != 0,
            .boolean => |x| x,
        };
    }
};

/// Instructions one evaluation of a PostScript calculator function runs
/// at most.
const max_ps_steps = 100_000;

const PostScript = struct {
    code: []const PsInstr,

    fn eval(p: *const PostScript, in: []const f64, out: []f64) void {
        var stack: [100]PsVal = undefined;
        var sp: usize = 0;
        for (in) |v| {
            if (sp >= stack.len) break;
            stack[sp] = .{ .num = v };
            sp += 1;
        }
        var pc: usize = 0;
        var steps: usize = 0;
        while (pc < p.code.len) : (steps += 1) {
            if (steps > max_ps_steps) break;
            const ins = p.code[pc];
            pc += 1;
            switch (ins) {
                .num => |v| {
                    if (sp >= stack.len) break;
                    stack[sp] = .{ .num = v };
                    sp += 1;
                },
                .jump => |t| pc = t,
                .jump_if_false => |t| {
                    if (sp == 0) break;
                    sp -= 1;
                    if (!stack[sp].toBool()) pc = t;
                },
                .op => |op| {
                    if (!psOp(op, &stack, &sp)) break;
                },
            }
        }
        // Results are the top n_out values, bottom first.
        const n = out.len;
        for (0..n) |i| {
            out[i] = if (sp + i >= n) stack[sp + i - n].toNum() else 0;
            if (!std.math.isFinite(out[i])) out[i] = 0;
        }
    }
};

fn psOp(op: PsOp, st: *[100]PsVal, sp: *usize) bool {
    const S = struct {
        fn pop(s: *[100]PsVal, p: *usize) ?PsVal {
            if (p.* == 0) return null;
            p.* -= 1;
            return s[p.*];
        }
        fn push(s: *[100]PsVal, p: *usize, v: PsVal) bool {
            if (p.* >= s.len) return false;
            s[p.*] = v;
            p.* += 1;
            return true;
        }
    };
    const pop = S.pop;
    const push = S.push;
    switch (op) {
        .true => return push(st, sp, .{ .boolean = true }),
        .false => return push(st, sp, .{ .boolean = false }),
        .abs, .ceiling, .cos, .cvi, .cvr, .floor, .ln, .log, .neg, .round, .sin, .sqrt, .truncate, .not => {
            const a = pop(st, sp) orelse return false;
            const x = a.toNum();
            const r: PsVal = switch (op) {
                .abs => .{ .num = @abs(x) },
                .ceiling => .{ .num = @ceil(x) },
                .cos => .{ .num = @cos(x * std.math.pi / 180) },
                .sin => .{ .num = @sin(x * std.math.pi / 180) },
                .cvi, .truncate => .{ .num = @trunc(x) },
                .cvr => .{ .num = x },
                .floor => .{ .num = @floor(x) },
                .ln => .{ .num = if (x > 0) @log(x) else 0 },
                .log => .{ .num = if (x > 0) std.math.log10(x) else 0 },
                .neg => .{ .num = -x },
                .round => .{ .num = @floor(x + 0.5) },
                .sqrt => .{ .num = if (x >= 0) @sqrt(x) else 0 },
                .not => switch (a) {
                    .boolean => |bv| .{ .boolean = !bv },
                    .num => |n| .{ .num = @floatFromInt(~@as(i64, @intFromFloat(std.math.clamp(n, -1e15, 1e15)))) },
                },
                else => unreachable,
            };
            return push(st, sp, r);
        },
        .add, .sub, .mul, .div, .idiv, .mod, .atan, .exp, .@"and", .@"or", .xor, .bitshift, .eq, .ne, .gt, .ge, .lt, .le => {
            const bv = pop(st, sp) orelse return false;
            const av = pop(st, sp) orelse return false;
            const a = av.toNum();
            const b = bv.toNum();
            const ai: i64 = @intFromFloat(std.math.clamp(a, -1e15, 1e15));
            const bi: i64 = @intFromFloat(std.math.clamp(b, -1e15, 1e15));
            const r: PsVal = switch (op) {
                .add => .{ .num = a + b },
                .sub => .{ .num = a - b },
                .mul => .{ .num = a * b },
                .div => .{ .num = if (b != 0) a / b else 0 },
                .idiv => .{ .num = if (bi != 0) @floatFromInt(@divTrunc(ai, bi)) else 0 },
                .mod => .{ .num = if (bi != 0) @floatFromInt(@rem(ai, bi)) else 0 },
                .atan => blk: {
                    var deg = std.math.atan2(a, b) * 180 / std.math.pi;
                    if (deg < 0) deg += 360;
                    break :blk .{ .num = deg };
                },
                .exp => .{ .num = std.math.pow(f64, a, b) },
                .@"and" => if (av == .boolean and bv == .boolean) .{ .boolean = av.boolean and bv.boolean } else .{ .num = @floatFromInt(ai & bi) },
                .@"or" => if (av == .boolean and bv == .boolean) .{ .boolean = av.boolean or bv.boolean } else .{ .num = @floatFromInt(ai | bi) },
                .xor => if (av == .boolean and bv == .boolean) .{ .boolean = av.boolean != bv.boolean } else .{ .num = @floatFromInt(ai ^ bi) },
                .bitshift => .{ .num = @floatFromInt(if (bi >= 0) (if (bi < 63) ai << @intCast(bi) else 0) else (if (bi > -63) ai >> @intCast(-bi) else 0)) },
                .eq => .{ .boolean = a == b },
                .ne => .{ .boolean = a != b },
                .gt => .{ .boolean = a > b },
                .ge => .{ .boolean = a >= b },
                .lt => .{ .boolean = a < b },
                .le => .{ .boolean = a <= b },
                else => unreachable,
            };
            return push(st, sp, r);
        },
        .dup => {
            if (sp.* == 0) return false;
            return push(st, sp, st[sp.* - 1]);
        },
        .pop => return pop(st, sp) != null,
        .exch => {
            if (sp.* < 2) return false;
            std.mem.swap(PsVal, &st[sp.* - 1], &st[sp.* - 2]);
            return true;
        },
        .copy => {
            const n_v = pop(st, sp) orelse return false;
            const n: usize = @intFromFloat(std.math.clamp(n_v.toNum(), 0, 100));
            if (n > sp.* or sp.* + n > st.len) return false;
            for (0..n) |i| st[sp.* + i] = st[sp.* - n + i];
            sp.* += n;
            return true;
        },
        .index => {
            const n_v = pop(st, sp) orelse return false;
            const n: usize = @intFromFloat(std.math.clamp(n_v.toNum(), 0, 100));
            if (n >= sp.*) return false;
            return push(st, sp, st[sp.* - 1 - n]);
        },
        .roll => {
            const j_v = pop(st, sp) orelse return false;
            const n_v = pop(st, sp) orelse return false;
            const n: usize = @intFromFloat(std.math.clamp(n_v.toNum(), 0, 100));
            if (n == 0 or n > sp.*) return n == 0;
            const j_i: i64 = @intFromFloat(std.math.clamp(j_v.toNum(), -1e6, 1e6));
            const j: usize = @intCast(@mod(j_i, @as(i64, @intCast(n))));
            std.mem.rotate(PsVal, st[sp.* - n .. sp.*], n - j);
            return true;
        },
        .@"if", .ifelse => return false,
    }
}

/// Compile a PostScript calculator program `{ ... }`.
fn compilePs(arena: Allocator, src: []const u8) Error![]const PsInstr {
    var code: std.ArrayList(PsInstr) = .empty;
    var pos: usize = 0;
    // Skip to the opening brace.
    while (pos < src.len and src[pos] != '{') pos += 1;
    if (pos >= src.len) return error.InvalidFunction;
    pos += 1;
    try compileBlock(arena, src, &pos, &code, 0);
    return code.toOwnedSlice(arena);
}

/// Compiles a block body up to its closing brace. Blocks followed by `if`
/// or `ifelse` become conditional jumps.
fn compileBlock(arena: Allocator, src: []const u8, pos: *usize, code: *std.ArrayList(PsInstr), depth: usize) Error!void {
    if (depth > 32) return error.InvalidFunction;
    while (true) {
        skipWs(src, pos);
        if (pos.* >= src.len) return; // unterminated: accept what we have
        const c = src[pos.*];
        if (c == '}') {
            pos.* += 1;
            return;
        }
        if (c == '{') {
            // Nested procedure(s): compile into temporary lists, then emit
            // according to the operator that follows.
            pos.* += 1;
            var a: std.ArrayList(PsInstr) = .empty;
            try compileBlock(arena, src, pos, &a, depth + 1);
            skipWs(src, pos);
            var b: ?std.ArrayList(PsInstr) = null;
            if (pos.* < src.len and src[pos.*] == '{') {
                pos.* += 1;
                var bl: std.ArrayList(PsInstr) = .empty;
                try compileBlock(arena, src, pos, &bl, depth + 1);
                b = bl;
                skipWs(src, pos);
            }
            const word = readWord(src, pos);
            const base: u32 = @intCast(code.items.len);
            if (std.mem.eql(u8, word, "if") and b == null) {
                try code.append(arena, .{ .jump_if_false = 0 });
                try appendShifted(arena, code, a.items, base + 1);
                code.items[base] = .{ .jump_if_false = @intCast(code.items.len) };
            } else if (std.mem.eql(u8, word, "ifelse") and b != null) {
                try code.append(arena, .{ .jump_if_false = 0 });
                try appendShifted(arena, code, a.items, base + 1);
                const jmp: u32 = @intCast(code.items.len);
                try code.append(arena, .{ .jump = 0 });
                code.items[base] = .{ .jump_if_false = @intCast(code.items.len) };
                try appendShifted(arena, code, b.?.items, @intCast(code.items.len));
                code.items[jmp] = .{ .jump = @intCast(code.items.len) };
            } else return error.InvalidFunction;
            continue;
        }
        const word = readWord(src, pos);
        if (word.len == 0) {
            pos.* += 1; // stray delimiter
            continue;
        }
        if (std.fmt.parseFloat(f64, word)) |v| {
            try code.append(arena, .{ .num = v });
        } else |_| {
            const op = std.meta.stringToEnum(PsOp, word) orelse return error.InvalidFunction;
            try code.append(arena, .{ .op = op });
        }
        if (code.items.len > 100_000) return error.InvalidFunction;
    }
}

/// Append `items` (compiled with jump targets relative to 0) at `base`.
fn appendShifted(arena: Allocator, code: *std.ArrayList(PsInstr), items: []const PsInstr, base: u32) Error!void {
    for (items) |it| {
        try code.append(arena, switch (it) {
            .jump => |t| .{ .jump = t + base },
            .jump_if_false => |t| .{ .jump_if_false = t + base },
            else => it,
        });
    }
}

fn skipWs(src: []const u8, pos: *usize) void {
    while (pos.* < src.len) {
        const c = src[pos.*];
        if (c == '%') {
            while (pos.* < src.len and src[pos.*] != '\n' and src[pos.*] != '\r') pos.* += 1;
        } else if (object.isWhitespace(c)) {
            pos.* += 1;
        } else break;
    }
}

fn readWord(src: []const u8, pos: *usize) []const u8 {
    const start = pos.*;
    while (pos.* < src.len) {
        const c = src[pos.*];
        if (object.isWhitespace(c) or c == '{' or c == '}' or c == '%') break;
        pos.* += 1;
    }
    return src[start..pos.*];
}

// Loading

fn numArray(doc: *Document, arena: Allocator, o: ?Object) Error!?[]f64 {
    const v = o orelse return null;
    const arr = (try doc.resolve(v)).asArray() orelse return null;
    const out = try arena.alloc(f64, arr.items.len);
    for (arr.items, 0..) |it, i| out[i] = (try doc.resolve(it)).asNumber() orelse 0;
    return out;
}

fn pairs(arena: Allocator, v: []const f64) Error![][2]f64 {
    const out = try arena.alloc([2]f64, v.len / 2);
    for (out, 0..) |*p, i| p.* = .{ v[2 * i], v[2 * i + 1] };
    return out;
}

/// Load a function, or an array of single-output functions.
pub fn load(doc: *Document, arena: Allocator, o: Object) Error!*const Function {
    return loadCached(doc, arena, o, null);
}

/// `load` through `cache` when there is one: an indirect function object
/// is loaded once (into the cache's arena) however often it is asked for.
pub fn loadCached(doc: *Document, arena: Allocator, o: Object, cache: ?*Cache) Error!*const Function {
    if (cache) |c| if (o == .ref) {
        if (c.map.get(o.ref.num)) |res| return res;
        var memo: Memo = .{ .arena = c.arena };
        const res = loadDepth(doc, &memo, o, 0);
        if (res) |_| {} else |err| if (err == error.OutOfMemory) return err;
        try c.map.put(c.arena, o.ref.num, res);
        return res;
    };
    var memo: Memo = .{ .arena = arena };
    return loadDepth(doc, &memo, o, 0);
}

/// The functions of one load, by object: a stitching function listing the
/// same function many times (at each of several levels) loads it once.
const Memo = struct {
    arena: Allocator,
    map: std.AutoHashMapUnmanaged(usize, *const Function) = .empty,
};

/// What identifies a function object: the address of its dictionary,
/// stream or array.
fn objectKey(v: Object) ?usize {
    return switch (v) {
        .dict => |d| @intFromPtr(d),
        .stream => |st| @intFromPtr(st),
        .array => |a| @intFromPtr(a),
        else => null,
    };
}

fn loadDepth(doc: *Document, memo: *Memo, o: Object, depth: usize) Error!*const Function {
    if (depth > 8) return error.InvalidFunction;
    const v = try doc.resolve(o);
    const key = objectKey(v) orelse return error.InvalidFunction;
    if (memo.map.get(key)) |f| return f;
    const f = try loadNew(doc, memo, v, depth);
    try memo.map.put(memo.arena, key, f);
    return f;
}

fn loadNew(doc: *Document, memo: *Memo, v: Object, depth: usize) Error!*const Function {
    const arena = memo.arena;
    if (v.asArray()) |arr| {
        // Arrays of functions are for the outermost function only: nested,
        // each evaluation would evaluate all of their members, level after
        // level.
        if (depth > 0) return error.InvalidFunction;
        if (arr.items.len == 0 or arr.items.len > max_io) return error.InvalidFunction;
        const fs = try arena.alloc(*const Function, arr.items.len);
        var cost: u64 = 0;
        for (arr.items, 0..) |it, i| {
            fs[i] = try loadDepth(doc, memo, it, depth + 1);
            cost +|= fs[i].cost;
        }
        const f = try arena.create(Function);
        f.* = .{ .n_in = fs[0].n_in, .n_out = fs.len, .domain = @constCast(fs[0].domain), .kind = .{ .array = fs }, .cost = cost };
        return f;
    }
    const d = v.asDict() orelse return error.InvalidFunction;
    const ftype = (try doc.getInt(d, "FunctionType")) orelse return error.InvalidFunction;
    const dom_raw = (try numArray(doc, arena, d.get("Domain"))) orelse &[_]f64{ 0, 1 };
    if (dom_raw.len < 2 or dom_raw.len / 2 > max_io) return error.InvalidFunction;
    const domain = try pairs(arena, dom_raw);
    const range: ?[][2]f64 = if (try numArray(doc, arena, d.get("Range"))) |r| (if (r.len >= 2) try pairs(arena, r) else null) else null;
    const f = try arena.create(Function);
    f.* = .{ .n_in = domain.len, .n_out = if (range) |r| r.len else 0, .domain = domain, .range = range, .kind = undefined };
    if (f.n_out > max_io) return error.InvalidFunction;
    switch (ftype) {
        0 => {
            const s = v.asStream() orelse return error.InvalidFunction;
            const r = range orelse return error.InvalidFunction;
            const size_raw = (try numArray(doc, arena, d.get("Size"))) orelse return error.InvalidFunction;
            if (size_raw.len < f.n_in) return error.InvalidFunction;
            const size = try arena.alloc(u32, f.n_in);
            var total: u64 = r.len;
            for (size, 0..) |*sz, i| {
                const n = size_raw[i];
                if (!(n >= 1 and n <= 1 << 16)) return error.InvalidFunction;
                sz.* = @intFromFloat(n);
                total *= sz.*;
                if (total > max_samples) return error.InvalidFunction;
            }
            const bps_i = (try doc.getInt(d, "BitsPerSample")) orelse return error.InvalidFunction;
            const bps: u32 = switch (bps_i) {
                1, 2, 4, 8, 12, 16, 24, 32 => @intCast(bps_i),
                else => return error.InvalidFunction,
            };
            const enc_raw = (try numArray(doc, arena, d.get("Encode")));
            var encode = try arena.alloc([2]f64, f.n_in);
            for (encode, 0..) |*e, i| {
                e.* = if (enc_raw) |er| (if (er.len >= 2 * i + 2) .{ er[2 * i], er[2 * i + 1] } else .{ 0, @floatFromInt(size[i] - 1) }) else .{ 0, @floatFromInt(size[i] - 1) };
            }
            const dec_raw = try numArray(doc, arena, d.get("Decode"));
            var decode = try arena.alloc([2]f64, r.len);
            for (decode, 0..) |*e, i| {
                e.* = if (dec_raw) |dr| (if (dr.len >= 2 * i + 2) .{ dr[2 * i], dr[2 * i + 1] } else r[i]) else r[i];
            }
            const data = doc.decodeStream(s) catch return error.InvalidFunction;
            // Samples past the end of the data are 0 (see Sampled.eval):
            // only those the data holds are stored.
            const count = @min(total, @as(u64, data.len) * 8 / bps);
            const samples = try arena.alloc(f64, @intCast(count));
            var bit: u64 = 0;
            for (samples) |*smp| {
                smp.* = @floatFromInt(readBits(data, bit, bps));
                bit += bps;
            }
            f.kind = .{ .sampled = .{ .size = size, .bps = bps, .encode = encode, .decode = decode, .samples = samples } };
            const corners: u64 = if (f.n_in <= 8) @as(u64, 1) << @intCast(f.n_in) else 1;
            f.cost = 1 + corners * r.len;
            _ = &encode;
            _ = &decode;
        },
        2 => {
            const c0 = (try numArray(doc, arena, d.get("C0"))) orelse try arena.dupe(f64, &.{0});
            const c1 = (try numArray(doc, arena, d.get("C1"))) orelse try arena.dupe(f64, &.{1});
            if (c0.len != c1.len or c0.len == 0 or c0.len > max_io) return error.InvalidFunction;
            const n = (try doc.getNumber(d, "N")) orelse 1;
            f.n_out = c0.len;
            f.kind = .{ .exponential = .{ .c0 = c0, .c1 = c1, .n = n } };
            f.cost = 1 + c0.len;
        },
        3 => {
            const farr = (try doc.getArray(d, "Functions")) orelse return error.InvalidFunction;
            const k = farr.items.len;
            if (k == 0 or k > 1024) return error.InvalidFunction;
            const funcs = try arena.alloc(*const Function, k);
            var sub_cost: u64 = 0;
            for (farr.items, 0..) |it, i| {
                funcs[i] = try loadDepth(doc, memo, it, depth + 1);
                sub_cost = @max(sub_cost, funcs[i].cost);
            }
            // One sub-function is evaluated, after a search of the bounds.
            f.cost = 1 + k / 8 + sub_cost;
            const bounds = (try numArray(doc, arena, d.get("Bounds"))) orelse try arena.alloc(f64, 0);
            if (bounds.len + 1 != k) return error.InvalidFunction;
            const enc_raw = (try numArray(doc, arena, d.get("Encode"))) orelse return error.InvalidFunction;
            if (enc_raw.len < 2 * k) return error.InvalidFunction;
            f.n_out = if (range) |r| r.len else funcs[0].n_out;
            f.kind = .{ .stitching = .{ .funcs = funcs, .bounds = bounds, .encode = try pairs(arena, enc_raw[0 .. 2 * k]), .d0 = domain[0][0], .d1 = domain[0][1] } };
        },
        4 => {
            const s = v.asStream() orelse return error.InvalidFunction;
            if (range == null) return error.InvalidFunction;
            const data = doc.decodeStream(s) catch return error.InvalidFunction;
            const code = try compilePs(arena, data);
            f.kind = .{ .postscript = .{ .code = code } };
            // Jumps only go forward: each instruction runs once at most.
            f.cost = 1 + 2 * @as(u64, @min(code.len, max_ps_steps));
        },
        else => return error.InvalidFunction,
    }
    if (f.n_out == 0 or f.n_out > max_io) return error.InvalidFunction;
    return f;
}

fn readBits(data: []const u8, bit: u64, n: u32) u64 {
    var v: u64 = 0;
    var b = bit;
    var left = n;
    while (left > 0) {
        const byte_i = b / 8;
        if (byte_i >= data.len) return v << @intCast(left);
        const off: u3 = @intCast(b % 8);
        const avail: u32 = 8 - @as(u32, off);
        const take = @min(avail, left);
        const byte = data[@intCast(byte_i)];
        const bits = (byte >> @intCast(avail - take)) & @as(u8, @intCast((@as(u16, 1) << @intCast(take)) - 1));
        v = (v << @intCast(take)) | bits;
        left -= take;
        b += take;
    }
    return v;
}

const testing = std.testing;

fn testDoc(gpa: Allocator, objs: []const []const u8) !*Document {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "%PDF-1.7\n");
    var offsets: std.ArrayList(usize) = .empty;
    defer offsets.deinit(gpa);
    const all = [_][]const u8{ "<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Kids[]/Count 0>>" };
    var n: usize = 1;
    for (all ++ [_][]const u8{}) |o| {
        try offsets.append(gpa, buf.items.len);
        try buf.print(gpa, "{d} 0 obj\n{s}\nendobj\n", .{ n, o });
        n += 1;
    }
    for (objs) |o| {
        try offsets.append(gpa, buf.items.len);
        try buf.print(gpa, "{d} 0 obj\n{s}\nendobj\n", .{ n, o });
        n += 1;
    }
    const xref = buf.items.len;
    try buf.print(gpa, "xref\n0 {d}\n0000000000 65535 f \n", .{n});
    for (offsets.items) |o| try buf.print(gpa, "{d:0>10} 00000 n \n", .{o});
    try buf.print(gpa, "trailer\n<</Size {d}/Root 1 0 R>>\nstartxref\n{d}\n%%EOF\n", .{ n, xref });
    return Document.open(gpa, buf.items, .{});
}

test "exponential and stitching functions" {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, &.{
        "<</FunctionType 2/Domain[0 1]/C0[1 0 0]/C1[0 0 1]/N 1>>",
        "<</FunctionType 2/Domain[0 1]/C0[0]/C1[1]/N 2>>",
        "<</FunctionType 3/Domain[0 1]/Functions[3 0 R 4 0 R]/Bounds[0.5]/Encode[0 1 1 0]>>",
    });
    defer doc.deinit();
    const a = doc.allocator();
    const f = try load(doc, a, .{ .ref = .{ .num = 3 } });
    var out: [3]f64 = undefined;
    f.eval(&.{0.25}, &out);
    try testing.expectApproxEqAbs(@as(f64, 0.75), out[0], 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.25), out[2], 1e-9);
    const sq = try load(doc, a, .{ .ref = .{ .num = 4 } });
    sq.eval(&.{0.5}, out[0..1]);
    try testing.expectApproxEqAbs(@as(f64, 0.25), out[0], 1e-9);
    const st = try load(doc, a, .{ .ref = .{ .num = 5 } });
    st.eval(&.{0.25}, &out);
    try testing.expectApproxEqAbs(@as(f64, 0.5), out[0], 1e-9);
    // Second piece: encode [1 0], so x = 0.75 -> t = 0.5 -> 0.25 squared.
    st.eval(&.{0.75}, out[0..1]);
    try testing.expectApproxEqAbs(@as(f64, 0.25), out[0], 1e-9);
}

test "sampled function" {
    const gpa = testing.allocator;
    // 2 samples, 1 in, 2 out, 8 bits: (0, 255) and (255, 0).
    const doc = try testDoc(gpa, &.{
        "<</FunctionType 0/Domain[0 1]/Range[0 1 0 1]/Size[2]/BitsPerSample 8/Length 4>>stream\n\x00\xff\xff\x00\nendstream",
    });
    defer doc.deinit();
    const f = try load(doc, doc.allocator(), .{ .ref = .{ .num = 3 } });
    var out: [2]f64 = undefined;
    f.eval(&.{0.25}, &out);
    try testing.expectApproxEqAbs(@as(f64, 0.25), out[0], 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.75), out[1], 1e-9);
    f.eval(&.{2}, &out);
    try testing.expectApproxEqAbs(@as(f64, 1), out[0], 1e-9);
}

test "postscript calculator" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const code = try compilePs(a, "{ dup 0.5 gt { 1 exch sub } { 2 mul } ifelse 3 1 roll pop pop 10 exch 2 copy add }");
    const p: PostScript = .{ .code = code };
    var out: [3]f64 = undefined;
    // in: 0.25 0 0 -> 0.25 0 0 -> mul: 0.5 ... stack [0.5,0,0] roll -> [0,0.5,0]? exercise only
    p.eval(&.{ 7, 8, 0.25 }, &out);
    // Program: 0.25 -> 0.5; stack [7, 8, 0.5]; 3 1 roll -> [0.5, 7, 8]; pop pop -> [0.5];
    // 10 exch -> [10, 0.5]; 2 copy -> [10, 0.5, 10, 0.5]; add -> [10, 0.5, 10.5]
    try testing.expectEqualSlices(f64, &.{ 10, 0.5, 10.5 }, &out);
    const c2 = try compilePs(a, "{ 2 index 1 eq { pop pop pop 1 } if 360 atan 45 cos }");
    const p2: PostScript = .{ .code = c2 };
    var o2: [2]f64 = undefined;
    p2.eval(&.{ 1, 2, 3 }, &o2);
    try testing.expectApproxEqAbs(@as(f64, std.math.atan2(@as(f64, 1), 360) * 180 / std.math.pi), o2[0], 1e-9);
    try testing.expectApproxEqAbs(@as(f64, @sqrt(0.5)), o2[1], 1e-9);
    try testing.expectError(error.InvalidFunction, compilePs(a, "{ 1 2 frobnicate }"));
    // Malformed programs never crash.
    const c3 = try compilePs(a, "{ pop pop pop roll roll index copy");
    const p3: PostScript = .{ .code = c3 };
    p3.eval(&.{}, &o2);
}

test "functions shared at many levels load once, and sampled functions are bounded" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Stitching functions 3..10, each listing the next 64 times: 64^7
    // loads without remembering them.
    var objs: std.ArrayList([]const u8) = .empty;
    const levels = 8;
    for (0..levels) |lvl| {
        if (lvl == levels - 1) {
            try objs.append(a, "<</FunctionType 2/Domain[0 1]/C0[0]/C1[1]/N 1>>");
            continue;
        }
        var o: std.ArrayList(u8) = .empty;
        try o.appendSlice(a, "<</FunctionType 3/Domain[0 1]/Functions[");
        for (0..64) |_| try o.print(a, "{d} 0 R ", .{4 + lvl});
        try o.appendSlice(a, "]/Bounds[");
        for (1..64) |i| try o.print(a, "{d}.{d:0>4} ", .{ i / 64, (i % 64) * 10000 / 64 });
        try o.appendSlice(a, "]/Encode[");
        for (0..64) |_| try o.appendSlice(a, "0 1 ");
        try o.appendSlice(a, "]>>");
        try objs.append(a, o.items);
    }
    // 4096x4096 samples of 32 outputs (4 GiB of them) from no data.
    try objs.append(a, "<</FunctionType 0/Domain[0 1 0 1]/Range[0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1]/Size[4096 4096]/BitsPerSample 8/Length 0>>\nstream\n\nendstream");
    // 1024x1024 samples of one output, from two bytes of data.
    try objs.append(a, "<</FunctionType 0/Domain[0 1 0 1]/Range[0 1]/Size[1024 1024]/BitsPerSample 8/Length 2>>\nstream\n\xff\xff\nendstream");
    // Arrays of arrays of functions.
    try objs.append(a, "[[3 0 R 3 0 R] [3 0 R 3 0 R]]");
    const doc = try testDoc(gpa, objs.items);
    defer doc.deinit();
    const f = try load(doc, a, .{ .ref = .{ .num = 3 } });
    var out: [1]f64 = undefined;
    f.eval(&.{0.5}, &out);
    try testing.expect(out[0] >= 0 and out[0] <= 1);
    // One sub-function per level is evaluated.
    try testing.expect(f.cost < 100);
    try testing.expectError(error.InvalidFunction, load(doc, a, .{ .ref = .{ .num = 3 + levels } }));
    const small = try load(doc, a, .{ .ref = .{ .num = 4 + levels } });
    try testing.expectEqual(@as(usize, 2), small.kind.sampled.samples.len);
    small.eval(&.{ 0, 0 }, &out);
    try testing.expectEqual(@as(f64, 1), out[0]);
    small.eval(&.{ 1, 1 }, &out);
    try testing.expectEqual(@as(f64, 0), out[0]);
    try testing.expectError(error.InvalidFunction, load(doc, a, .{ .ref = .{ .num = 5 + levels } }));

    // A cache loads an indirect function once, failures too.
    var cache: Cache = .{ .arena = a };
    const c1 = try loadCached(doc, a, .{ .ref = .{ .num = 3 } }, &cache);
    try testing.expectEqual(c1, try loadCached(doc, a, .{ .ref = .{ .num = 3 } }, &cache));
    try testing.expectError(error.InvalidFunction, loadCached(doc, a, .{ .ref = .{ .num = 3 + levels } }, &cache));
    try testing.expectEqual(@as(usize, 2), cache.map.count());
}
