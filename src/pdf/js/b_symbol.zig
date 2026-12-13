//! Symbol: the constructor (Symbol.for, Symbol.keyFor and the well-known
//! symbols) and Symbol.prototype.

const std = @import("std");
const I = @import("interp.zig");
const builtins = @import("builtins.zig");

const Interp = I.Interp;
const Value = I.Value;
const Native = I.Native;
const Call = I.Call;
const Err = I.Err;
const Attrs = I.Attrs;
const WellKnown = I.WellKnown;

const method = builtins.method;

pub const statics = [_]Native{
    builtins.protoRef(.symbol_proto),
    method("for", symFor, 1),
    method("keyFor", keyFor, 1),
} ++ wellKnowns();

fn wellKnowns() [std.enums.values(WellKnown).len]Native {
    var out: [std.enums.values(WellKnown).len]Native = undefined;
    for (std.enums.values(WellKnown), 0..) |w, i| out[i] = .{ .name = @tagName(w), .attrs = Attrs.none, .value = valueOf(w) };
    return out;
}

fn valueOf(comptime w: WellKnown) *const fn (it: *Interp) Err!Value {
    return struct {
        fn f(it: *Interp) Err!Value {
            return .{ .symbol = it.wellKnown(w) };
        }
    }.f;
}

pub const proto = [_]Native{
    builtins.ctorRef(.Symbol),
    method("toString", toString, 0),
    method("valueOf", valueOf_, 0),
    .{ .name = "description", .get = description },
    .{ .name = WellKnown.toPrimitive.key(), .fname = WellKnown.toPrimitive.fname(), .f = valueOf_, .len = 1, .attrs = .{ .configurable = true } },
    builtins.tag("Symbol"),
};

/// Symbol(description): a new symbol; not with new.
pub fn construct(it: *Interp, c: *const Call) Err!Value {
    if (c.new_target != null) return it.throwError(.type_error, "Symbol is not a constructor", .{});
    const d = c.arg(0);
    const desc: ?[]const u8 = if (d == .undefined) null else try it.toString(d);
    return .{ .symbol = try it.newSymbol(desc) };
}

fn symFor(it: *Interp, c: *const Call) Err!Value {
    const k = try it.toString(c.arg(0));
    if (it.registry.get(k)) |sy| return .{ .symbol = sy };
    const sy = try it.newSymbol(k);
    sy.registered = true;
    try it.registry.put(it.a, k, sy);
    return .{ .symbol = sy };
}

fn keyFor(it: *Interp, c: *const Call) Err!Value {
    const v = c.arg(0);
    if (v != .symbol) return it.throwError(.type_error, "Symbol.keyFor: not a symbol", .{});
    if (v.symbol.registered) return Value.str(v.symbol.description.?);
    return .undefined;
}

fn thisSymbol(it: *Interp, v: Value) Err!*I.Symbol {
    switch (v) {
        .symbol => |sy| return sy,
        .object => |o| if (o.class == .symbol and o.data == .prim) return o.data.prim.symbol,
        else => {},
    }
    return it.throwError(.type_error, "not a symbol", .{});
}

/// SymbolDescriptiveString: "Symbol(description)".
pub fn descriptive(it: *Interp, sy: *const I.Symbol) Err![]const u8 {
    return std.mem.concat(it.a, u8, &.{ "Symbol(", sy.description orelse "", ")" });
}

fn toString(it: *Interp, c: *const Call) Err!Value {
    return Value.str(try descriptive(it, try thisSymbol(it, c.this)));
}

fn valueOf_(it: *Interp, c: *const Call) Err!Value {
    return .{ .symbol = try thisSymbol(it, c.this) };
}

fn description(it: *Interp, c: *const Call) Err!Value {
    const sy = try thisSymbol(it, c.this);
    return if (sy.description) |d| Value.str(d) else .undefined;
}
