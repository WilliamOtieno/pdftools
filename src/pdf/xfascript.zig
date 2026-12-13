//! The scripts of XFA forms, run when a form is filled: initialize
//! events, calculations and validations, in FormCalc (formcalc.zig) or
//! JavaScript (js.zig), against the merged form (xfa.zig).
//!
//! Scripts see a form DOM built from the merged template and data: the
//! subforms, fields and exclusion groups of every instance, their values
//! (`rawValue`, `formattedValue`, `isNull`), the SOM names and scoping of
//! XFA 3.3 (unqualified names are looked up from the script's container
//! outwards; an omitted index is inferred from the container's own
//! instance), `xfa.resolveNode(s)`, `$record`/`$data` data nodes, instance
//! managers (`_Item.count`) and a recorded `xfa.host.messageBox`.
//!
//! Order of a fill: the given values are written into the data, then
//! the initialize scripts and form:ready scripts run in document order;
//! fields given a value keep it; then every calculate script runs, in
//! document order, pass after pass until no value changes (at most
//! `max_passes`); then validations are checked (`<validate>` null,
//! format and script tests). Values the scripts changed go into the
//! data, and the caller sets the matching AcroForm fields of a hybrid
//! form. A field given a value whose calculation may be overridden
//! (`override` warning, ignore or disabled) keeps the value; with the
//! default (`error`) the calculation replaces it, with a note.
//!
//! Scripts run in a sandbox: no I/O, nothing but the form, and every run
//! within the limits of sandbox.Limits. Errors, failed validations and
//! messages from scripts become notes; none of them stops the fill.
//! Scripts marked `runAt="server"` are left alone. The time scripts see
//! is the fill's (Options.now), in UTC; the locale is en_US.

const std = @import("std");
const Allocator = std.mem.Allocator;
const xml = @import("xml.zig");
const xfa = @import("xfa.zig");
const sandbox = @import("sandbox.zig");
const formcalc = @import("formcalc.zig");
const js = @import("js.zig");
const picture = @import("picture.zig");
const HValue = sandbox.Value;
const Ref = sandbox.Ref;
const Diag = sandbox.Diag;
const TNode = xfa.TNode;

/// Most calculation passes before giving up on values settling.
pub const max_passes = 10;
/// Most notes reported; the rest are counted.
const max_notes = 100;
/// Most bytes all field values set by scripts may take.
const max_value_bytes = 64 << 20;

// Template properties

pub const Lang = enum { formcalc, javascript };

pub const Script = struct {
    lang: Lang,
    text: []const u8,
};

/// calculate@override: whether a value given for a calculated field
/// stands.
pub const Override = enum { error_, warning, ignore, disabled };

/// The level of a validation test.
pub const Test = enum { disabled, warning, error_ };

pub const Validate = struct {
    null_test: Test = .disabled,
    format_test: Test = .warning,
    script_test: Test = .error_,
    picture: ?[]const u8 = null,
    script: ?Script = null,
    msg_null: ?[]const u8 = null,
    msg_format: ?[]const u8 = null,
    msg_script: ?[]const u8 = null,
};

pub const ValueType = enum { text, decimal, float, integer, date, time, date_time, boolean, other };

/// A named script object (`<variables><script name=...>`).
pub const ScriptObject = struct { name: []const u8, script: Script };

/// What a template node has for scripts; null on nodes without any.
pub const Props = struct {
    calculate: ?Script = null,
    override: Override = .error_,
    validate: ?Validate = null,
    initialize: std.ArrayList(Script) = .empty,
    ready: std.ArrayList(Script) = .empty,
    objects: std.ArrayList(ScriptObject) = .empty,
    value_type: ?ValueType = null,
    frac_digits: i32 = 2,
    /// The display picture (`<format><picture>`).
    picture: ?[]const u8 = null,
    presence: ?[]const u8 = null,
    access: ?[]const u8 = null,
};

fn propsOf(a: Allocator, t: *TNode) !*Props {
    if (t.props) |p| return p;
    const p = try a.create(Props);
    p.* = .{};
    t.props = p;
    return p;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn readScript(a: Allocator, el: *const xml.Node) !?Script {
    if (eql(el.attr("runAt") orelse "client", "server")) return null;
    const ct = el.attr("contentType") orelse "application/x-formcalc";
    const lang: Lang = if (std.mem.indexOf(u8, ct, "javascript") != null) .javascript else .formcalc;
    const text = try el.textContent(a);
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return null;
    return .{ .lang = lang, .text = text };
}

fn testLevel(s: ?[]const u8, default: Test) Test {
    const v = s orelse return default;
    if (eql(v, "error")) return .error_;
    if (eql(v, "warning")) return .warning;
    if (eql(v, "disabled")) return .disabled;
    return default;
}

fn messageText(a: Allocator, el: *const xml.Node, name: []const u8) !?[]const u8 {
    const msg = el.child("message") orelse return null;
    for (msg.children.items) |c| {
        if (c.kind != .element) continue;
        if (eql(c.attr("name") orelse "", name)) {
            const t = std.mem.trim(u8, try c.textContent(a), " \t\r\n");
            if (t.len > 0) return t;
        }
    }
    return null;
}

/// Read a script-related child of a template node (calculate, validate,
/// event, variables, format); false when `c` is none of these.
pub fn property(a: Allocator, t: *TNode, c: *const xml.Node) !bool {
    const local = c.localName();
    if (eql(local, "calculate")) {
        const p = try propsOf(a, t);
        const o = c.attr("override") orelse "error";
        p.override = if (eql(o, "warning")) .warning else if (eql(o, "ignore")) .ignore else if (eql(o, "disabled")) .disabled else .error_;
        if (c.child("script")) |s| p.calculate = try readScript(a, s);
        return true;
    }
    if (eql(local, "validate")) {
        const p = try propsOf(a, t);
        var v: Validate = .{
            .null_test = testLevel(c.attr("nullTest"), .disabled),
            .format_test = testLevel(c.attr("formatTest"), .warning),
            .script_test = testLevel(c.attr("scriptTest"), .error_),
        };
        if (c.child("picture")) |pic| {
            const text = std.mem.trim(u8, try pic.textContent(a), " \t\r\n");
            if (text.len > 0) v.picture = text;
        }
        if (c.child("script")) |s| v.script = try readScript(a, s);
        v.msg_null = try messageText(a, c, "nullTest");
        v.msg_format = try messageText(a, c, "formatTest");
        v.msg_script = try messageText(a, c, "scriptTest");
        p.validate = v;
        return true;
    }
    if (eql(local, "event")) {
        const s = c.child("script") orelse return true;
        const script = (try readScript(a, s)) orelse return true;
        const activity = c.attr("activity") orelse "";
        const ref = c.attr("ref") orelse "$";
        if (eql(activity, "initialize")) {
            try (try propsOf(a, t)).initialize.append(a, script);
        } else if (eql(activity, "ready") and eql(ref, "$form")) {
            try (try propsOf(a, t)).ready.append(a, script);
        }
        return true;
    }
    if (eql(local, "variables")) {
        for (c.children.items) |s| {
            if (!s.is(null, "script")) continue;
            const name = s.attr("name") orelse continue;
            if (name.len == 0) continue;
            const script = (try readScript(a, s)) orelse continue;
            try (try propsOf(a, t)).objects.append(a, .{ .name = name, .script = script });
        }
        return true;
    }
    if (eql(local, "format")) {
        if (c.child("picture")) |pic| {
            const text = std.mem.trim(u8, try pic.textContent(a), " \t\r\n");
            if (text.len > 0) (try propsOf(a, t)).picture = text;
        }
        return true;
    }
    return false;
}

/// The value type of a field from the element in its `<value>`.
pub fn valueElement(a: Allocator, t: *TNode, v: *const xml.Node) !void {
    const map = [_]struct { []const u8, ValueType }{
        .{ "text", .text },    .{ "decimal", .decimal }, .{ "float", .float },        .{ "integer", .integer },
        .{ "date", .date },    .{ "time", .time },       .{ "dateTime", .date_time }, .{ "boolean", .boolean },
        .{ "exData", .other }, .{ "image", .other },
    };
    for (map) |m| if (eql(v.localName(), m[0])) {
        if (m[1] == .text) return;
        const p = try propsOf(a, t);
        p.value_type = m[1];
        if (m[1] == .decimal) {
            if (v.attr("fracDigits")) |fd| p.frac_digits = std.fmt.parseInt(i32, std.mem.trim(u8, fd, " "), 10) catch 2;
        }
        return;
    };
}

/// The presence and access attributes of a template element.
pub fn nodeAttrs(a: Allocator, t: *TNode, el: *const xml.Node) !void {
    if (el.attr("presence")) |v| if (!eql(v, "visible")) {
        (try propsOf(a, t)).presence = v;
    };
    if (el.attr("access")) |v| if (!eql(v, "open")) {
        (try propsOf(a, t)).access = v;
    };
}

/// Whether any node of the template has a script or validation to run
/// (the template's depth is bounded by xml.max_depth).
pub fn hasScripts(t: *const TNode) bool {
    if (t.props) |p| {
        if (p.calculate != null or p.validate != null or p.initialize.items.len > 0 or p.ready.items.len > 0) return true;
    }
    for (t.children.items) |c| if (hasScripts(c)) return true;
    return false;
}

fn valueType(t: *const TNode) ValueType {
    if (t.props) |p| if (p.value_type) |v| return v;
    if (t.kind == .field) return switch (t.ui) {
        .numeric => .float,
        .date => .date,
        else => .text,
    };
    return .text;
}

// The form DOM

/// A node of the merged form: a subform (or area, page set ...) instance,
/// field or exclusion group.
pub const FNode = struct {
    t: *const TNode,
    parent: ?*FNode = null,
    children: std.ArrayList(*FNode) = .empty,
    inst: ?*xfa.Inst = null,
    data: ?*xfa.DNode = null,
    som: []const u8,
    /// Index among the siblings of the same name (of the same class when
    /// unnamed).
    index: usize = 0,

    // Script state.
    loaded: bool = false,
    value: []const u8 = "",
    /// The value before scripts ran.
    original: []const u8 = "",
    /// The value this fill gave the field.
    user: ?[]const u8 = null,
    presence: ?[]const u8 = null,
    access: ?[]const u8 = null,
    mandatory: ?Test = null,
    /// A calculation of this node was overridden or replaced (noted once).
    override_noted: bool = false,

    fn holdsValue(n: *const FNode) bool {
        return n.t.holdsValue();
    }

    fn name(n: *const FNode) ?[]const u8 {
        return n.t.name;
    }

    fn className(n: *const FNode) []const u8 {
        return switch (n.t.kind) {
            .subform => "subform",
            .subform_set => "subformSet",
            .area => "area",
            .page_set => "pageSet",
            .page_area => "pageArea",
            .excl_group => "exclGroup",
            .field => "field",
        };
    }

    /// Unnamed containers: their children are found as children of their
    /// parent.
    fn transparent(n: *const FNode) bool {
        return n.t.name == null and n.t.kind != .field and n.t.kind != .excl_group;
    }

    fn isAncestorOrSelf(n: *const FNode, of: *const FNode) bool {
        var x: ?*const FNode = of;
        while (x) |y| : (x = y.parent) if (y == n) return true;
        return false;
    }
};

/// Add a node for template node `t` under `parent` (null: the root).
pub fn addNode(a: Allocator, parent: ?*FNode, t: *const TNode, som: []const u8, inst: ?*xfa.Inst, data: ?*xfa.DNode) !*FNode {
    const n = try a.create(FNode);
    n.* = .{ .t = t, .parent = parent, .inst = inst, .data = data, .som = som, .index = somIndex(som) };
    if (parent) |p| try p.children.append(a, n);
    return n;
}

fn somIndex(som: []const u8) usize {
    if (som.len < 3 or som[som.len - 1] != ']') return 0;
    const open = std.mem.lastIndexOfScalar(u8, som, '[') orelse return 0;
    return std.fmt.parseInt(usize, som[open + 1 .. som.len - 1], 10) catch 0;
}

/// Record the value this fill gives a field.
pub fn userValue(a: Allocator, n: *FNode, text: []const u8) !void {
    n.user = try a.dupe(u8, text);
}

// Notes

pub const Note = struct {
    level: Level,
    text: []const u8,

    pub const Level = enum { info, warning };
};

pub const Options = struct {
    /// The time scripts see, in milliseconds since 1970 (UTC).
    now: i64 = 0,
    limits: sandbox.Limits = .{},
};

pub const Result = struct {
    notes: []const Note = &.{},
    /// Fields whose values the scripts changed (already in the data when
    /// they are bound to it).
    changed: []const *FNode = &.{},
};

// Running

const Event = enum {
    initialize,
    ready,
    calculate,
    validate,

    fn text(e: Event) []const u8 {
        return switch (e) {
            .initialize => "initialize",
            .ready => "ready",
            .calculate => "calculate",
            .validate => "validate",
        };
    }
};

const Compiled = union(enum) {
    fc: formcalc.Script,
    js: js.Script,
};

/// Objects scripts reach that are not nodes of the form.
const Pseudo = enum(u8) { xfa, host, event, layout, form, datasets, template };

const ref_form: u8 = 0;
const ref_data: u8 = 1;
const ref_pseudo: u8 = 2;
const ref_manager: u8 = 3;

const NameIndex = std.StringHashMapUnmanaged(std.ArrayList(*FNode));

/// The instance manager of a subform: the instances of `t` under
/// `parent`.
const Manager = struct { parent: *FNode, t: *const TNode };

const Runner = struct {
    f: *xfa.Form,
    gpa: Allocator,
    /// Lives as long as the fill.
    a: Allocator,
    root: *FNode,
    order: []const *FNode,
    budget: sandbox.Budget,
    d: Diag = .{},
    now: i64,
    this: *FNode,
    lang: Lang = .formcalc,
    event: Event = .initialize,
    pseudo: [@backingInt(Pseudo.template) + 1]u8 = @splat(0),
    notes: std.ArrayList(Note) = .empty,
    noted: std.StringHashMapUnmanaged(void) = .empty,
    dropped_notes: usize = 0,
    compiled: std.AutoHashMapUnmanaged(*const Script, ?Compiled) = .empty,
    /// Errors already noted, by node and event.
    reported: std.AutoHashMapUnmanaged(struct { *const FNode, Event }, void) = .empty,
    managers: std.AutoHashMapUnmanaged(struct { *const FNode, *const TNode }, *Manager) = .empty,
    /// The children of form nodes by name (childrenNamed).
    names: std.AutoHashMapUnmanaged(*const FNode, NameIndex) = .empty,
    /// The field bound to each data value.
    bound: std.AutoHashMapUnmanaged(*const xfa.DNode, *FNode) = .empty,
    /// A value changed during the current pass.
    changed: bool = false,
    value_bytes: usize = 0,
    stopped: bool = false,
    /// Memory for what a host call hands a script: the running script's
    /// own (limited) arena, else `a`.
    tmp: Allocator,

    fn host(r: *Runner) sandbox.Host {
        return .{ .ctx = r, .vt = &vtable };
    }

    /// Note something once (scripts run again on every pass).
    fn note(r: *Runner, level: Note.Level, comptime fmt: []const u8, args: anytype) !void {
        if (r.notes.items.len >= max_notes) {
            r.dropped_notes += 1;
            return;
        }
        // Not from the run's arena: it may be what ran out.
        const text = try cleanText(r.a, try std.fmt.allocPrint(r.a, fmt, args));
        const gop = try r.noted.getOrPut(r.a, text);
        if (gop.found_existing) return;
        try r.notes.append(r.a, .{ .level = level, .text = text });
    }

    // Values

    fn load(r: *Runner, n: *FNode) ![]const u8 {
        if (n.loaded) return n.value;
        n.loaded = true;
        if (n.inst) |inst| {
            const vals = try r.f.current(inst);
            n.value = try std.mem.join(r.a, "\n", vals);
        } else n.value = "";
        n.original = n.value;
        return n.value;
    }

    /// Set a node's value text; notes whether it changed.
    fn setText(r: *Runner, n: *FNode, text: []const u8) sandbox.Error!void {
        const old = try r.load(n);
        if (eql(old, text)) return;
        try r.account(text.len);
        n.value = try r.a.dupe(u8, text);
        r.changed = true;
    }

    /// Count bytes kept for the rest of the fill against max_value_bytes.
    fn account(r: *Runner, len: usize) sandbox.Error!void {
        r.value_bytes += len;
        if (r.value_bytes > max_value_bytes) return r.fail("the form's values grew too large");
    }

    /// The value scripts see: null when empty, a number for numeric
    /// fields, else text.
    fn typed(r: *Runner, n: *FNode) !HValue {
        const v = try r.load(n);
        if (v.len == 0) return .null;
        switch (valueType(n.t)) {
            .decimal, .float, .integer => if (number(v)) |x| return .{ .number = x },
            .boolean => if (number(v)) |x| return .{ .number = if (x != 0) 1 else 0 },
            else => {},
        }
        return .{ .string = v };
    }

    /// The text a value assigned to `n` becomes.
    fn canonical(r: *Runner, a: Allocator, n: *const FNode, v: HValue) sandbox.Error![]const u8 {
        const vt = valueType(n.t);
        switch (v) {
            .undefined, .null => return "",
            .boolean => |b| return if (b) "1" else "0",
            .number => |x| return r.numberValue(a, n, vt, x),
            .string => |s| {
                switch (vt) {
                    .decimal, .float, .integer, .boolean => {
                        const t = std.mem.trim(u8, s, " \t\r\n");
                        if (number(t)) |x| return r.numberValue(a, n, vt, x);
                        return s;
                    },
                    else => return s,
                }
            },
            .ref => |ref| {
                if (asForm(ref)) |m| if (m.holdsValue()) return r.load(m);
                if (asData(ref)) |d| return r.dataValue(d);
                return "";
            },
            .list => |l| {
                if (l.len == 1) return r.canonical(a, n, .{ .ref = l[0] });
                return "";
            },
            .method, .script, .array, .object => return "",
        }
    }

    fn numberValue(r: *Runner, a: Allocator, n: *const FNode, vt: ValueType, x0: f64) sandbox.Error![]const u8 {
        if (!std.math.isFinite(x0)) return "";
        var x = x0;
        switch (vt) {
            .decimal => {
                const fd = if (n.t.props) |p| p.frac_digits else 2;
                if (fd >= 0) x = picture.roundTo(x, @min(fd, 15));
            },
            .integer => x = picture.roundTo(x, 0),
            .boolean => return if (x != 0) "1" else "0",
            .float => {},
            else => if (r.lang == .javascript) return js.numberToString(a, x),
        }
        return picture.numberText(a, x);
    }

    fn formatted(r: *Runner, a: Allocator, n: *FNode) ![]const u8 {
        const v = try r.load(n);
        const pic = (if (n.t.props) |p| p.picture else null) orelse return v;
        if (v.len == 0) return v;
        const input: picture.Value = switch (valueType(n.t)) {
            .decimal, .float, .integer => if (number(v)) |x| .{ .number = x } else .{ .text = v },
            else => .{ .text = v },
        };
        return (try picture.format(a, pic, input, picture.locale(null))) orelse v;
    }

    // Running scripts

    fn compile(r: *Runner, n: *const FNode, s: *const Script, event: Event) !?Compiled {
        if (r.compiled.get(s)) |c| return c;
        var d: Diag = .{};
        const c: ?Compiled = switch (s.lang) {
            .formcalc => if (formcalc.parse(r.a, s.text, &d)) |x| .{ .fc = x } else |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ScriptError => null,
            },
            .javascript => if (js.parse(r.a, s.text, &d)) |x| .{ .js = x } else |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ScriptError => null,
            },
        };
        try r.compiled.put(r.a, s, c);
        if (c == null) try r.scriptError(n, event, d.message, d.line);
        return c;
    }

    fn scriptError(r: *Runner, n: *const FNode, event: Event, msg: []const u8, line: u32) !void {
        const gop = try r.reported.getOrPut(r.a, .{ n, event });
        if (gop.found_existing) return;
        if (line > 0) {
            try r.note(.warning, "script error in {s} ({s}, line {d}): {s}", .{ n.som, event.text(), line, msg });
        } else try r.note(.warning, "script error in {s} ({s}): {s}", .{ n.som, event.text(), msg });
    }

    /// Run a script of `n`; null when it failed (noted). A calculation's
    /// result becomes the node's value; a validation's is the verdict.
    fn exec(r: *Runner, n: *FNode, s: *const Script, event: Event) !?bool {
        if (r.stopped) return null;
        if (r.budget.exhausted()) return r.halt("the form's scripts used up their step budget");
        const c = (try r.compile(n, s, event)) orelse return null;
        r.this = n;
        r.lang = s.lang;
        r.event = event;
        r.d = .{};
        // Everything a run allocates (and what the host hands it) goes
        // into an arena of its own, with a ceiling.
        var limited: sandbox.LimitedAllocator = .init(r.gpa, r.budget.limits.run_memory);
        var arena: std.heap.ArenaAllocator = .init(limited.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        r.tmp = a;
        defer r.tmp = r.a;
        r.budget.begin();
        const result = switch (c) {
            .fc => |x| formcalc.run(a, x, r.host(), &r.budget, &r.d),
            .js => |x| js.run(a, x, r.host(), &r.budget, &r.d),
        } catch |e| {
            if (r.stopped) return null;
            const msg = switch (e) {
                error.ScriptError => r.d.message,
                else => sandbox.describe(e),
            };
            try r.scriptError(n, event, try r.a.dupe(u8, msg), r.d.line);
            return null;
        };
        // The run's arena may be full by now; what follows allocates
        // outside it (the result itself stays valid until it goes).
        r.tmp = r.a;
        switch (event) {
            .calculate => {
                if (!n.holdsValue() or result == .undefined) return true;
                const text = try r.canonical(r.a, n, result);
                if (n.user) |u| if (!n.override_noted and !eql(u, text)) {
                    n.override_noted = true;
                    try r.note(.warning, "{s}: the value given was replaced by its calculation", .{n.som});
                };
                r.setText(n, text) catch |e| switch (e) {
                    error.ScriptError => return r.halt(r.d.message),
                    else => |x| return x,
                };
                return true;
            },
            .validate => return switch (result) {
                .boolean => |b| b,
                .number => |x| x != 0 and !std.math.isNan(x),
                .string => |str| !(str.len == 0 or eql(str, "0") or eql(str, "false")),
                else => true,
            },
            .initialize, .ready => return true,
        }
    }

    /// Stop running scripts, noting why.
    fn halt(r: *Runner, why: []const u8) !?bool {
        if (!r.stopped) try r.note(.warning, "scripts stopped: {s}", .{why});
        r.stopped = true;
        return null;
    }

    fn props(n: *const FNode) ?*const Props {
        return n.t.props;
    }

    fn runAll(r: *Runner) !Result {
        // Initialize and form:ready events.
        for ([_]Event{ .initialize, .ready }) |event| {
            for (r.order) |n| {
                const p = props(n) orelse continue;
                const list = if (event == .initialize) p.initialize.items else p.ready.items;
                for (list) |*s| _ = try r.exec(n, s, event);
            }
        }
        // Values given by the fill stand over what those scripts set.
        for (r.order) |n| if (n.user) |u| if (!eql(try r.load(n), u)) {
            n.value = u;
            r.changed = true;
        };

        // Calculations, until the values settle.
        var settled = false;
        var pass: usize = 0;
        while (pass < max_passes and !r.stopped) : (pass += 1) {
            r.changed = false;
            for (r.order) |n| {
                const p = props(n) orelse continue;
                // Scripts are compiled once, keyed by their address in the template.
                const calc: *const Script = if (p.calculate) |*c| c else continue;
                if (p.override == .disabled) continue;
                if (n.user != null and p.override != .error_) {
                    if (!n.override_noted and p.override == .warning) {
                        n.override_noted = true;
                        try r.note(.info, "{s}: the value given overrides its calculation", .{n.som});
                    }
                    continue;
                }
                _ = try r.exec(n, calc, .calculate);
            }
            if (!r.changed) {
                settled = true;
                break;
            }
        }
        if (!settled and !r.stopped) try r.note(.warning, "calculations did not settle after {d} passes", .{max_passes});

        // Validations.
        for (r.order) |n| {
            if (r.stopped) break;
            const p = props(n) orelse continue;
            const val: *const Validate = if (p.validate) |*v| v else continue;
            if (!n.holdsValue()) continue;
            const v = try r.load(n);
            const label = n.som;
            const null_test = n.mandatory orelse val.null_test;
            if (v.len == 0) {
                if (null_test != .disabled) {
                    try r.validationFailed(label, null_test, val.msg_null orelse "a value is required");
                }
                continue;
            }
            if (val.picture) |pic| if (val.format_test != .disabled) {
                const input: picture.Value = switch (valueType(n.t)) {
                    .decimal, .float, .integer => if (number(v)) |x| .{ .number = x } else .{ .text = v },
                    else => .{ .text = v },
                };
                if ((try picture.format(r.a, pic, input, picture.locale(null))) == null) {
                    try r.validationFailed(label, val.format_test, val.msg_format orelse try std.fmt.allocPrint(r.a, "the value does not fit the pattern {s}", .{pic}));
                    continue;
                }
            };
            if (val.script) |*s| if (val.script_test != .disabled) {
                const ok = (try r.exec(n, s, .validate)) orelse continue;
                if (!ok) {
                    try r.validationFailed(label, val.script_test, val.msg_script orelse "the value is not valid");
                }
            };
        }

        // What changed.
        var changed: std.ArrayList(*FNode) = .empty;
        for (r.order) |n| {
            if (!n.loaded or !n.holdsValue()) continue;
            if (eql(n.value, n.original)) continue;
            try changed.append(r.a, n);
        }
        if (changed.items.len > 0) {
            var names: std.ArrayList(u8) = .empty;
            for (changed.items, 0..) |n, i| {
                if (i == 10) {
                    try names.print(r.a, ", ...", .{});
                    break;
                }
                if (i > 0) try names.appendSlice(r.a, ", ");
                try names.appendSlice(r.a, n.som);
            }
            try r.notes.insert(r.a, 0, .{ .level = .info, .text = try std.fmt.allocPrint(r.a, "scripts set {d} field(s): {s}", .{ changed.items.len, names.items }) });
        }
        if (r.dropped_notes > 0) try r.notes.append(r.a, .{ .level = .info, .text = try std.fmt.allocPrint(r.a, "{d} more note(s) from scripts not shown", .{r.dropped_notes}) });
        return .{ .notes = r.notes.items, .changed = changed.items };
    }

    fn validationFailed(r: *Runner, label: []const u8, level: Test, msg: []const u8) !void {
        try r.note(.warning, "{s}: validation {s}: {s}", .{ label, if (level == .error_) "error" else "warning", msg });
    }

    // Name resolution

    /// Children of `n` called `name`, looking through unnamed containers
    /// (an index per node, built once).
    fn childrenNamed(r: *Runner, n: *const FNode, name: []const u8, out: *std.ArrayList(*FNode)) !void {
        const gop = try r.names.getOrPut(r.a, n);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
            try indexChildren(r.a, gop.value_ptr, n, 0);
        }
        if (gop.value_ptr.get(name)) |list| try out.appendSlice(r.tmp, list.items);
    }

    fn indexChildren(a: Allocator, index: *NameIndex, n: *const FNode, depth: usize) !void {
        if (depth > xml.max_depth) return;
        for (n.children.items) |c| {
            if (c.t.name) |cn| {
                const gop = try index.getOrPut(a, cn);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(a, c);
            } else if (c.transparent()) try indexChildren(a, index, c, depth + 1);
        }
    }

    /// Pick from candidates by index; with none given, the one that
    /// contains the script's node, else the first.
    fn pick(r: *Runner, cands: []const *FNode, index: sandbox.Index) ![]const Ref {
        if (cands.len == 0) return &.{};
        var chosen: ?*FNode = null;
        switch (index) {
            .all => {
                const out = try r.tmp.alloc(Ref, cands.len);
                for (cands, out) |c, *o| o.* = formRef(c);
                return out;
            },
            .abs => |i| {
                if (i >= 0 and i < cands.len) chosen = cands[@intCast(i)];
            },
            .rel => |k| {
                var base: i64 = 0;
                for (cands, 0..) |c, i| if (c.isAncestorOrSelf(r.this)) {
                    base = @intCast(i);
                };
                const i = base + k;
                if (i >= 0 and i < cands.len) chosen = cands[@intCast(i)];
            },
            .none => {
                chosen = cands[0];
                for (cands) |c| if (c.isAncestorOrSelf(r.this)) {
                    chosen = c;
                    break;
                };
            },
        }
        const c = chosen orelse return &.{};
        const out = try r.tmp.alloc(Ref, 1);
        out[0] = formRef(c);
        return out;
    }

    fn pseudoRef(r: *Runner, p: Pseudo) Ref {
        return .{ .ptr = &r.pseudo[@backingInt(p)], .kind = ref_pseudo };
    }

    fn asPseudo(r: *Runner, ref: Ref) ?Pseudo {
        if (ref.kind != ref_pseudo) return null;
        const base = @intFromPtr(&r.pseudo[0]);
        const i = @intFromPtr(ref.ptr) - base;
        return @fromBackingInt(@intCast(i));
    }

    /// A name from `from`: the XFA roots, or the nearest node of that
    /// name in scope.
    fn lookupFrom(r: *Runner, from: *FNode, name: []const u8, index: sandbox.Index) sandbox.Error!?HValue {
        if (name.len > 0 and name[0] == '$') {
            if (eql(name, "$")) return .{ .ref = formRef(from) };
            if (eql(name, "$form")) return .{ .ref = r.pseudoRef(.form) };
            if (eql(name, "$data")) return .{ .ref = dataRef(r.f.data) };
            if (eql(name, "$record")) return .{ .ref = dataRef(r.f.record orelse r.f.data) };
            if (eql(name, "$template")) return .{ .ref = r.pseudoRef(.template) };
            if (eql(name, "$host")) return .{ .ref = r.pseudoRef(.host) };
            if (eql(name, "$event")) return .{ .ref = r.pseudoRef(.event) };
            if (eql(name, "$layout")) return .{ .ref = r.pseudoRef(.layout) };
            if (eql(name, "$xfa")) return .{ .ref = r.pseudoRef(.xfa) };
            return null;
        }
        if (eql(name, "!")) return .{ .ref = r.pseudoRef(.datasets) };
        if (eql(name, "xfa")) return .{ .ref = r.pseudoRef(.xfa) };
        if (name.len > 1 and name[0] == '_') {
            if (try r.manager(from, name[1..])) |m| return .{ .ref = .{ .ptr = m, .kind = ref_manager } };
        }
        var cands: std.ArrayList(*FNode) = .empty;
        var anc: ?*FNode = from;
        while (anc) |n| : (anc = n.parent) {
            try r.budget.step(1);
            cands.clearRetainingCapacity();
            try r.childrenNamed(n, name, &cands);
            if (n.parent == null) if (n.t.name) |rn| if (eql(rn, name)) try cands.append(r.tmp, n);
            if (cands.items.len > 0) {
                const refs = try r.pick(cands.items, index);
                if (index == .all) return .{ .list = refs };
                if (refs.len == 0) return .{ .list = &.{} };
                return .{ .ref = refs[0] };
            }
            if (try r.scriptObject(n, name)) |so| return so;
        }
        return null;
    }

    fn scriptObject(r: *Runner, n: *const FNode, name: []const u8) !?HValue {
        const p = props(n) orelse return null;
        for (p.objects.items) |*o| if (eql(o.name, name)) {
            if (r.lang != .javascript or o.script.lang != .javascript) return r.fail("script objects are supported in JavaScript only");
            return .{ .script = .{ .key = o, .text = o.script.text, .javascript = o.script.lang == .javascript } };
        };
        return null;
    }

    /// The instance manager of subform `name` in scope from `from`.
    fn manager(r: *Runner, from: *FNode, name: []const u8) !?*Manager {
        var anc: ?*FNode = from;
        while (anc) |n| : (anc = n.parent) {
            try r.budget.step(1 + n.t.children.items.len);
            if (try findTemplateChild(n, name, 0)) |found| {
                const key = .{ found[0], found[1] };
                if (r.managers.get(key)) |m| return m;
                const m = try r.a.create(Manager);
                m.* = .{ .parent = found[0], .t = found[1] };
                try r.managers.put(r.a, key, m);
                return m;
            }
        }
        return null;
    }

    /// The container under which template subform `name` has its
    /// instances, looking through unnamed containers.
    fn findTemplateChild(n: *FNode, name: []const u8, depth: usize) !?struct { *FNode, *const TNode } {
        if (depth > xml.max_depth) return null;
        for (n.t.children.items) |c| if (c.kind == .subform) if (c.name) |cn| if (eql(cn, name)) return .{ n, c };
        for (n.children.items) |c| if (c.transparent()) if (try findTemplateChild(c, name, depth + 1)) |x| return x;
        return null;
    }

    fn instances(r: *Runner, m: *const Manager) ![]*FNode {
        try r.budget.step(m.parent.children.items.len);
        var out: std.ArrayList(*FNode) = .empty;
        try collectInstances(r.tmp, m.parent, m.t, &out, 0);
        return out.items;
    }

    fn collectInstances(a: Allocator, n: *FNode, t: *const TNode, out: *std.ArrayList(*FNode), depth: usize) !void {
        if (depth > xml.max_depth) return;
        for (n.children.items) |c| {
            if (c.t == t) {
                try out.append(a, c);
            } else if (c.transparent()) try collectInstances(a, c, t, out, depth + 1);
        }
    }

    /// One step from a form node.
    fn stepForm(r: *Runner, n: *FNode, s: sandbox.Step) sandbox.Error![]const Ref {
        var cands: std.ArrayList(*FNode) = .empty;
        switch (s.kind) {
            .name => try r.childrenNamed(n, s.name, &cands),
            .class => {
                try r.budget.step(n.children.items.len);
                for (n.children.items) |c| if (eql(c.className(), s.name)) try cands.append(r.tmp, c);
            },
            .all => {
                try r.budget.step(n.children.items.len);
                const out = try r.tmp.alloc(Ref, n.children.items.len);
                for (n.children.items, out) |c, *o| o.* = formRef(c);
                return out;
            },
            .descendant => {
                // Every descendant of that name, in document order.
                var stack: std.ArrayList(*FNode) = .empty;
                try stack.append(r.tmp, n);
                while (stack.pop()) |x| {
                    try r.budget.step(1);
                    var i = x.children.items.len;
                    while (i > 0) {
                        i -= 1;
                        try stack.append(r.tmp, x.children.items[i]);
                    }
                    if (x != n) if (x.t.name) |xn| if (eql(xn, s.name)) try cands.append(r.tmp, x);
                }
            },
        }
        return r.pick(cands.items, s.index);
    }

    fn stepData(r: *Runner, d: *xfa.DNode, s: sandbox.Step) sandbox.Error![]const Ref {
        try r.budget.step(d.children.items.len);
        var cands: std.ArrayList(*xfa.DNode) = .empty;
        switch (s.kind) {
            .name => for (d.children.items) |c| if (eql(c.name, s.name)) try cands.append(r.tmp, c),
            .all => try cands.appendSlice(r.tmp, d.children.items),
            .class => for (d.children.items) |c| {
                const group = isGroup(c);
                if ((eql(s.name, "dataGroup") and group) or (eql(s.name, "dataValue") and !group)) try cands.append(r.tmp, c);
            },
            .descendant => {
                var stack: std.ArrayList(*xfa.DNode) = .empty;
                try stack.append(r.tmp, d);
                while (stack.pop()) |x| {
                    try r.budget.step(1);
                    var i = x.children.items.len;
                    while (i > 0) {
                        i -= 1;
                        try stack.append(r.tmp, x.children.items[i]);
                    }
                    if (x != d and eql(x.name, s.name)) try cands.append(r.tmp, x);
                }
            },
        }
        switch (s.index) {
            .all => {
                const out = try r.tmp.alloc(Ref, cands.items.len);
                for (cands.items, out) |c, *o| o.* = dataRef(c);
                return out;
            },
            .abs => |i| {
                if (i < 0 or i >= cands.items.len) return &.{};
                return r.tmp.dupe(Ref, &.{dataRef(cands.items[@intCast(i)])});
            },
            .rel, .none => {
                if (cands.items.len == 0) return &.{};
                return r.tmp.dupe(Ref, &.{dataRef(cands.items[0])});
            },
        }
    }

    fn step(r: *Runner, obj: Ref, s: sandbox.Step) sandbox.Error![]const Ref {
        try r.budget.step(1);
        if (asForm(obj)) |n| return r.stepForm(n, s);
        if (asData(obj)) |d| return r.stepData(d, s);
        if (r.asPseudo(obj)) |p| switch (p) {
            .form => {
                if (s.kind == .name or s.kind == .all) {
                    const rn = r.root.t.name orelse "";
                    if (s.kind == .all or eql(rn, s.name)) return r.tmp.dupe(Ref, &.{formRef(r.root)});
                }
                if (s.kind == .descendant) return r.stepForm(r.root, s);
                return &.{};
            },
            .datasets => {
                if (s.kind == .name and eql(s.name, "data")) return r.tmp.dupe(Ref, &.{dataRef(r.f.data)});
                return &.{};
            },
            .xfa => {
                if (s.kind != .name) return &.{};
                const v = (try r.getPseudo(.xfa, s.name)) orelse return &.{};
                return switch (v) {
                    .ref => |x| r.tmp.dupe(Ref, &.{x}),
                    else => &.{},
                };
            },
            else => return &.{},
        };
        return &.{};
    }

    /// Resolve a SOM expression string from `base`.
    fn resolveSom(r: *Runner, base: *FNode, som: []const u8) sandbox.Error![]const Ref {
        const s = std.mem.trim(u8, som, " \t\r\n");
        if (s.len == 0 or s.len > 4096) return &.{};
        var i: usize = 0;
        var cur: []const Ref = &.{};
        // The first step.
        if (s[0] == '!') {
            cur = try r.tmp.dupe(Ref, &.{r.pseudoRef(.datasets)});
            i = 1;
            if (i < s.len and s[i] != '.') {
                const st = parseStep(s, &i, .name) catch return r.badSom(s);
                cur = try r.step(cur[0], st);
            }
        } else {
            const st = parseStep(s, &i, .name) catch return r.badSom(s);
            if (st.kind != .name) return r.fail("the SOM expression must start with a name");
            const got = (try r.lookupFrom(base, st.name, st.index)) orelse return &.{};
            cur = switch (got) {
                .ref => |x| try r.tmp.dupe(Ref, &.{x}),
                .list => |l| l,
                else => &.{},
            };
        }
        while (i < s.len) {
            if (s[i] != '.') return r.badSom(s);
            i += 1;
            var kind: sandbox.Step.Kind = .name;
            if (i < s.len and s[i] == '.') {
                kind = .descendant;
                i += 1;
            } else if (i < s.len and s[i] == '#') {
                kind = .class;
                i += 1;
            } else if (i < s.len and s[i] == '*') {
                kind = .all;
            }
            const st = parseStep(s, &i, kind) catch return r.badSom(s);
            var next: std.ArrayList(Ref) = .empty;
            for (cur) |o| {
                if (st.kind == .name and st.index == .none) {
                    // A property that is a node (parent).
                    if (eql(st.name, "parent")) {
                        if (try r.get(o, "parent")) |pv| if (pv == .ref) try next.append(r.tmp, pv.ref);
                        continue;
                    }
                }
                try next.appendSlice(r.tmp, try r.step(o, st));
            }
            cur = next.items;
            if (cur.len == 0) return cur;
        }
        return cur;
    }

    fn badSom(r: *Runner, som: []const u8) sandbox.Error {
        r.d.message = std.fmt.allocPrint(r.tmp, "invalid SOM expression '{s}'", .{som[0..@min(som.len, 80)]}) catch "invalid SOM expression";
        return error.ScriptError;
    }

    fn fail(r: *Runner, msg: []const u8) sandbox.Error {
        r.d.message = msg;
        return error.ScriptError;
    }

    // Properties

    fn get(r: *Runner, obj: Ref, name: []const u8) sandbox.Error!?HValue {
        try r.budget.step(1);
        if (asForm(obj)) |n| return r.getForm(n, name);
        if (asData(obj)) |d| return r.getData(d, name);
        if (obj.kind == ref_manager) {
            const m: *Manager = @ptrCast(@alignCast(obj.ptr));
            if (eql(name, "count")) return .{ .number = @floatFromInt((try r.instances(m)).len) };
            if (eql(name, "min")) return .{ .number = @floatFromInt(m.t.min) };
            if (eql(name, "max")) return .{ .number = if (m.t.max) |x| @floatFromInt(x) else -1 };
            if (eql(name, "name")) return .{ .string = try std.mem.concat(r.tmp, u8, &.{ "_", m.t.name orelse "" }) };
            for ([_][]const u8{ "addInstance", "removeInstance", "setInstances", "moveInstance", "insertInstance" }) |meth| {
                if (eql(name, meth)) return .{ .method = .{ .obj = obj, .name = meth } };
            }
            return null;
        }
        if (r.asPseudo(obj)) |p| return r.getPseudo(p, name);
        return null;
    }

    const form_methods = [_][]const u8{ "resolveNode", "resolveNodes", "execCalculate", "execValidate", "execInitialize", "execEvent", "boundItem", "getDisplayItem", "getSaveItem", "isPropertySpecified", "clearItems", "addItem", "deleteItem", "setItems", "getItemState", "setItemState" };

    fn getForm(r: *Runner, n: *FNode, name: []const u8) sandbox.Error!?HValue {
        if (eql(name, "rawValue")) return if (n.holdsValue()) try r.typed(n) else .null;
        if (eql(name, "formattedValue") or eql(name, "editValue")) return .{ .string = if (n.holdsValue()) try r.formatted(r.tmp, n) else "" };
        if (eql(name, "isNull")) return .{ .boolean = !n.holdsValue() or (try r.load(n)).len == 0 };
        if (eql(name, "name")) return .{ .string = n.t.name orelse "" };
        if (eql(name, "className")) return .{ .string = n.className() };
        if (eql(name, "parent")) return .{ .ref = if (n.parent) |p| formRef(p) else r.pseudoRef(.form) };
        if (eql(name, "index") or eql(name, "instanceIndex")) return .{ .number = @floatFromInt(n.index) };
        if (eql(name, "somExpression")) return .{ .string = try std.mem.concat(r.tmp, u8, &.{ "xfa[0].form[0].", n.som }) };
        if (eql(name, "nodes")) {
            try r.budget.step(n.children.items.len);
            const out = try r.tmp.alloc(Ref, n.children.items.len);
            for (n.children.items, out) |c, *o| o.* = formRef(c);
            return .{ .list = out };
        }
        if (eql(name, "all")) {
            if (n.parent) |p| {
                var cands: std.ArrayList(*FNode) = .empty;
                if (n.t.name) |nm| try r.childrenNamed(p, nm, &cands) else try cands.append(r.tmp, n);
                try r.budget.step(cands.items.len);
                const out = try r.tmp.alloc(Ref, cands.items.len);
                for (cands.items, out) |c, *o| o.* = formRef(c);
                return .{ .list = out };
            }
            return .{ .list = try r.tmp.dupe(Ref, &.{formRef(n)}) };
        }
        if (eql(name, "instanceManager")) {
            if (n.parent) |p| if (n.t.name) |nm| if (try r.manager(p, nm)) |m| return .{ .ref = .{ .ptr = m, .kind = ref_manager } };
            return .null;
        }
        if (eql(name, "presence")) return .{ .string = n.presence orelse (if (props(n)) |p| p.presence else null) orelse "visible" };
        if (eql(name, "access")) return .{ .string = n.access orelse (if (props(n)) |p| p.access else null) orelse "open" };
        if (eql(name, "mandatory")) {
            const level = n.mandatory orelse (if (props(n)) |p| (if (p.validate) |v| v.null_test else .disabled) else .disabled);
            return .{ .string = switch (level) {
                .disabled => "disabled",
                .warning => "warning",
                .error_ => "error",
            } };
        }
        if (eql(name, "length") and n.t.kind == .field and n.t.ui == .choice) return .{ .number = @floatFromInt(n.t.items.len) };
        for (form_methods) |m| if (eql(name, m)) return .{ .method = .{ .obj = formRef(n), .name = m } };
        // A child.
        var cands: std.ArrayList(*FNode) = .empty;
        try r.childrenNamed(n, name, &cands);
        if (cands.items.len > 0) {
            const refs = try r.pick(cands.items, .none);
            if (refs.len > 0) return .{ .ref = refs[0] };
        }
        if (name.len > 1 and name[0] == '_') if (try r.manager(n, name[1..])) |m| return .{ .ref = .{ .ptr = m, .kind = ref_manager } };
        if (try r.scriptObject(n, name)) |so| return so;
        return null;
    }

    fn getData(r: *Runner, d: *xfa.DNode, name: []const u8) sandbox.Error!?HValue {
        if (eql(name, "value")) return .{ .string = try r.dataValue(d) };
        if (eql(name, "isNull")) return .{ .boolean = (try r.dataValue(d)).len == 0 };
        if (eql(name, "name")) return .{ .string = d.name };
        if (eql(name, "className")) return .{ .string = if (isGroup(d)) "dataGroup" else "dataValue" };
        if (eql(name, "parent")) return if (d.parent) |p| .{ .ref = dataRef(p) } else .{ .ref = r.pseudoRef(.datasets) };
        try r.budget.step(d.children.items.len);
        if (eql(name, "nodes")) {
            var out: std.ArrayList(Ref) = .empty;
            for (d.children.items) |c| try out.append(r.tmp, dataRef(c));
            return .{ .list = out.items };
        }
        for (d.children.items) |c| if (eql(c.name, name)) return .{ .ref = dataRef(c) };
        return null;
    }

    fn getPseudo(r: *Runner, p: Pseudo, name: []const u8) sandbox.Error!?HValue {
        const self = r.pseudoRef(p);
        switch (p) {
            .xfa => {
                if (eql(name, "form")) return .{ .ref = r.pseudoRef(.form) };
                if (eql(name, "datasets")) return .{ .ref = r.pseudoRef(.datasets) };
                if (eql(name, "host")) return .{ .ref = r.pseudoRef(.host) };
                if (eql(name, "event")) return .{ .ref = r.pseudoRef(.event) };
                if (eql(name, "layout")) return .{ .ref = r.pseudoRef(.layout) };
                if (eql(name, "template")) return .{ .ref = r.pseudoRef(.template) };
                if (eql(name, "record")) return .{ .ref = dataRef(r.f.record orelse r.f.data) };
                if (eql(name, "data")) return .{ .ref = dataRef(r.f.data) };
                if (eql(name, "resolveNode") or eql(name, "resolveNodes")) return .{ .method = .{ .obj = self, .name = name } };
            },
            .host => {
                const strings = [_][2][]const u8{
                    .{ "name", "Acrobat" },   .{ "appType", "Exchange-Pro" }, .{ "version", "11.0" },
                    .{ "variation", "Full" }, .{ "platform", "WIN" },         .{ "language", "en_US" },
                    .{ "title", "" },         .{ "currentDateTime", "" },
                };
                for (strings) |s| if (eql(name, s[0])) return .{ .string = s[1] };
                if (eql(name, "currentPage")) return .{ .number = 0 };
                if (eql(name, "numPages")) return .{ .number = 1 };
                if (eql(name, "validationsEnabled") or eql(name, "calculationsEnabled")) return .{ .boolean = true };
                for ([_][]const u8{ "messageBox", "beep", "setFocus", "getFocus", "resetData", "importData", "exportData", "print", "gotoURL", "openList", "pageUp", "pageDown", "response", "documentCountInBatch", "documentInBatch" }) |m| {
                    if (eql(name, m)) return .{ .method = .{ .obj = self, .name = m } };
                }
            },
            .event => {
                if (eql(name, "name")) return .{ .string = r.event.text() };
                if (eql(name, "target")) return .{ .ref = formRef(r.this) };
                for ([_][]const u8{ "change", "newText", "prevText", "fullText", "newContentType", "prevContentType", "soapFaultCode", "soapFaultString" }) |s| {
                    if (eql(name, s)) return .{ .string = "" };
                }
                for ([_][]const u8{ "commitKey", "selEnd", "selStart" }) |s| if (eql(name, s)) return .{ .number = 0 };
                for ([_][]const u8{ "keyDown", "modifier", "shift", "reenter", "cancelAction" }) |s| if (eql(name, s)) return .{ .boolean = false };
            },
            .layout => {
                for ([_][]const u8{ "page", "pageCount", "absPage", "absPageCount", "absPageCountInBatch", "pageSpan", "sheet", "sheetCount", "sheetInBatch", "sheetCountInBatch", "h", "w", "x", "y", "relayout", "pageContent" }) |m| {
                    if (eql(name, m)) return .{ .method = .{ .obj = self, .name = m } };
                }
            },
            .form => {
                for ([_][]const u8{ "recalculate", "execCalculate", "execValidate", "execInitialize", "remerge", "resolveNode", "resolveNodes" }) |m| {
                    if (eql(name, m)) return .{ .method = .{ .obj = self, .name = m } };
                }
                if (r.root.t.name) |rn| if (eql(rn, name)) return .{ .ref = formRef(r.root) };
            },
            .datasets => {
                if (eql(name, "data")) return .{ .ref = dataRef(r.f.data) };
            },
            .template => {},
        }
        return null;
    }

    fn set(r: *Runner, a: Allocator, obj: Ref, name: []const u8, v: HValue) sandbox.Error!bool {
        try r.budget.step(1);
        if (asForm(obj)) |n| {
            if (eql(name, "rawValue")) {
                if (!n.holdsValue()) return r.fail("the object holds no value");
                try r.setText(n, try r.canonical(a, n, v));
                return true;
            }
            if (eql(name, "formattedValue") or eql(name, "editValue")) {
                if (!n.holdsValue()) return r.fail("the object holds no value");
                const text = try r.canonical(a, n, v);
                const pic = if (props(n)) |p| p.picture else null;
                const parsed = if (pic) |pc| try picture.parse(a, pc, text, picture.locale(null)) else null;
                try r.setText(n, parsed orelse text);
                return true;
            }
            if (eql(name, "presence") or eql(name, "access")) {
                const s = switch (v) {
                    .string => |s| s,
                    else => return r.fail("presence and access take text"),
                };
                if (s.len > 64) return r.fail("not a presence or access value");
                try r.account(s.len);
                const kept = try r.a.dupe(u8, s);
                if (eql(name, "presence")) n.presence = kept else n.access = kept;
                return true;
            }
            if (eql(name, "mandatory")) {
                const s = switch (v) {
                    .string => |s| s,
                    else => "",
                };
                n.mandatory = testLevel(s, .disabled);
                return true;
            }
            return false;
        }
        if (asData(obj)) |d| {
            if (!eql(name, "value")) return false;
            const text = switch (v) {
                .string => |s| s,
                .number => |x| try picture.numberText(a, x),
                .null, .undefined => "",
                .boolean => |b| if (b) "1" else "0",
                else => return r.fail("a data value takes text"),
            };
            try r.writeData(d, text);
            return true;
        }
        if (obj.kind == ref_manager and eql(name, "count")) return r.fail("changing the number of subform instances is not supported");
        if (r.asPseudo(obj)) |p| if (p == .event) return true;
        return false;
    }

    /// Write a data value: the value of the field bound to it, if any
    /// (it goes into the data with the others), else the data itself.
    fn writeData(r: *Runner, d: *xfa.DNode, text: []const u8) sandbox.Error!void {
        if (r.bound.get(d)) |n| return r.setText(n, text);
        try r.account(text.len + 64);
        r.f.setValue(d, .{ .one = try r.a.dupe(u8, text) }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => r.fail("the data could not be changed"),
        };
    }

    /// The text of a data value, as the field bound to it has it now.
    fn dataValue(r: *Runner, d: *xfa.DNode) ![]const u8 {
        if (r.bound.get(d)) |n| return r.load(n);
        return dataText(r.tmp, d);
    }

    fn value(r: *Runner, obj: Ref) sandbox.Error!?HValue {
        if (asForm(obj)) |n| return if (n.holdsValue()) try r.typed(n) else .null;
        if (asData(obj)) |d| {
            const t = try r.dataValue(d);
            return if (t.len == 0) .null else .{ .string = t };
        }
        return null;
    }

    fn assign(r: *Runner, a: Allocator, obj: Ref, v: HValue) sandbox.Error!bool {
        if (asForm(obj)) |n| {
            if (!n.holdsValue()) return false;
            try r.setText(n, try r.canonical(a, n, v));
            return true;
        }
        if (asData(obj)) |_| return r.set(a, obj, "value", v);
        return false;
    }

    fn argText(a: Allocator, args: []const HValue, i: usize) ![]const u8 {
        if (i >= args.len) return "";
        return switch (args[i]) {
            .string => |s| s,
            .number => |x| try picture.numberText(a, x),
            .boolean => |b| if (b) "1" else "0",
            else => "",
        };
    }

    fn call(r: *Runner, a: Allocator, obj: Ref, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
        try r.budget.step(1);
        if (eql(name, "resolveNode") or eql(name, "resolveNodes")) {
            const base: *FNode = if (asForm(obj)) |n| n else if (r.asPseudo(obj)) |p| (if (p == .form) r.root else r.this) else r.this;
            const som = try argText(a, args, 0);
            const refs = try r.resolveSom(base, som);
            if (eql(name, "resolveNodes")) return .{ .list = refs };
            return if (refs.len > 0) .{ .ref = refs[0] } else .null;
        }
        if (asForm(obj)) |n| {
            if (eql(name, "boundItem")) {
                const display = try argText(a, args, 0);
                for (n.t.items, 0..) |item, i| if (eql(item, display)) return .{ .string = if (i < n.t.save.len) n.t.save[i] else item };
                return .{ .string = display };
            }
            if (eql(name, "getDisplayItem") or eql(name, "getSaveItem")) {
                const x = if (args.len > 0 and args[0] == .number) args[0].number else 0;
                if (!(x >= 0 and x < 1e9)) return .null;
                const i: usize = @intFromFloat(x);
                const list = if (eql(name, "getSaveItem") and n.t.save.len > 0) n.t.save else n.t.items;
                return if (i < list.len) .{ .string = list[i] } else .null;
            }
            if (eql(name, "isPropertySpecified")) return .{ .boolean = false };
            if (std.mem.startsWith(u8, name, "exec")) return .{ .boolean = true };
            for (form_methods) |m| if (eql(name, m)) return r.fail("changing the items of a list is not supported");
            return null;
        }
        if (obj.kind == ref_manager) return r.fail("changing the number of subform instances is not supported");
        if (r.asPseudo(obj)) |p| switch (p) {
            .host => {
                if (eql(name, "messageBox")) {
                    const msg = try argText(a, args, 0);
                    try r.note(.info, "{s} ({s}): message: {s}", .{ r.this.som, r.event.text(), msg });
                    return .{ .number = 1 };
                }
                if (eql(name, "response")) return .null;
                if (eql(name, "getFocus")) return .null;
                if (eql(name, "resetData") or eql(name, "importData") or eql(name, "exportData") or eql(name, "print") or eql(name, "gotoURL"))
                    return r.fail("this host function is not available while filling");
                return .undefined;
            },
            .layout => {
                if (eql(name, "pageCount") or eql(name, "absPageCount") or eql(name, "sheetCount") or eql(name, "absPageCountInBatch") or eql(name, "sheetCountInBatch")) return .{ .number = 1 };
                if (eql(name, "page") or eql(name, "sheet") or eql(name, "pageSpan")) return .{ .number = 1 };
                if (eql(name, "pageContent")) return .{ .list = &.{} };
                if (eql(name, "relayout")) return .undefined;
                return .{ .number = 0 };
            },
            .form => return .{ .boolean = true },
            else => return null,
        };
        return null;
    }

    const vtable: sandbox.Host.VTable = .{
        .this = struct {
            fn f(ctx: *anyopaque) ?Ref {
                return formRef(me(ctx).this);
            }
        }.f,
        .lookup = struct {
            fn f(ctx: *anyopaque, _: Allocator, name: []const u8, index: sandbox.Index) sandbox.Error!?HValue {
                const r = me(ctx);
                return r.lookupFrom(r.this, name, index);
            }
        }.f,
        .step = struct {
            fn f(ctx: *anyopaque, _: Allocator, obj: Ref, s: sandbox.Step) sandbox.Error![]const Ref {
                return me(ctx).step(obj, s);
            }
        }.f,
        .get = struct {
            fn f(ctx: *anyopaque, _: Allocator, obj: Ref, name: []const u8) sandbox.Error!?HValue {
                return me(ctx).get(obj, name);
            }
        }.f,
        .set = struct {
            fn f(ctx: *anyopaque, a: Allocator, obj: Ref, name: []const u8, v: HValue) sandbox.Error!bool {
                return me(ctx).set(a, obj, name, v);
            }
        }.f,
        .value = struct {
            fn f(ctx: *anyopaque, _: Allocator, obj: Ref) sandbox.Error!?HValue {
                return me(ctx).value(obj);
            }
        }.f,
        .assign = struct {
            fn f(ctx: *anyopaque, a: Allocator, obj: Ref, v: HValue) sandbox.Error!bool {
                return me(ctx).assign(a, obj, v);
            }
        }.f,
        .call = struct {
            fn f(ctx: *anyopaque, a: Allocator, obj: Ref, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
                return me(ctx).call(a, obj, name, args);
            }
        }.f,
        .now = struct {
            fn f(ctx: *anyopaque) i64 {
                return me(ctx).now;
            }
        }.f,
        .diag = struct {
            fn f(ctx: *anyopaque) *Diag {
                return &me(ctx).d;
            }
        }.f,
        .note = struct {
            fn f(ctx: *anyopaque, text: []const u8) void {
                const r = me(ctx);
                r.note(.info, "{s} ({s}): message: {s}", .{ r.this.som, r.event.text(), text }) catch {};
            }
        }.f,
    };

    fn me(ctx: *anyopaque) *Runner {
        return @ptrCast(@alignCast(ctx));
    }
};

fn formRef(n: *const FNode) Ref {
    return .{ .ptr = @constCast(n), .kind = ref_form };
}

fn dataRef(d: *const xfa.DNode) Ref {
    return .{ .ptr = @constCast(d), .kind = ref_data };
}

fn asForm(r: Ref) ?*FNode {
    return if (r.kind == ref_form) @ptrCast(@alignCast(r.ptr)) else null;
}

fn asData(r: Ref) ?*xfa.DNode {
    return if (r.kind == ref_data) @ptrCast(@alignCast(r.ptr)) else null;
}

/// Longest note, in bytes.
const max_note = 400;

/// Text for a note: valid UTF-8 (other bytes become U+FFFD, as do lone
/// surrogates from JavaScript strings), without control characters, cut
/// at max_note bytes.
fn cleanText(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (out.items.len >= max_note) {
            try out.appendSlice(a, "...");
            break;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n == 0 or i + n > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            try out.appendSlice(a, "\u{fffd}");
            i += 1;
            continue;
        }
        if (n == 1 and (s[i] < 0x20 or s[i] == 0x7f)) {
            try out.append(a, ' ');
        } else try out.appendSlice(a, s[i .. i + n]);
        i += n;
    }
    return out.items;
}

/// A data group: an element with elements in it, or one made for a
/// subform.
fn isGroup(d: *const xfa.DNode) bool {
    if (d.el) |el| return el.hasElementChildren() or d.group;
    return d.group or d.children.items.len > 0;
}

fn dataText(a: Allocator, d: *const xfa.DNode) ![]const u8 {
    const el = d.el orelse return "";
    return el.textContent(a);
}

/// A number in canonical form ("12", "-3.5", "1e3"); null otherwise.
fn number(s: []const u8) ?f64 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len == 0 or t.len > 64) return null;
    var i: usize = 0;
    if (t[i] == '+' or t[i] == '-') i += 1;
    var digits: usize = 0;
    while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) digits += 1;
    if (i < t.len and t[i] == '.') {
        i += 1;
        while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) digits += 1;
    }
    if (digits == 0) return null;
    if (i < t.len and (t[i] == 'e' or t[i] == 'E')) {
        i += 1;
        if (i < t.len and (t[i] == '+' or t[i] == '-')) i += 1;
        const start = i;
        while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
        if (i == start) return null;
    }
    if (i != t.len) return null;
    return std.fmt.parseFloat(f64, t) catch null;
}

/// Parse one SOM step at `s[i.*]`: a name (or `$...`), then an index.
fn parseStep(s: []const u8, i: *usize, kind: sandbox.Step.Kind) error{ScriptError}!sandbox.Step {
    var st: sandbox.Step = .{ .kind = kind };
    if (kind == .all) {
        i.* += 1;
        return st;
    }
    const start = i.*;
    while (i.* < s.len and s[i.*] != '.' and s[i.*] != '[') i.* += 1;
    st.name = std.mem.trim(u8, s[start..i.*], " ");
    if (st.name.len == 0) return error.ScriptError;
    if (i.* < s.len and s[i.*] == '[') {
        const end = std.mem.indexOfScalarPos(u8, s, i.*, ']') orelse return error.ScriptError;
        const inner = std.mem.trim(u8, s[i.* + 1 .. end], " ");
        i.* = end + 1;
        if (eql(inner, "*")) {
            st.index = .all;
        } else if (inner.len > 0 and (inner[0] == '+' or inner[0] == '-')) {
            const n = std.fmt.parseInt(i64, inner[1..], 10) catch return error.ScriptError;
            st.index = .{ .rel = if (inner[0] == '-') -n else n };
        } else {
            st.index = .{ .abs = std.fmt.parseInt(i64, inner, 10) catch return error.ScriptError };
        }
    }
    return st;
}

/// Run the scripts of a merged form whose DOM was built during binding
/// (`root`). `a` lives as long as the fill; each script run gets memory
/// of its own from `gpa`.
pub fn run(f: *xfa.Form, gpa: Allocator, a: Allocator, root: *FNode, opts: Options) !Result {
    var order: std.ArrayList(*FNode) = .empty;
    var stack: std.ArrayList(*FNode) = .empty;
    try stack.append(a, root);
    while (stack.pop()) |n| {
        try order.append(a, n);
        var i = n.children.items.len;
        while (i > 0) {
            i -= 1;
            try stack.append(a, n.children.items[i]);
        }
    }
    var r: Runner = .{
        .f = f,
        .gpa = gpa,
        .a = a,
        .root = root,
        .order = order.items,
        .budget = .{ .limits = opts.limits },
        .now = opts.now,
        .this = root,
        .tmp = a,
    };
    for (r.order) |n| if (n.holdsValue()) if (n.data) |d| {
        const gop = try r.bound.getOrPut(a, d);
        if (!gop.found_existing) gop.value_ptr.* = n;
    };
    const res = try r.runAll();
    // The new values go into the data.
    for (res.changed) |n| {
        const d = n.data orelse continue;
        const multi = n.t.kind == .field and n.t.ui == .choice and n.t.multi_select and std.mem.indexOfScalar(u8, n.value, '\n') != null;
        if (multi) {
            var parts: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, n.value, '\n');
            while (it.next()) |p| try parts.append(a, p);
            try f.setValue(d, .{ .many = parts.items });
        } else try f.setValue(d, .{ .one = n.value });
    }
    return res;
}

// Tests

const testing = std.testing;
const document = @import("document.zig");
const pdfobj = @import("object.zig");
const Document = document.Document;
const Object = pdfobj.Object;

/// An XFA-only document with `template` (without the template element)
/// and no data.
fn testDoc(gpa: Allocator, template: []const u8) !*Document {
    const doc = try Document.create(gpa);
    errdefer doc.deinit();
    const a = doc.allocator();
    const page = try Object.newDict(a);
    try page.dict.put(a, "MediaBox", try Object.rect(a, .{ 0, 0, 200, 200 }));
    try doc.setPages(&.{try doc.add(page)});
    const af = try pdfobj.Dict.create(a);
    try af.put(a, "Fields", try Object.newArray(a, &.{}));
    const xdp = try std.mem.concat(a, u8, &.{
        "<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\"><template xmlns=\"http://www.xfa.org/schema/xfa-template/3.3/\">",
        template,
        "</template></xdp:xdp>",
    });
    try af.put(a, "XFA", .{ .ref = try doc.addStream(null, xdp) });
    try (try doc.catalog()).put(a, "AcroForm", .{ .dict = af });
    return doc;
}

const Filled = struct {
    doc: *Document,
    res: xfa.FillResult,
    data: []u8,

    fn deinit(t: *Filled) void {
        testing.allocator.free(t.data);
        t.doc.deinit();
    }

    /// The text of data element `name` (the first one).
    fn value(t: *const Filled, name: []const u8) ?[]const u8 {
        var buf: [128]u8 = undefined;
        const open = std.fmt.bufPrint(&buf, "<{s}>", .{name}) catch unreachable;
        const i = std.mem.indexOf(u8, t.data, open) orelse return null;
        const rest = t.data[i + open.len ..];
        const end = std.mem.indexOfScalar(u8, rest, '<') orelse return null;
        return rest[0..end];
    }

    /// The values of every data element `name`, joined by commas.
    fn values(t: *const Filled, a: Allocator, name: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const open = try std.fmt.allocPrint(a, "<{s}>", .{name});
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, t.data, i, open)) |j| {
            const rest = t.data[j + open.len ..];
            const end = std.mem.indexOfScalar(u8, rest, '<') orelse break;
            if (out.items.len > 0) try out.append(a, ',');
            try out.appendSlice(a, rest[0..end]);
            i = j + open.len;
        }
        return out.items;
    }

    fn hasNote(t: *const Filled, part: []const u8) bool {
        for (t.res.notes) |n| if (std.mem.indexOf(u8, n.text, part) != null) return true;
        return false;
    }

    fn dumpNotes(t: *const Filled) void {
        for (t.res.notes) |n| std.debug.print("note: {s}\n", .{n.text});
    }
};

fn fillTest(template: []const u8, entries: []const [2][]const u8, opts: xfa.ScriptOptions) !Filled {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, template);
    errdefer doc.deinit();
    var list: std.ArrayList(xfa.Entry) = .empty;
    for (entries) |e| try list.append(doc.allocator(), .{ .value = .{ .name = e[0], .value = e[1] } });
    const res = try xfa.fill(doc, gpa, list.items, opts);
    const data = try xfa.exportXml(doc, gpa, false);
    return .{ .doc = doc, .res = res, .data = data };
}

fn expectValue(t: *const Filled, name: []const u8, want: []const u8) !void {
    const got = t.value(name) orelse {
        std.debug.print("no data for {s}\n{s}\n", .{ name, t.data });
        t.dumpNotes();
        return error.TestExpectedEqual;
    };
    testing.expectEqualStrings(want, got) catch |e| {
        std.debug.print("{s}\n", .{t.data});
        t.dumpNotes();
        return e;
    };
}

test "calculations in both languages, in any order" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <subform name="Items">
        \\  <subform name="Item"><occur min="1" max="-1" initial="3"/>
        \\   <field name="Qty"><ui><numericEdit/></ui><value><integer/></value></field>
        \\   <field name="Price"><ui><numericEdit/></ui><value><decimal fracDigits="2"/></value></field>
        \\   <field name="Amount"><ui><numericEdit/></ui><value><decimal/></value>
        \\    <calculate><script>Qty * Price</script></calculate></field>
        \\  </subform>
        \\ </subform>
        \\ <field name="Total"><value><decimal/></value><calculate><script>Subtotal + Tax</script></calculate></field>
        \\ <field name="Subtotal"><value><decimal/></value><calculate><script>Sum(Items.Item[*].Amount)</script></calculate></field>
        \\ <field name="Tax"><value><decimal/></value><calculate><script contentType="application/x-javascript">
        \\  Math.round(Subtotal.rawValue * 16) / 100;
        \\ </script></calculate></field>
        \\ <field name="Count"><calculate><script contentType="application/x-javascript">Items._Item.count</script></calculate></field>
        \\ <field name="Lines"><calculate><script contentType="application/x-javascript">
        \\  var all = xfa.resolveNodes("Items.Item[*].Qty"), n = 0;
        \\  for (var i = 0; i &lt; all.length; i++) if (!all.item(i).isNull) n++;
        \\  n
        \\ </script></calculate></field>
        \\</subform>
    , &.{
        .{ "form1.Items.Item[0].Qty", "2" },
        .{ "form1.Items.Item[0].Price", "10.5" },
        .{ "form1.Items.Item[1].Qty", "1" },
        .{ "form1.Items.Item[1].Price", "4" },
    }, .{});
    defer t.deinit();
    try testing.expectEqualStrings("21,4", try t.values(t.doc.allocator(), "Amount"));
    try expectValue(&t, "Subtotal", "25");
    try expectValue(&t, "Tax", "4");
    try expectValue(&t, "Total", "29");
    try expectValue(&t, "Count", "3");
    try expectValue(&t, "Lines", "2");
    try testing.expectEqual(@as(usize, 7), t.res.calculated);
    try testing.expect(t.hasNote("scripts set 7 field(s)"));
}

test "SOM scoping: names resolve from the script's own instance" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <subform name="Row"><occur initial="2" max="-1"/>
        \\  <field name="A"/>
        \\  <field name="B"><calculate><script>Concat(A, "!")</script></calculate></field>
        \\  <field name="C"><calculate><script contentType="application/x-javascript">A.rawValue + "?" + this.parent.index</script></calculate></field>
        \\  <field name="D"><calculate><script>$.parent.A</script></calculate></field>
        \\ </subform>
        \\ <field name="First"><calculate><script>Row.A</script></calculate></field>
        \\ <field name="Second"><calculate><script>Row[1].A</script></calculate></field>
        \\ <field name="Abs"><calculate><script contentType="application/x-javascript">xfa.resolveNode("form1.Row[1].B").rawValue</script></calculate></field>
        \\ <field name="Record"><calculate><script>$record.Row[1].A</script></calculate></field>
        \\ <field name="Som"><calculate><script contentType="application/x-javascript">this.resolveNode("Row[1].A").somExpression</script></calculate></field>
        \\</subform>
    , &.{ .{ "form1.Row[0].A", "x" }, .{ "form1.Row[1].A", "y" } }, .{});
    defer t.deinit();
    try testing.expectEqualStrings("x!,y!", try t.values(t.doc.allocator(), "B"));
    try testing.expectEqualStrings("x?0,y?1", try t.values(t.doc.allocator(), "C"));
    try testing.expectEqualStrings("x,y", try t.values(t.doc.allocator(), "D"));
    try expectValue(&t, "First", "x");
    try expectValue(&t, "Second", "y");
    try expectValue(&t, "Abs", "y!");
    try expectValue(&t, "Record", "y");
    try expectValue(&t, "Som", "xfa[0].form[0].form1[0].Row[1].A[0]");
}

test "initialize, ready and overrides" {
    const template =
        \\<subform name="form1">
        \\ <field name="Status"><event activity="initialize"><script contentType="application/x-javascript">this.rawValue = "new"</script></event></field>
        \\ <field name="Ready"><event activity="ready" ref="$form"><script>$ = Status</script></event></field>
        \\ <field name="Fixed"><calculate override="disabled"><script>25</script></calculate></field>
        \\ <field name="Soft"><calculate override="ignore"><script>5</script></calculate></field>
        \\ <field name="Warn"><calculate override="warning"><script>6</script></calculate></field>
        \\ <field name="Hard"><calculate><script>2</script></calculate></field>
        \\ <field name="Server"><calculate><script runAt="server">3</script></calculate></field>
        \\</subform>
    ;
    {
        var t = try fillTest(template, &.{}, .{});
        defer t.deinit();
        try expectValue(&t, "Status", "new");
        try expectValue(&t, "Ready", "new");
        try testing.expect(t.value("Fixed") == null);
        try expectValue(&t, "Soft", "5");
        try expectValue(&t, "Warn", "6");
        try expectValue(&t, "Hard", "2");
        try testing.expect(t.value("Server") == null);
    }
    {
        var t = try fillTest(template, &.{
            .{ "form1.Status", "old" }, .{ "form1.Fixed", "30" }, .{ "form1.Soft", "7" },
            .{ "form1.Warn", "8" },     .{ "form1.Hard", "9" },
        }, .{});
        defer t.deinit();
        try expectValue(&t, "Status", "old");
        // form:ready ran before the given values were restored.
        try expectValue(&t, "Ready", "new");
        try expectValue(&t, "Fixed", "30");
        try expectValue(&t, "Soft", "7");
        try expectValue(&t, "Warn", "8");
        try expectValue(&t, "Hard", "2");
        try testing.expect(t.hasNote("form1[0].Warn[0]: the value given overrides its calculation"));
        try testing.expect(t.hasNote("form1[0].Hard[0]: the value given was replaced by its calculation"));
    }
    {
        // Without scripts, nothing runs.
        var t = try fillTest(template, &.{.{ "form1.Hard", "9" }}, .{ .scripts = false });
        defer t.deinit();
        try expectValue(&t, "Hard", "9");
        try testing.expect(t.value("Status") == null);
        try testing.expectEqual(@as(usize, 0), t.res.notes.len);
    }
}

test "validations" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <field name="Name"><validate nullTest="error"><message><text name="nullTest">Name is required</text></message></validate></field>
        \\ <field name="Other"><validate nullTest="warning"/></field>
        \\ <field name="Phone"><validate formatTest="error"><picture>text{999-9999}</picture></validate></field>
        \\ <field name="Phone2"><validate formatTest="error"><picture>text{999-9999}</picture></validate></field>
        \\ <field name="Qty"><value><integer/></value><validate><script contentType="application/x-javascript">this.rawValue &gt; 0</script>
        \\  <message><text name="scriptTest">Must be positive</text></message></validate></field>
        \\ <field name="Email"><validate scriptTest="warning"><script>At($, "@") &gt; 1</script></validate></field>
        \\ <field name="Good"><validate><script>1</script></validate></field>
        \\</subform>
    , &.{ .{ "form1.Phone", "5551234" }, .{ "form1.Phone2", "555-12" }, .{ "form1.Qty", "-1" }, .{ "form1.Email", "nobody" }, .{ "form1.Good", "x" } }, .{});
    defer t.deinit();
    try testing.expect(t.hasNote("form1[0].Name[0]: validation error: Name is required"));
    try testing.expect(t.hasNote("form1[0].Other[0]: validation warning: a value is required"));
    try testing.expect(!t.hasNote("form1[0].Phone[0]:"));
    try testing.expect(t.hasNote("form1[0].Phone2[0]: validation error: the value does not fit the pattern text{999-9999}"));
    try testing.expect(t.hasNote("form1[0].Qty[0]: validation error: Must be positive"));
    try testing.expect(t.hasNote("form1[0].Email[0]: validation warning: the value is not valid"));
    try testing.expect(!t.hasNote("Good"));
}

test "script errors, refused functions and budgets become notes" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <field name="Syntax"><calculate><script>1 +</script></calculate></field>
        \\ <field name="Unknown"><calculate><script contentType="application/x-javascript">
        \\  noSuch(1)</script></calculate></field>
        \\ <field name="Spin"><calculate><script contentType="application/x-javascript">while (true) {}</script></calculate></field>
        \\ <field name="SpinFc"><calculate><script>while (1) do endwhile</script></calculate></field>
        \\ <field name="Eval"><calculate><script>Eval("1+1")</script></calculate></field>
        \\ <field name="Get"><calculate><script>Get("http://example.com/")</script></calculate></field>
        \\ <field name="JsEval"><calculate><script contentType="application/x-javascript">eval("while (true) {}")</script></calculate></field>
        \\ <field name="FnDeep"><calculate><script contentType="application/x-javascript">var f = new Function("return f()"); f()</script></calculate></field>
        \\ <field name="EvalOk"><calculate><script contentType="application/x-javascript">eval("1 + 1") + new Function("a", "b", "return a * b")(2, 3)</script></calculate></field>
        \\ <field name="Deep"><calculate><script contentType="application/x-javascript">function f(n) { return f(n + 1); } f(0)</script></calculate></field>
        \\ <field name="Grow"><calculate><script contentType="application/x-javascript">var s = "x"; while (true) s += s;</script></calculate></field>
        \\ <field name="Hog"><calculate><script contentType="application/x-javascript">
        \\  var s = "x"; for (var i = 0; i &lt; 19; i++) s += s;
        \\  var a = []; while (true) a.push(s + a.length);
        \\ </script></calculate></field>
        \\ <field name="Add"><calculate><script contentType="application/x-javascript">form1._Row.addInstance(1)</script></calculate></field>
        \\ <field name="Ok"><calculate><script>"fine"</script></calculate></field>
        \\ <subform name="Row"/>
        \\</subform>
    , &.{}, .{});
    defer t.deinit();
    try expectValue(&t, "Ok", "fine");
    try testing.expect(t.hasNote("script error in form1[0].Syntax[0] (calculate, line 1)"));
    try testing.expect(t.hasNote("script error in form1[0].Unknown[0] (calculate, line 2): ReferenceError"));
    try testing.expect(t.hasNote("script error in form1[0].Spin[0] (calculate"));
    try testing.expect(t.hasNote("script error in form1[0].SpinFc[0] (calculate"));
    try testing.expect(t.hasNote("script error in form1[0].Eval[0]"));
    try testing.expect(t.hasNote("script error in form1[0].Get[0]"));
    try testing.expect(t.hasNote("script error in form1[0].JsEval[0]"));
    try testing.expect(t.hasNote("script error in form1[0].FnDeep[0]"));
    try expectValue(&t, "EvalOk", "8");
    try testing.expect(t.hasNote("script error in form1[0].Deep[0]"));
    try testing.expect(t.hasNote("script error in form1[0].Grow[0]"));
    try testing.expect(t.hasNote("script error in form1[0].Hog[0]"));
    try testing.expect(t.hasNote("script error in form1[0].Add[0]"));
    // Each error is reported once, though calculations ran twice.
    var n: usize = 0;
    for (t.res.notes) |note| {
        if (std.mem.indexOf(u8, note.text, "Spin[0]") != null) n += 1;
    }
    try testing.expectEqual(@as(usize, 1), n);
}

test "calculations that never settle" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <field name="N"><value><integer/></value><calculate><script>N + 1</script></calculate></field>
        \\</subform>
    , &.{}, .{});
    defer t.deinit();
    try expectValue(&t, "N", "10");
    try testing.expect(t.hasNote("calculations did not settle after 10 passes"));
}

test "script objects, host and dates" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <variables><script name="Lib" contentType="application/x-javascript">
        \\  var rate = 0.5;
        \\  function half(x) { return x * rate; }
        \\ </script></variables>
        \\ <field name="Half"><calculate><script contentType="application/x-javascript">Lib.half(9)</script></calculate></field>
        \\ <field name="Msg"><event activity="initialize"><script contentType="application/x-javascript">xfa.host.messageBox("hello")</script></event></field>
        \\ <field name="Today"><calculate><script>Num2Date(Date(), "YYYY-MM-DD")</script></calculate></field>
        \\ <field name="Year"><calculate><script contentType="application/x-javascript">new Date().getFullYear()</script></calculate></field>
        \\ <field name="Due"><calculate><script>Num2Date(Date2Num("2024-01-31", "YYYY-MM-DD") + 30, "YYYY-MM-DD")</script></calculate></field>
        \\ <field name="Fmt"><format><picture>num{$z,zz9.99}</picture></format><value><decimal/></value>
        \\  <calculate><script contentType="application/x-javascript">1234.5</script></calculate></field>
        \\ <field name="Shown"><calculate><script contentType="application/x-javascript">Fmt.formattedValue</script></calculate></field>
        \\ <field name="Choice"><ui><choiceList/></ui><items><text>Kenya</text></items><items save="1"><text>KE</text></items>
        \\  <calculate><script contentType="application/x-javascript">this.boundItem("Kenya")</script></calculate></field>
        \\</subform>
    , &.{}, .{ .now = 1709251200000 }); // 2024-03-01
    defer t.deinit();
    try expectValue(&t, "Half", "4.5");
    try expectValue(&t, "Today", "2024-03-01");
    try expectValue(&t, "Year", "2024");
    try expectValue(&t, "Due", "2024-03-01");
    try expectValue(&t, "Fmt", "1234.5");
    try expectValue(&t, "Shown", "$1,234.50");
    try expectValue(&t, "Choice", "KE");
    try testing.expect(t.hasNote("form1[0].Msg[0] (initialize): message: hello"));
}

test "forms without scripts are filled as before" {
    var t = try fillTest(
        \\<subform name="form1"><field name="A"/></subform>
    , &.{.{ "form1.A", "x" }}, .{});
    defer t.deinit();
    try expectValue(&t, "A", "x");
    try testing.expectEqual(@as(usize, 0), t.res.notes.len);
    try testing.expectEqual(@as(usize, 0), t.res.calculated);
}

test "data values follow their fields" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <field name="A"><calculate><script>5</script></calculate></field>
        \\ <field name="B"><calculate><script>$record.A + 1</script></calculate></field>
        \\ <field name="C"><calculate><script contentType="application/x-javascript">xfa.record.A.value + "!"</script></calculate></field>
        \\ <field name="D"><event activity="initialize"><script contentType="application/x-javascript">xfa.resolveNode("$record.D").value = "set"</script></event></field>
        \\ <field name="E"><calculate><script contentType="application/x-javascript">xfa.host.messageBox("once"); xfa.resolveNode("A[")</script></calculate></field>
        \\</subform>
    , &.{}, .{});
    defer t.deinit();
    try expectValue(&t, "A", "5");
    try expectValue(&t, "B", "6");
    try expectValue(&t, "C", "5!");
    try expectValue(&t, "D", "set");
    try testing.expect(t.hasNote("invalid SOM expression 'A['"));
    var n: usize = 0;
    for (t.res.notes) |note| {
        if (std.mem.indexOf(u8, note.text, "message: once") != null) n += 1;
    }
    try testing.expectEqual(@as(usize, 1), n);
}

test "note text is valid UTF-8, one line, bounded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("a b \u{fffd}\u{fffd}\u{fffd} é \u{fffd}", try cleanText(a, "a\nb \xed\xa0\x80 é \xff"));
    const long = try cleanText(a, &(@as([1000]u8, @splat('x'))));
    try testing.expectEqual(@as(usize, max_note + 3), long.len);
}
