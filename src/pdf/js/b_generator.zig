//! Generators: %GeneratorPrototype% (next, return, throw),
//! %GeneratorFunction.prototype% and the GeneratorFunction constructor.
//! How a generator runs and stops is in exec.zig.

const I = @import("interp.zig");
const exec = @import("exec.zig");
const builtins = @import("builtins.zig");

const Interp = I.Interp;
const Value = I.Value;
const Native = I.Native;
const Call = I.Call;
const Err = I.Err;
const Attrs = I.Attrs;

const method = builtins.method;
const fixed: Attrs = .{ .configurable = true };

pub const proto = [_]Native{
    builtins.intrinsicValue("constructor", .generator_function_proto, fixed),
    method("next", next, 1),
    method("return", return_, 1),
    method("throw", throw_, 1),
    builtins.tag("Generator"),
};

pub const function_proto = [_]Native{
    builtins.intrinsicValue("constructor", .GeneratorFunction, fixed),
    builtins.intrinsicValue("prototype", .generator_proto, fixed),
    builtins.tag("GeneratorFunction"),
};

pub const statics = [_]Native{builtins.protoRef(.generator_function_proto)};

fn thisGen(it: *Interp, c: *const Call) Err!*exec.Gen {
    if (c.this == .object and c.this.object.data == .generator) return c.this.object.data.generator;
    return it.throwError(.type_error, "not a generator object", .{});
}

fn next(it: *Interp, c: *const Call) Err!Value {
    return exec.resumeGen(it, try thisGen(it, c), .next, c.arg(0));
}

fn return_(it: *Interp, c: *const Call) Err!Value {
    return exec.resumeGen(it, try thisGen(it, c), .return_, c.arg(0));
}

fn throw_(it: *Interp, c: *const Call) Err!Value {
    return exec.resumeGen(it, try thisGen(it, c), .throw_, c.arg(0));
}

/// GeneratorFunction(p1, ..., body): as Function, a generator.
pub fn construct(it: *Interp, c: *const Call) Err!Value {
    return builtins.dynamicFunction(it, c, true);
}
