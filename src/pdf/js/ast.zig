//! The syntax tree of the JavaScript interpreter. A parsed script is
//! immutable: it may be run many times, each run in an arena of its own.

const regex = @import("regex.zig");

pub const BinOp = enum { add, sub, mul, div, mod, exp, shl, shr, ushr, lt, gt, le, ge, eq, ne, seq, sne, band, bor, bxor, in_, instanceof };
pub const UnOp = enum { neg, pos, not, bnot, typeof, void, delete };
pub const LogOp = enum { and_, or_ };

pub const Expr = struct {
    line: u32,
    data: Data,
    /// Written in parentheses.
    paren: bool = false,
    /// An array literal with a comma after a spread at its end, `[...a,]`
    /// (not a destructuring pattern).
    rest_comma: bool = false,

    pub const Data = union(enum) {
        num: f64,
        str: []const u8,
        template: *const Template,
        regex: *const RegexLit,
        ident: []const u8,
        this,
        null_,
        true_,
        false_,
        /// Elements; null for a hole. Spread elements are `.spread`.
        array: []const ?*Expr,
        object: []const Prop,
        func: *Func,
        member: struct { obj: *Expr, name: []const u8 },
        index: struct { obj: *Expr, key: *Expr },
        call: struct { callee: *Expr, args: []const *Expr },
        /// tag`template`
        tagged: struct { tag: *Expr, tpl: *const Template },
        new: struct { callee: *Expr, args: []const *Expr },
        unary: struct { op: UnOp, x: *Expr },
        update: struct { inc: bool, prefix: bool, target: *Expr },
        binary: struct { op: BinOp, l: *Expr, r: *Expr },
        logical: struct { op: LogOp, l: *Expr, r: *Expr },
        cond: struct { t: *Expr, y: *Expr, n: *Expr },
        /// `target op= value`; the target is an identifier, a member, or
        /// (plain `=` only) a pattern.
        assign: struct { op: ?BinOp, target: *Expr, value: *Expr },
        seq: []const *Expr,
        spread: *Expr,
        /// A destructuring assignment target.
        pattern: *Pattern,
        /// `yield x` (or `yield* x`, delegating to an iterator) in a
        /// generator.
        yield_: struct { arg: ?*Expr, delegate: bool },
        class_: *const Class,
        /// `super.name`, `super[key]` and `super(args)`.
        super_member: []const u8,
        super_index: *Expr,
        super_call: []const *Expr,
        new_target,
    };
};

/// A class definition.
pub const Class = struct {
    name: ?[]const u8,
    heritage: ?*Expr,
    /// The constructor: the one written or the default one (`implicit`).
    ctor: *Func,
    members: []const Member,
    line: u32,

    pub const Member = struct {
        key: PropKey,
        static: bool,
        kind: PropKind,
        f: *Func,
    };
};

pub const Template = struct {
    /// Cooked strings (one more than `exprs`); null for one with an
    /// invalid escape (allowed in a tagged template only).
    strings: []const ?[]const u8,
    /// The text as written (line terminators normalized).
    raws: []const []const u8,
    exprs: []const *Expr,
};

pub const RegexLit = struct {
    pattern: []const u8,
    flags: []const u8,
    /// Compiled once, at parse time.
    re: *const regex.Regex,
};

pub const PropKind = enum { init, get, set, spread };

pub const PropKey = union(enum) {
    name: []const u8,
    computed: *Expr,
};

pub const Prop = struct {
    kind: PropKind,
    key: PropKey,
    value: *Expr,
    /// `{a}` or `{a = 1}` (the latter only valid as a pattern).
    shorthand: bool = false,
    /// A method (`f() {}`), not `f: function () {}`.
    method: bool = false,
};

pub const Pattern = union(enum) {
    ident: []const u8,
    /// A member expression target (assignment patterns only).
    expr: *Expr,
    array: struct { elems: []const ?Elem, rest: ?*Pattern },
    object: struct { props: []const PatProp, rest: ?*Pattern },

    pub const Elem = struct { target: *Pattern, default: ?*Expr };
    pub const PatProp = struct { key: PropKey, target: *Pattern, default: ?*Expr };
};

pub const DeclKind = enum { var_, let, const_ };

pub const Decl = struct { target: *Pattern, init: ?*Expr };

pub const LexKind = enum { let, const_, func, class };

pub const LexName = struct {
    name: []const u8,
    kind: LexKind,
    /// A generator declaration (never declared twice in a block).
    generator: bool = false,
};

/// The declarations of a block (or switch, or function body) made when
/// it is entered.
pub const Scope = struct {
    names: []const LexName,
    /// Function declarations of the block, made on entry.
    funcs: []const *Func,
};

pub const Block = struct {
    body: []const *Stmt,
    scope: ?*const Scope = null,
};

pub const Case = struct { t: ?*Expr, body: []const *Stmt };

pub const Stmt = struct {
    line: u32,
    data: Data,

    pub const Data = union(enum) {
        empty,
        expr: *Expr,
        vars: struct { kind: DeclKind, decls: []const Decl },
        /// A function declaration: made when its scope is entered; in a
        /// block of sloppy code it also sets the function's var of the
        /// same name when reached (Annex B).
        func: struct { f: *Func, annex_b: bool },
        block: Block,
        if_: struct { t: *Expr, y: *Stmt, n: ?*Stmt },
        for_: struct {
            init: ?*Stmt,
            t: ?*Expr,
            update: ?*Expr,
            body: *Stmt,
            labels: []const []const u8,
            /// let/const of the head: a fresh scope per iteration.
            scope: ?*const Scope,
        },
        for_in: struct {
            /// The declaration of the head, or null for an expression.
            kind: ?DeclKind,
            target: *Pattern,
            /// `for (var x = init in o)` (Annex B).
            init: ?*Expr,
            obj: *Expr,
            body: *Stmt,
            labels: []const []const u8,
            of: bool,
        },
        while_: struct { t: *Expr, body: *Stmt, labels: []const []const u8 },
        do_while: struct { body: *Stmt, t: *Expr, labels: []const []const u8 },
        break_: ?[]const u8,
        continue_: ?[]const u8,
        return_: ?*Expr,
        throw_: *Expr,
        try_: struct { body: Block, param: ?*Pattern, handler: ?Block, finalizer: ?Block },
        switch_: struct { disc: *Expr, cases: []const Case, labels: []const []const u8, scope: ?*const Scope },
        labeled: struct { label: []const u8, body: *Stmt },
        with: struct { obj: *Expr, body: *Stmt },
        debugger,
        class_: *const Class,
    };
};

/// `ctor`: a class constructor (called only with new).
pub const FuncKind = enum { normal, arrow, method, getter, setter, ctor };

pub const Param = struct { target: *Pattern, default: ?*Expr };

pub const Func = struct {
    name: ?[]const u8,
    kind: FuncKind = .normal,
    /// A generator (`function*`, `*method() {}`): a call makes a
    /// generator object, which runs the body in steps.
    generator: bool = false,
    /// A function expression with a name of its own (bound in a scope
    /// of its own).
    is_expr: bool = false,
    params: []const Param,
    rest: ?*Pattern = null,
    body: []const *Stmt,
    strict: bool,
    /// Only plain names as parameters.
    simple: bool,
    /// The names the parameters bind.
    param_names: []const []const u8,
    /// Hoisted `var` names (and Annex B function names).
    vars: []const []const u8,
    /// Function declarations of the body, made on entry.
    funcs: []const *Func,
    /// let/const/class of the body.
    lex: []const LexName,
    /// Refers to `arguments` (or may, through a direct eval).
    uses_args: bool,
    /// Contains a direct eval call.
    has_eval: bool,
    line: u32,
    /// Source text (Function.prototype.toString).
    src: []const u8,
    /// The number of parameters before the first default or rest.
    length: u32,
    /// A class constructor of a class with an `extends` clause.
    derived: bool = false,
    /// The default constructor of a class that has none written.
    implicit: bool = false,
};

/// A parsed script: the top level as a function.
pub const Script = struct {
    top: *Func,
    /// With Options.name_funcs: every function of the script (the top
    /// level last), in the order the parser made them, and its source; a
    /// Context names functions by them (snapshot.zig).
    funcs: []const *Func = &.{},
    source: []const u8 = "",
    /// It has a tagged template, whose strings object a snapshot finds by
    /// its place in the code (so the code is named with no function in it).
    tagged: bool = false,
};

/// Code parsed while scripts run in a Context (eval, the Function
/// constructor), with its functions, as Interp.code_log keeps it: the
/// same code parsed again has the same functions, in the same order.
pub const Code = struct {
    kind: Kind,
    /// The source; the body for the Function constructor.
    text: []const u8,
    /// The Function constructor's parameters.
    params: []const u8 = "",
    funcs: []const *Func,

    pub const Kind = enum { script, eval, strict_eval, function, generator_function };
};
