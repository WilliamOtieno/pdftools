//! The JavaScript of AcroForm forms, run when a form is filled
//! (forms.setValues: `pdftools fill`, pdftk's fill_form, the editor's fill
//! operation): Acrobat's form scripting model, in the sandbox.
//!
//! Order of a fill:
//!   1. The document-level scripts (/Names /JavaScript, in name order) run
//!      once, after Acrobat's JavaScript library (acrojs.js: the constants,
//!      app and util, the AForm functions).
//!   2. For each value given, in the order of the data: the field's
//!      keystroke script (/AA /K) as Acrobat runs it when a value is
//!      committed (event.willCommit true, event.value the whole value), then
//!      its validate script (/AA /V). Either may change the value or reject
//!      it (event.rc = false): a rejected value is not set, the field keeps
//!      its own, and a note says why (what the script alerted). A check box
//!      or radio button the fill turns runs its mouse-up script (/AA /U), as
//!      a click does.
//!   3. Once the values are in, when anything changed, the calculate
//!      scripts (/AA /C) run once each in /AcroForm /CO order (fields with
//!      one that /CO leaves out follow in field order); a calculated value
//!      goes through the field's validate script before it is set.
//!   4. The format scripts (/AA /F) of the fields whose values changed set
//!      the text their appearances show (event.value), while /V keeps the
//!      value; those appearances, and those of fields whose look scripts
//!      changed, are drawn again.
//! `this.calculateNow()` asks for the calculation of step 3, and
//! `this.calculate = false` turns it off unless asked.
//!
//! Scripts see the Acrobat objects forms use: the document (`this`), its
//! fields, `event`, app, util, console, color, display and the other
//! constants (see the host functions below for the properties and methods).
//! Alerts and console output become notes; an alert is answered with its
//! first button (OK or Yes) and app.response with null. Nothing that would
//! reach outside the document runs (submitForm, mailDoc, print, saveAs,
//! importDataObject, app.launchURL, app.openDoc, ...): each call is a note.
//! Timers (app.setTimeOut, app.setInterval) never fire.
//!
//! All the scripts of a fill share one JavaScript context (js.Context):
//! the functions and variables of the document's scripts stay for the
//! field scripts. Every run is within sandbox.Limits (steps, calls, stack;
//! the context's memory is capped at run_memory, and a context that runs
//! out is made again); script errors are notes and never stop the fill.
//! The time scripts see is the fill's (Options.now), in UTC.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sandbox = @import("sandbox.zig");
const js = @import("js.zig");
const obj = @import("object.zig");
const document = @import("document.zig");
const forms = @import("forms.zig");
const textstr = @import("textstr.zig");
const nametree = @import("nametree.zig");
const meta = @import("meta.zig");
const xfascript = @import("xfascript.zig");
const Document = document.Document;
const Object = obj.Object;
const Dict = obj.Dict;
const HValue = sandbox.Value;
const Ref = sandbox.Ref;
const Diag = sandbox.Diag;

pub const Note = xfascript.Note;

/// What the functions behind the host objects fail with: a script error
/// or limit, or a damaged document (a script error for the script).
const Error = document.Error || sandbox.Error;

pub const Options = struct {
    /// The time scripts see, in milliseconds since 1970 (UTC).
    now: i64 = 0,
    limits: sandbox.Limits = .{},
};

pub const Result = struct {
    notes: []const Note = &.{},
    /// Fields whose values the scripts set (numbered as in the ScriptForm).
    changed: []const usize = &.{},
};

/// Acrobat's JavaScript library for forms.
const library = @embedFile("acrojs.js");

/// Most notes reported; the rest are counted.
const max_notes = 100;
/// Longest note, in bytes.
const max_note = 400;
/// What scripts may set in all (values and properties, counted with an
/// overhead for each change), so a runaway script cannot fill memory with
/// field changes before its step budget is gone.
const max_set_bytes = 16 << 20;
const set_overhead = 256;
/// Longest script chain followed (/Next actions).
const max_actions = 32;

const Trigger = enum {
    keystroke,
    validate,
    calculate,
    format,
    mouse_up,

    fn text(t: Trigger) []const u8 {
        return switch (t) {
            .keystroke => "keystroke",
            .validate => "validate",
            .calculate => "calculate",
            .format => "format",
            .mouse_up => "mouse up",
        };
    }

    fn eventName(t: Trigger) []const u8 {
        return switch (t) {
            .keystroke => "Keystroke",
            .validate => "Validate",
            .calculate => "Calculate",
            .format => "Format",
            .mouse_up => "Mouse Up",
        };
    }
};

/// A script and, once compiled, its syntax tree (null when it does not
/// compile).
const Code = struct {
    text: []const u8,
    script: ?js.Script = null,
    compiled: bool = false,
};

const DocScript = struct { name: []const u8, code: *Code };

const FieldInfo = struct {
    index: usize,
    kind: forms.Kind,
    k: ?*Code = null,
    v: ?*Code = null,
    c: ?*Code = null,
    f: ?*Code = null,
    /// Mouse-up scripts of the widgets.
    up: []?*Code = &.{},
    /// The value before the fill set it.
    before: ?[]const u8 = null,
    /// The fill set the value.
    given: bool = false,
    /// A script set the value.
    by_script: bool = false,
    /// A script changed how the field looks.
    restyled: bool = false,
    /// What the format script made of the value.
    shown: ?[]const u8 = null,
    drawn: bool = false,
    /// Script errors already noted.
    reported: std.EnumSet(Trigger) = .empty,
};

/// A widget of a field, as `getField("name.1")` names it.
const WidgetRef = struct { field: usize, widget: usize };

/// A field that is not terminal: its terminal fields.
const Group = struct { name: []const u8, members: []const usize };

const ref_doc: u8 = 1;
const ref_field: u8 = 2;
const ref_widget: u8 = 3;
const ref_group: u8 = 4;
const ref_event: u8 = 5;
const ref_info: u8 = 6;
const ref_host: u8 = 7;

const Event = struct {
    trigger: ?Trigger = null,
    target: ?usize = null,
    source: ?usize = null,
    value: HValue = .{ .string = "" },
    change: []const u8 = "",
    change_ex: []const u8 = "",
    will_commit: bool = false,
    rc: bool = true,
    sel_start: f64 = 0,
    sel_end: f64 = 0,
    commit_key: f64 = 0,
};

/// What is running, for notes.
const Where = union(enum) {
    library,
    doc: []const u8,
    open,
    field: struct { i: usize, t: Trigger },
};

pub const Runner = struct {
    form: *forms.ScriptForm,
    doc: *Document,
    gpa: Allocator,
    /// Lives as long as the fill.
    a: Allocator,
    opts: Options,
    budget: sandbox.Budget,
    d: Diag = .{},
    fields: []FieldInfo,
    /// Fields with calculate scripts, in calculation order.
    order: std.ArrayList(usize) = .empty,
    doc_scripts: []const DocScript,
    /// The JavaScript of the document's open action.
    open_code: ?*Code = null,
    library_code: Code = .{ .text = library },
    ctx: ?*js.Context = null,
    ctx_limit: sandbox.LimitedAllocator,
    ctx_arena: std.heap.ArenaAllocator,
    ev: Event = .{},
    where: Where = .library,
    notes: std.ArrayList(Note) = .empty,
    noted: std.StringHashMapUnmanaged(void) = .empty,
    dropped: usize = 0,
    /// Alerts held back while a keystroke or validate script runs: the
    /// message of a rejection.
    holding: bool = false,
    alerts: std.ArrayList([]const u8) = .empty,
    stopped: bool = false,
    calc_enabled: bool = true,
    calc_requested: bool = false,
    in_calc: bool = false,
    /// The field the fill set last (event.source of calculations).
    source: ?usize = null,
    set_bytes: usize = 0,
    widget_refs: std.AutoHashMapUnmanaged(u64, *WidgetRef) = .empty,
    groups: std.StringHashMapUnmanaged(*Group) = .empty,

    pub fn deinit(r: *Runner) void {
        r.dropContext();
    }

    fn host(r: *Runner) sandbox.Host {
        return .{ .ctx = r, .vt = &vtable };
    }

    // Notes

    fn note(r: *Runner, level: Note.Level, comptime fmt: []const u8, args: anytype) !void {
        if (r.notes.items.len >= max_notes) {
            r.dropped += 1;
            return;
        }
        const text = try cleanText(r.a, try std.fmt.allocPrint(r.a, fmt, args));
        const gop = try r.noted.getOrPut(r.a, text);
        if (gop.found_existing) return;
        try r.notes.append(r.a, .{ .level = level, .text = text });
    }

    /// "Total (calculate)", "document script 'init'".
    fn whereText(r: *Runner, w: Where) ![]const u8 {
        return switch (w) {
            .library => "the AcroForm script library",
            .doc => |name| try std.fmt.allocPrint(r.a, "document script '{s}'", .{name}),
            .open => "the document's open action",
            .field => |f| try std.fmt.allocPrint(r.a, "{s} ({s})", .{ r.form.name(f.i), f.t.text() }),
        };
    }

    fn scriptError(r: *Runner, w: Where, msg: []const u8, line: u32) !void {
        switch (w) {
            .field => |f| {
                const fi = &r.fields[f.i];
                if (fi.reported.contains(f.t)) return;
                fi.reported.insert(f.t);
                if (line > 0) {
                    try r.note(.warning, "script error in {s} ({s}, line {d}): {s}", .{ r.form.name(f.i), f.t.text(), line, msg });
                } else try r.note(.warning, "script error in {s} ({s}): {s}", .{ r.form.name(f.i), f.t.text(), msg });
            },
            else => {
                const where = try r.whereText(w);
                if (line > 0) {
                    try r.note(.warning, "script error in {s}, line {d}: {s}", .{ where, line, msg });
                } else try r.note(.warning, "script error in {s}: {s}", .{ where, msg });
            },
        }
    }

    fn halt(r: *Runner, why: []const u8) !void {
        if (!r.stopped) try r.note(.warning, "scripts stopped: {s}", .{why});
        r.stopped = true;
    }

    /// A message from a script: held back while a keystroke or validate
    /// script runs, else a note.
    fn message(r: *Runner, text: []const u8) !void {
        if (r.holding) {
            if (r.alerts.items.len < 8) try r.alerts.append(r.a, try cleanText(r.a, text));
            return;
        }
        try r.note(.info, "{s}: message: {s}", .{ try r.whereText(r.where), text });
    }

    fn flushAlerts(r: *Runner) !void {
        for (r.alerts.items) |t| try r.note(.info, "{s}: message: {s}", .{ try r.whereText(r.where), t });
        r.alerts.clearRetainingCapacity();
    }

    fn alertText(r: *Runner) ![]const u8 {
        if (r.alerts.items.len == 0) return "";
        return std.fmt.allocPrint(r.a, " ({s})", .{try std.mem.join(r.a, "; ", r.alerts.items)});
    }

    /// Count a change a script makes against max_set_bytes.
    fn account(r: *Runner, len: usize) sandbox.Error!void {
        r.set_bytes += len + set_overhead;
        if (r.set_bytes > max_set_bytes) {
            r.halt("the scripts changed the form too often") catch {};
            r.d.message = "the scripts changed the form too often";
            return error.ScriptError;
        }
    }

    // Running

    fn dropContext(r: *Runner) void {
        if (r.ctx == null) return;
        r.ctx_arena.deinit();
        r.ctx = null;
    }

    /// The JavaScript context of the fill, made (with the library and the
    /// document's scripts run in it) when first needed.
    fn context(r: *Runner) Allocator.Error!?*js.Context {
        if (r.ctx) |c| return c;
        if (r.stopped) return null;
        r.ctx_limit = .init(r.gpa, r.opts.limits.run_memory);
        r.ctx_arena = .init(r.ctx_limit.allocator());
        r.ctx = js.Context.init(r.ctx_arena.allocator(), r.host(), &r.budget, &r.d) catch {
            r.ctx_arena.deinit();
            r.ctx = null;
            try r.halt("no memory for the scripts");
            return null;
        };
        if (!try r.run(.library, &r.library_code)) {
            try r.halt("the AcroForm script library failed");
            return null;
        }
        for (r.doc_scripts) |ds| _ = try r.run(.{ .doc = ds.name }, ds.code);
        if (r.open_code) |code| _ = try r.run(.open, code);
        return r.ctx;
    }

    fn compile(r: *Runner, w: Where, code: *Code) Allocator.Error!?js.Script {
        if (code.compiled) return code.script;
        code.compiled = true;
        var d: Diag = .{};
        code.script = js.parse(r.a, code.text, &d) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ScriptError => {
                try r.scriptError(w, d.message, d.line);
                return null;
            },
        };
        return code.script;
    }

    /// Run a script in the fill's context; false when it failed (noted)
    /// or did not run.
    fn run(r: *Runner, w: Where, code: *Code) Allocator.Error!bool {
        if (r.stopped) return false;
        if (r.budget.exhausted()) {
            try r.halt("the form's scripts used up their step budget");
            return false;
        }
        const script = (try r.compile(w, code)) orelse return false;
        const ctx = (try r.context()) orelse return false;
        const saved = r.where;
        r.where = w;
        defer r.where = saved;
        r.d = .{};
        r.budget.begin();
        _ = ctx.run(script) catch |e| {
            if (r.stopped) return false;
            const msg = switch (e) {
                error.ScriptError => r.d.message,
                else => sandbox.describe(e),
            };
            try r.scriptError(w, msg, r.d.line);
            // A context out of memory is made again for the next script.
            if (e == error.OutOfMemory) r.dropContext();
            return false;
        };
        return true;
    }

    /// Run a field's script for an event; null when it failed or did not
    /// run, else whether it accepted (event.rc).
    fn fire(r: *Runner, i: usize, t: Trigger, code: *Code, ev: Event) !?bool {
        r.ev = ev;
        r.ev.trigger = t;
        r.ev.target = i;
        r.ev.rc = true;
        if (!try r.run(.{ .field = .{ .i = i, .t = t } }, code)) return null;
        return r.ev.rc;
    }

    // Values

    /// The value as text: a button's state ("Off" when off), several
    /// selections joined by commas.
    fn valueText(r: *Runner, a: Allocator, i: usize) ![]const u8 {
        const vals = try r.form.values(a, i);
        return switch (r.fields[i].kind) {
            .checkbox, .radio => if (vals.len > 0) vals[0] else "Off",
            else => switch (vals.len) {
                0 => "",
                1 => vals[0],
                else => try std.mem.join(a, ",", vals),
            },
        };
    }

    /// The value as scripts see it: a number when the text is one (text
    /// and choice fields), an array of several selections, else text.
    fn typedValue(r: *Runner, a: Allocator, i: usize) !HValue {
        const fi = &r.fields[i];
        const vals = try r.form.values(a, i);
        if (fi.kind == .list and vals.len > 1) {
            const out = try a.alloc(HValue, vals.len);
            for (vals, out) |v, *o| o.* = .{ .string = v };
            return .{ .array = out };
        }
        return typed(fi.kind, try r.valueText(a, i));
    }

    /// Text for a value a script gives, from `a`.
    fn textOf(r: *Runner, a: Allocator, v: HValue, depth: usize) Error![]const u8 {
        return switch (v) {
            .undefined, .null => "",
            .boolean => |b| if (b) "true" else "false",
            .number => |x| try js.numberToString(a, x),
            .string => |s| s,
            .array => |items| blk: {
                if (depth > 8) break :blk "";
                var out: std.ArrayList(u8) = .empty;
                for (items, 0..) |x, n| {
                    if (n > 0) try out.append(a, ',');
                    try out.appendSlice(a, try r.textOf(a, x, depth + 1));
                }
                break :blk out.items;
            },
            .ref => |ref| if (r.fieldOf(ref)) |i| try r.valueText(a, i) else "[object Object]",
            .object => "[object Object]",
            .list, .method, .script => "",
        };
    }

    /// Set a value from a script (drawn when the scripts are done).
    fn setValue(r: *Runner, a: Allocator, i: usize, v: HValue) !void {
        const fi = &r.fields[i];
        switch (fi.kind) {
            .pushbutton, .signature, .unknown => return,
            else => {},
        }
        var fv: forms.FieldValue = .{ .name = r.form.name(i), .value = "" };
        if (v == .array and fi.kind == .list) {
            const items = v.array;
            const vals = try r.a.alloc([]const u8, items.len);
            var len: usize = 0;
            for (items, vals) |x, *o| {
                o.* = try r.a.dupe(u8, try r.textOf(a, x, 0));
                len += o.len;
            }
            try r.account(len + vals.len * 32);
            fv.values = vals;
            if (vals.len > 0) fv.value = vals[0];
        } else {
            const t = try r.textOf(a, v, 0);
            try r.account(t.len);
            fv.value = try r.a.dupe(u8, t);
        }
        if (fi.kind == .checkbox or fi.kind == .radio) {
            if (std.mem.eql(u8, fv.value, "true")) fv.checked = true;
            if (std.mem.eql(u8, fv.value, "false")) fv.checked = false;
        }
        try r.form.set(i, fv);
        fi.by_script = true;
    }

    // The fill

    /// Before a value given by the fill is set: the field's keystroke and
    /// validate scripts. The value to set, or null when a script rejected
    /// it (noted).
    pub fn commit(r: *Runner, i: usize, fv: forms.FieldValue) !?forms.FieldValue {
        const fi = &r.fields[i];
        fi.before = try r.valueText(r.a, i);
        r.source = i;
        if (fi.kind != .text and fi.kind != .combo and fi.kind != .list) return fv;
        if ((fi.k == null and fi.v == null) or fv.values.len > 1) return fv;
        var value = if (fv.values.len == 1) fv.values[0] else fv.value;
        if (fi.k) |code| {
            r.holding = true;
            const ok = try r.fire(i, .keystroke, code, .{
                .source = i,
                .value = .{ .string = value },
                .will_commit = true,
                .commit_key = 2,
                .sel_start = @floatFromInt(value.len),
                .sel_end = @floatFromInt(value.len),
            });
            r.holding = false;
            if (ok) |accepted| {
                if (!accepted) {
                    try r.rejected(i, .keystroke, value);
                    return null;
                }
                value = try r.a.dupe(u8, try r.textOf(r.a, r.ev.value, 0));
            }
            r.where = .{ .field = .{ .i = i, .t = .keystroke } };
            try r.flushAlerts();
        }
        if (fi.v) |code| {
            if (!try r.validate(i, code, value, false)) return null;
        }
        var out = fv;
        out.value = value;
        out.values = &.{};
        return out;
    }

    /// Run a validate script on a new value; false when it was rejected
    /// (noted).
    fn validate(r: *Runner, i: usize, code: *Code, value: []const u8, calculated: bool) !bool {
        r.holding = true;
        const ok = try r.fire(i, .validate, code, .{
            .source = if (calculated) r.source else i,
            .value = typed(r.fields[i].kind, value),
            .will_commit = true,
        });
        r.holding = false;
        if (ok) |accepted| if (!accepted) {
            if (calculated) {
                try r.note(.warning, "{s}: the calculated value '{s}' was rejected by its validate script{s}; the field keeps its value", .{ r.form.name(i), value, try r.alertText() });
                r.alerts.clearRetainingCapacity();
            } else try r.rejected(i, .validate, value);
            return false;
        };
        r.where = .{ .field = .{ .i = i, .t = .validate } };
        try r.flushAlerts();
        return true;
    }

    fn rejected(r: *Runner, i: usize, t: Trigger, value: []const u8) !void {
        try r.note(.warning, "{s}: '{s}' was rejected by its {s} script{s}; the field keeps its value", .{ r.form.name(i), value, t.text(), try r.alertText() });
        r.alerts.clearRetainingCapacity();
    }

    /// After the fill set a value: a check box or radio button it turned
    /// runs its mouse-up script.
    pub fn changed(r: *Runner, i: usize) !void {
        const fi = &r.fields[i];
        fi.given = true;
        if (fi.kind != .checkbox and fi.kind != .radio) return;
        const state = try r.valueText(r.a, i);
        if (fi.before) |b| if (std.mem.eql(u8, b, state)) return;
        var w: usize = 0;
        for (0..r.form.widgetCount(i)) |n| {
            if (try r.form.onState(r.a, i, n)) |on| if (std.mem.eql(u8, on, state)) {
                w = n;
                break;
            };
        }
        if (w >= fi.up.len) return;
        const code = fi.up[w] orelse return;
        _ = try r.fire(i, .mouse_up, code, .{ .source = i, .value = .{ .string = state } });
    }

    /// The calculations, once: each calculate script in order.
    fn calculate(r: *Runner) !void {
        if (r.in_calc) return;
        r.in_calc = true;
        defer r.in_calc = false;
        r.calc_requested = false;
        var n: usize = 0;
        while (n < r.order.items.len) : (n += 1) {
            if (r.stopped) break;
            const i = r.order.items[n];
            const fi = &r.fields[i];
            const code = fi.c orelse continue;
            const before = try r.valueText(r.a, i);
            const accepted = (try r.fire(i, .calculate, code, .{
                .source = r.source,
                .value = try r.typedValue(r.a, i),
            })) orelse continue;
            if (!accepted) continue;
            const value = try r.a.dupe(u8, try r.textOf(r.a, r.ev.value, 0));
            if (std.mem.eql(u8, value, before)) continue;
            if (fi.v) |vcode| if (!try r.validate(i, vcode, value, true)) continue;
            try r.account(value.len);
            try r.form.set(i, .{ .name = r.form.name(i), .value = value });
            fi.by_script = true;
        }
    }

    /// The calculations, formats and appearances once the fill's values
    /// are set; the notes.
    pub fn finish(r: *Runner) !Result {
        var any = r.calc_requested;
        for (r.fields) |fi| any = any or fi.given or fi.by_script;
        if (any and (r.calc_enabled or r.calc_requested)) try r.calculate();

        // Formats, and appearances.
        for (r.fields, 0..) |*fi, i| {
            if (!(fi.given or fi.by_script or fi.restyled)) continue;
            switch (fi.kind) {
                .text, .combo => if (fi.f) |code| {
                    const raw = try r.valueText(r.a, i);
                    if (try r.fire(i, .format, code, .{ .source = r.source, .value = .{ .string = raw }, .will_commit = true })) |ok| {
                        if (ok) fi.shown = try r.a.dupe(u8, try r.textOf(r.a, r.ev.value, 0));
                    }
                },
                .list => {},
                else => continue,
            }
            if (fi.shown != null or fi.restyled or fi.by_script) {
                try r.form.redraw(i, fi.shown);
                fi.drawn = true;
                fi.restyled = false;
            }
        }
        // Looks a later format script changed.
        for (r.fields, 0..) |*fi, i| if (fi.restyled) {
            try r.form.redraw(i, fi.shown);
            fi.restyled = false;
        };

        var changed_fields: std.ArrayList(usize) = .empty;
        var names: std.ArrayList(u8) = .empty;
        for (r.fields, 0..) |fi, i| if (fi.by_script) {
            if (changed_fields.items.len < 10) {
                if (changed_fields.items.len > 0) try names.appendSlice(r.a, ", ");
                try names.appendSlice(r.a, r.form.name(i));
            } else if (changed_fields.items.len == 10) try names.appendSlice(r.a, ", ...");
            try changed_fields.append(r.a, i);
        };
        const da = r.doc.allocator();
        var out: std.ArrayList(Note) = .empty;
        if (changed_fields.items.len > 0) {
            const t = try std.fmt.allocPrint(da, "scripts set {d} field(s): {s}", .{ changed_fields.items.len, names.items });
            try out.append(da, .{ .level = .info, .text = t });
        }
        for (r.notes.items) |n| try out.append(da, .{ .level = n.level, .text = try da.dupe(u8, n.text) });
        if (r.dropped > 0) try out.append(da, .{ .level = .info, .text = try std.fmt.allocPrint(da, "{d} more note(s) from scripts not shown", .{r.dropped}) });
        return .{ .notes = out.items, .changed = changed_fields.items };
    }

    // Host objects

    fn fieldRef(r: *Runner, i: usize) Ref {
        return .{ .ptr = &r.fields[i], .kind = ref_field };
    }

    fn selfRef(r: *Runner, kind: u8) Ref {
        return .{ .ptr = r, .kind = kind };
    }

    /// The field of a field or widget object.
    fn fieldOf(r: *Runner, ref: Ref) ?usize {
        _ = r;
        return switch (ref.kind) {
            ref_field => @as(*FieldInfo, @ptrCast(@alignCast(ref.ptr))).index,
            ref_widget => @as(*WidgetRef, @ptrCast(@alignCast(ref.ptr))).field,
            else => null,
        };
    }

    /// getField: a field, a widget ("name.0"), or a field's parent.
    fn getField(r: *Runner, name: []const u8) Error!HValue {
        if (r.form.indexOf(name)) |i| return .{ .ref = r.fieldRef(i) };
        // Looking for a parent field goes through all fields.
        try r.budget.step(r.form.count() / 8 + name.len / 64);
        if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
            const n = std.fmt.parseInt(usize, name[dot + 1 ..], 10) catch null;
            if (n) |w| if (r.form.indexOf(name[0..dot])) |i| if (w < r.form.widgetCount(i)) {
                const key = (@as(u64, i) << 20) | w;
                const gop = try r.widget_refs.getOrPut(r.a, key);
                if (!gop.found_existing) {
                    const wr = try r.a.create(WidgetRef);
                    wr.* = .{ .field = i, .widget = w };
                    gop.value_ptr.* = wr;
                }
                return .{ .ref = .{ .ptr = gop.value_ptr.*, .kind = ref_widget } };
            };
        }
        if (try r.group(name)) |g| return .{ .ref = .{ .ptr = g, .kind = ref_group } };
        return .null;
    }

    fn group(r: *Runner, name: []const u8) !?*Group {
        if (name.len == 0) return null;
        if (r.groups.get(name)) |g| return g;
        var members: std.ArrayList(usize) = .empty;
        for (0..r.form.count()) |i| {
            const n = r.form.name(i);
            if (n.len > name.len and std.mem.startsWith(u8, n, name) and n[name.len] == '.') try members.append(r.a, i);
        }
        // A parent field is a prefix of a field's name, so there are no
        // more of them than fields to remember.
        if (members.items.len == 0) return null;
        const key = try r.a.dupe(u8, name);
        const g = try r.a.create(Group);
        g.* = .{ .name = key, .members = members.items };
        try r.groups.put(r.a, key, g);
        return g;
    }

    fn me(ctx: *anyopaque) *Runner {
        return @ptrCast(@alignCast(ctx));
    }

    const vtable: sandbox.Host.VTable = .{
        .this = struct {
            fn f(ctx: *anyopaque) ?Ref {
                return me(ctx).selfRef(ref_doc);
            }
        }.f,
        .lookup = struct {
            fn f(ctx: *anyopaque, a: Allocator, name: []const u8, _: sandbox.Index) sandbox.Error!?HValue {
                const r = me(ctx);
                if (eql(name, "event")) return .{ .ref = r.selfRef(ref_event) };
                if (eql(name, "__pdftools")) return .{ .ref = r.selfRef(ref_host) };
                return r.docGet(a, name) catch |e| r.hostErr(e);
            }
        }.f,
        .step = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref, _: sandbox.Step) sandbox.Error![]const Ref {
                return &.{};
            }
        }.f,
        .get = struct {
            fn f(ctx: *anyopaque, a: Allocator, o: Ref, name: []const u8) sandbox.Error!?HValue {
                const r = me(ctx);
                try r.budget.step(1);
                const res = switch (o.kind) {
                    ref_doc => r.docGet(a, name),
                    ref_field, ref_widget => r.fieldGet(a, o, name),
                    ref_group => r.groupGet(a, o, name),
                    ref_event => r.eventGet(a, name),
                    ref_info => r.infoGet(a, name),
                    ref_host => return if (hostMethod(name)) .{ .method = .{ .obj = o, .name = name } } else null,
                    else => return null,
                };
                return res catch |e| r.hostErr(e);
            }
        }.f,
        .set = struct {
            fn f(ctx: *anyopaque, a: Allocator, o: Ref, name: []const u8, v: HValue) sandbox.Error!bool {
                const r = me(ctx);
                try r.budget.step(1);
                const res = switch (o.kind) {
                    ref_doc => r.docSet(name, v),
                    ref_field, ref_widget => r.fieldSet(a, o, name, v),
                    ref_group => r.groupSet(a, o, name, v),
                    ref_event => r.eventSet(name, v),
                    ref_info => r.infoSet(a, name, v),
                    else => return false,
                };
                return res catch |e| r.hostErr(e);
            }
        }.f,
        .value = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref) sandbox.Error!?HValue {
                return null;
            }
        }.f,
        .assign = struct {
            fn f(_: *anyopaque, _: Allocator, _: Ref, _: HValue) sandbox.Error!bool {
                return false;
            }
        }.f,
        .call = struct {
            fn f(ctx: *anyopaque, a: Allocator, o: Ref, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
                const r = me(ctx);
                try r.budget.step(1);
                const res = switch (o.kind) {
                    ref_doc => r.docCall(a, name, args),
                    ref_field, ref_widget => r.fieldCall(a, o, name, args),
                    ref_group => r.groupCall(a, o, name, args),
                    ref_host => r.hostCall(a, name, args),
                    else => return null,
                };
                return res catch |e| r.hostErr(e);
            }
        }.f,
        .now = struct {
            fn f(ctx: *anyopaque) i64 {
                return me(ctx).opts.now;
            }
        }.f,
        .diag = struct {
            fn f(ctx: *anyopaque) *Diag {
                return &me(ctx).d;
            }
        }.f,
        .note = struct {
            fn f(ctx: *anyopaque, t: []const u8) void {
                me(ctx).message(t) catch {};
            }
        }.f,
        .structured = true,
    };

    /// Host errors raise exceptions scripts can catch.
    fn fail(r: *Runner, msg: []const u8) sandbox.Error {
        r.d.message = msg;
        return error.ScriptError;
    }

    /// A host function's error for the script: its own, or a script error
    /// for a damaged document.
    fn hostErr(r: *Runner, e: Error) sandbox.Error {
        inline for (comptime @typeInfo(sandbox.Error).error_set.error_names.?) |n| {
            if (e == @field(anyerror, n)) return @field(sandbox.Error, n);
        }
        return r.fail("the document's form is damaged");
    }

    // The document

    fn docGet(r: *Runner, a: Allocator, name: []const u8) Error!?HValue {
        if (docMethod(name)) return .{ .method = .{ .obj = r.selfRef(ref_doc), .name = name } };
        if (eql(name, "numFields")) return num(r.form.count());
        if (eql(name, "numPages")) return num(r.doc.pageCount() catch 0);
        if (eql(name, "info")) return .{ .ref = r.selfRef(ref_info) };
        if (eql(name, "calculate")) return .{ .boolean = r.calc_enabled };
        if (eql(name, "dirty")) return .{ .boolean = false };
        if (eql(name, "pageNum")) return num(0);
        if (eql(name, "path")) return str("/document.pdf");
        if (eql(name, "documentFileName")) return str("document.pdf");
        if (eql(name, "URL")) return str("file:///document.pdf");
        if (eql(name, "filesize")) return num(0);
        if (eql(name, "external") or eql(name, "hidden") or eql(name, "delay") or eql(name, "disclosed") or eql(name, "requiresFullSave")) return .{ .boolean = false };
        if (eql(name, "layout")) return str("SinglePage");
        if (eql(name, "zoom")) return num(100);
        if (eql(name, "zoomType")) return str("NoVary");
        if (eql(name, "numTemplates")) return num(0);
        if (eql(name, "baseURL") or eql(name, "metadata")) return str("");
        if (eql(name, "permStatusReady")) return .{ .boolean = true };
        if (eql(name, "mouseX") or eql(name, "mouseY")) return num(0);
        for (info_props) |p| if (eql(name, p[0])) return r.infoGet(a, p[1]);
        return null;
    }

    fn docSet(r: *Runner, name: []const u8, v: HValue) Error!bool {
        if (eql(name, "calculate")) {
            r.calc_enabled = truthy(v);
            return true;
        }
        if (eql(name, "dirty") or eql(name, "pageNum") or eql(name, "zoom") or eql(name, "zoomType") or
            eql(name, "layout") or eql(name, "delay") or eql(name, "hidden") or eql(name, "disclosed")) return true;
        for (info_props) |p| if (eql(name, p[0])) return r.infoSet(r.a, p[1], v);
        return false;
    }

    fn docCall(r: *Runner, a: Allocator, name: []const u8, args: []const HValue) Error!?HValue {
        if (eql(name, "getField")) {
            const n = try r.textOf(a, arg(args, 0), 0);
            return try r.getField(n);
        }
        if (eql(name, "getNthFieldName")) {
            const x = number(arg(args, 0)) orelse return .null;
            if (!(x >= 0 and x < @as(f64, @floatFromInt(r.form.count())))) return .null;
            return str(r.form.name(@intFromFloat(x)));
        }
        if (eql(name, "calculateNow")) {
            r.calc_requested = true;
            return .undefined;
        }
        if (eql(name, "resetForm")) {
            try r.resetForm(a, arg(args, 0));
            return .undefined;
        }
        if (eql(name, "getPageBox")) return r.pageBox(a, args);
        if (eql(name, "getPageRotation")) {
            const p = r.pageArg(args, 0) orelse return num(0);
            const page = r.doc.pageDict(p) catch return num(0);
            return num(@as(f64, @floatFromInt(r.doc.pageRotation(page) catch 0)));
        }
        if (eql(name, "getPageNumWords")) return num(0);
        if (eql(name, "getPageNthWord")) return str("");
        if (eql(name, "getPageLabel")) {
            const p = r.pageArg(args, 0) orelse 0;
            return .{ .string = try std.fmt.allocPrint(a, "{d}", .{p + 1}) };
        }
        if (eql(name, "setAction")) {
            try r.docAction(try r.textOf(a, arg(args, 0), 0), try r.textOf(a, arg(args, 1), 0));
            return .undefined;
        }
        if (eql(name, "addScript")) {
            try r.addScript(try r.textOf(a, arg(args, 0), 0), try r.textOf(a, arg(args, 1), 0));
            return .undefined;
        }
        if (eql(name, "getLinks")) return .{ .array = &.{} };
        for (doc_null) |n| if (eql(name, n)) return .null;
        for (doc_quiet) |n| if (eql(name, n)) return .undefined;
        for (doc_outside) |n| if (eql(name, n)) {
            try r.outside(name, try r.detailOf(a, args));
            return if (eql(name, "addField") or eql(name, "createDataObject")) .null else .undefined;
        };
        return null;
    }

    /// The page a page number argument names (0 when not given).
    fn pageArg(r: *Runner, args: []const HValue, n: usize) ?usize {
        const x = number(arg(args, n)) orelse 0;
        const count = r.doc.pageCount() catch return null;
        if (!(x >= 0 and x < @as(f64, @floatFromInt(count)))) return null;
        return @intFromFloat(x);
    }

    /// getPageBox(cBox, nPage): [left, top, right, bottom].
    fn pageBox(r: *Runner, a: Allocator, args: []const HValue) Error!?HValue {
        const which = try r.textOf(a, arg(args, 0), 0);
        const p = r.pageArg(args, 1) orelse return .null;
        const page = r.doc.pageDict(p) catch return .null;
        const box = if (which.len == 0 or eql(which, "Crop")) r.doc.pageCropBox(page) catch return .null else r.doc.pageMediaBox(page) catch return .null;
        const out = try a.alloc(HValue, 4);
        out[0] = .{ .number = box[0] };
        out[1] = .{ .number = box[3] };
        out[2] = .{ .number = box[2] };
        out[3] = .{ .number = box[1] };
        return .{ .array = out };
    }

    /// A note for a call that would reach outside the document.
    fn outside(r: *Runner, name: []const u8, detail: []const u8) !void {
        if (detail.len > 0) {
            try r.note(.info, "{s}: {s} ({s}) was not performed", .{ try r.whereText(r.where), name, detail });
        } else try r.note(.info, "{s}: {s} was not performed", .{ try r.whereText(r.where), name });
    }

    /// What a call is about, for its note: a URL, address or path.
    fn detailOf(r: *Runner, a: Allocator, args: []const HValue) ![]const u8 {
        const first = arg(args, 0);
        switch (first) {
            .object => |members| for ([_][]const u8{ "cURL", "cTo", "cPath", "cDIPath", "cName" }) |key| {
                for (members) |m| if (eql(m.key, key)) {
                    const t = try r.textOf(a, m.value, 0);
                    if (t.len > 0) return t;
                };
            },
            .string => |s| return s,
            else => {},
        }
        return "";
    }

    fn resetForm(r: *Runner, a: Allocator, which: HValue) !void {
        var targets: std.ArrayList(usize) = .empty;
        switch (which) {
            .undefined, .null => for (0..r.form.count()) |i| try targets.append(a, i),
            else => {
                var names: std.ArrayList([]const u8) = .empty;
                switch (which) {
                    .array => |items| for (items) |x| try names.append(a, try r.textOf(a, x, 0)),
                    else => {
                        var it = std.mem.splitScalar(u8, try r.textOf(a, which, 0), ',');
                        while (it.next()) |n| try names.append(a, std.mem.trim(u8, n, " "));
                    },
                }
                for (names.items) |n| {
                    if (r.form.indexOf(n)) |i| {
                        try targets.append(a, i);
                    } else if (try r.group(n)) |g| try targets.appendSlice(a, g.members);
                }
            },
        }
        for (targets.items) |i| {
            const fi = &r.fields[i];
            const defaults = try r.form.defaults(r.a, i);
            var fv: forms.FieldValue = .{ .name = r.form.name(i), .value = if (defaults.len > 0) defaults[0] else "" };
            switch (fi.kind) {
                .pushbutton, .signature, .unknown => continue,
                .checkbox, .radio => if (defaults.len == 0) {
                    fv.value = "Off";
                },
                .list => if (defaults.len > 1) {
                    fv.values = defaults;
                },
                else => {},
            }
            if (std.mem.eql(u8, try r.valueText(a, i), try r.textOf(a, .{ .string = fv.value }, 0)) and fv.values.len == 0) continue;
            try r.account(fv.value.len);
            try r.form.set(i, fv);
            fi.by_script = true;
        }
        r.calc_requested = true;
    }

    /// this.setAction: a document action (WillClose, WillSave, DidSave,
    /// WillPrint, DidPrint) written into the catalog's /AA.
    fn docAction(r: *Runner, trigger: []const u8, script: []const u8) !void {
        const keys = [_][2][]const u8{ .{ "WillClose", "WC" }, .{ "WillSave", "WS" }, .{ "DidSave", "DS" }, .{ "WillPrint", "WP" }, .{ "DidPrint", "DP" } };
        for (keys) |k| if (eql(trigger, k[0])) {
            try r.account(script.len);
            const cat = r.doc.catalog() catch return r.fail("the document has no catalog");
            const aa = try ensureDict(r.doc, cat, "AA");
            try aa.put(r.doc.allocator(), k[1], try r.jsAction(script));
            return;
        };
        return r.fail("setAction: unknown trigger");
    }

    /// this.addScript: a document-level script written into /Names
    /// /JavaScript (it runs when the document is next opened).
    fn addScript(r: *Runner, name: []const u8, script: []const u8) !void {
        try r.account(script.len + name.len);
        const doc = r.doc;
        const da = doc.allocator();
        const cat = doc.catalog() catch return r.fail("the document has no catalog");
        const names = try ensureDict(doc, cat, "Names");
        var entries: std.ArrayList(nametree.NameEntry) = .empty;
        if (doc.getDict(names, "JavaScript") catch null) |tree| {
            const old = nametree.flattenNames(doc, r.a, tree) catch &.{};
            try entries.appendSlice(r.a, old);
        }
        const key = try textstr.fromUtf8(da, name);
        const action = try r.jsAction(script);
        var replaced = false;
        for (entries.items) |*e| if (std.mem.eql(u8, e.key, key)) {
            e.value = action;
            replaced = true;
        };
        if (!replaced) try entries.append(r.a, .{ .key = key, .value = action });
        const tree = nametree.buildNames(doc, entries.items) catch return r.fail("cannot write the document's scripts");
        try names.put(da, "JavaScript", .{ .dict = tree });
    }

    fn jsAction(r: *Runner, script: []const u8) !Object {
        const da = r.doc.allocator();
        const d = try Dict.create(da);
        try d.put(da, "S", .{ .name = "JavaScript" });
        try d.put(da, "JS", Object.str(try textstr.fromUtf8(da, script)));
        return .{ .dict = d };
    }

    // Document information (this.info)

    fn infoKey(a: Allocator, name: []const u8) ![]const u8 {
        // info.title and info.Title are the same entry.
        if (name.len == 0 or !std.ascii.isLower(name[0])) return name;
        const k = try a.dupe(u8, name);
        k[0] = std.ascii.toUpper(k[0]);
        if (eql(k, "CreationDate") or eql(k, "ModDate")) return k;
        if (eql(k, "Creationdate")) return "CreationDate";
        if (eql(k, "Moddate")) return "ModDate";
        return k;
    }

    fn infoGet(r: *Runner, a: Allocator, name: []const u8) Error!?HValue {
        const key = try infoKey(a, name);
        const info = (r.doc.info() catch null) orelse return str("");
        const v = (r.doc.getObj(info, key) catch null) orelse return str("");
        const s = v.asString() orelse return str("");
        return .{ .string = try forms.decodeText(a, s) };
    }

    fn infoSet(r: *Runner, a: Allocator, name: []const u8, v: HValue) Error!bool {
        const key = try infoKey(a, name);
        const t = try r.textOf(a, v, 0);
        try r.account(t.len);
        meta.setInfo(r.doc, key, t) catch return r.fail("cannot set the document information");
        return true;
    }

    // event

    fn eventGet(r: *Runner, a: Allocator, name: []const u8) Error!?HValue {
        _ = a;
        const ev = &r.ev;
        if (eql(name, "value")) return ev.value;
        if (eql(name, "rc")) return .{ .boolean = ev.rc };
        if (eql(name, "change")) return str(ev.change);
        if (eql(name, "changeEx")) return str(ev.change_ex);
        if (eql(name, "willCommit")) return .{ .boolean = ev.will_commit };
        if (eql(name, "name")) return str(if (ev.trigger) |t| t.eventName() else "Open");
        if (eql(name, "type")) return str(if (ev.trigger != null) "Field" else "Doc");
        if (eql(name, "target")) return if (ev.trigger != null) (if (ev.target) |i| HValue{ .ref = r.fieldRef(i) } else .null) else .{ .ref = r.selfRef(ref_doc) };
        if (eql(name, "targetName")) return if (ev.trigger != null) (if (ev.target) |i| str(r.form.name(i)) else str("")) else str("");
        if (eql(name, "source")) return if (ev.source) |i| HValue{ .ref = r.fieldRef(i) } else .{ .ref = r.selfRef(ref_doc) };
        if (eql(name, "commitKey")) return .{ .number = ev.commit_key };
        if (eql(name, "selStart")) return .{ .number = ev.sel_start };
        if (eql(name, "selEnd")) return .{ .number = ev.sel_end };
        if (eql(name, "keyDown") or eql(name, "modifier") or eql(name, "shift") or eql(name, "fieldFull")) return .{ .boolean = false };
        if (eql(name, "richChange") or eql(name, "richChangeEx") or eql(name, "richValue")) return .{ .array = &.{} };
        return null;
    }

    fn eventSet(r: *Runner, name: []const u8, v: HValue) Error!bool {
        const ev = &r.ev;
        if (eql(name, "value")) {
            ev.value = v;
            return true;
        }
        if (eql(name, "rc")) {
            ev.rc = truthy(v);
            return true;
        }
        if (eql(name, "change")) {
            ev.change = if (v == .string) v.string else "";
            return true;
        }
        if (eql(name, "selStart")) {
            ev.sel_start = number(v) orelse 0;
            return true;
        }
        if (eql(name, "selEnd")) {
            ev.sel_end = number(v) orelse 0;
            return true;
        }
        // The other properties are read-only.
        return (try r.eventGet(r.a, name)) != null;
    }

    // The helper of the script library (__pdftools)

    fn hostCall(r: *Runner, a: Allocator, name: []const u8, args: []const HValue) Error!?HValue {
        if (eql(name, "alert")) {
            try r.message(try r.textOf(a, arg(args, 0), 0));
            // The first button: OK (1), or Yes (4) for Yes/No questions.
            const t = number(arg(args, 1)) orelse 0;
            return num(@as(usize, if (t >= 2) 4 else 1));
        }
        if (eql(name, "response")) {
            try r.note(.info, "{s}: question not answered (null): {s}", .{ try r.whereText(r.where), try r.textOf(a, arg(args, 0), 0) });
            return .null;
        }
        if (eql(name, "timer")) {
            try r.note(.info, "{s}: {s}: the script it schedules does not run", .{ try r.whereText(r.where), try r.textOf(a, arg(args, 0), 0) });
            return .undefined;
        }
        if (eql(name, "outside")) {
            try r.outside(try r.textOf(a, arg(args, 0), 0), try r.textOf(a, arg(args, 1), 0));
            return .undefined;
        }
        return null;
    }

    // Fields

    /// The widgets a field or widget object stands for.
    fn widgetRange(r: *Runner, o: Ref) struct { i: usize, from: usize, to: usize } {
        if (o.kind == ref_widget) {
            const w: *WidgetRef = @ptrCast(@alignCast(o.ptr));
            return .{ .i = w.field, .from = w.widget, .to = w.widget + 1 };
        }
        const i = r.fieldOf(o).?;
        return .{ .i = i, .from = 0, .to = r.form.widgetCount(i) };
    }

    fn fieldGet(r: *Runner, a: Allocator, o: Ref, name: []const u8) Error!?HValue {
        const wr = r.widgetRange(o);
        const i = wr.i;
        const fi = &r.fields[i];
        const w0 = if (wr.from < wr.to) wr.from else 0;
        if (fieldMethod(name)) return .{ .method = .{ .obj = o, .name = name } };
        if (eql(name, "name")) return str(r.form.name(i));
        if (eql(name, "type")) return str(typeName(fi.kind));
        if (eql(name, "value")) return try r.typedValue(a, i);
        if (eql(name, "valueAsString")) return .{ .string = try r.valueText(a, i) };
        if (eql(name, "defaultValue")) {
            const d = try r.form.defaults(a, i);
            return .{ .string = if (d.len > 0) d[0] else "" };
        }
        if (eql(name, "doc")) return .{ .ref = r.selfRef(ref_doc) };
        if (eql(name, "display")) return num(displayOf(r.annotFlags(i, w0)));
        if (eql(name, "hidden")) return .{ .boolean = displayOf(r.annotFlags(i, w0)) == 1 };
        if (eql(name, "print")) return .{ .boolean = r.annotFlags(i, w0) & af_print != 0 };
        for (flag_props) |p| if (eql(name, p.name)) {
            if (p.kinds.len > 0 and std.mem.indexOfScalar(forms.Kind, p.kinds, fi.kind) == null) return .{ .boolean = false };
            return .{ .boolean = (r.form.flags(i) catch 0) & p.bit != 0 };
        };
        if (eql(name, "charLimit")) {
            const v = (r.form.attr(i, "MaxLen") catch null) orelse return num(0);
            return num(@as(f64, @floatFromInt(@max(0, v.asInt() orelse 0))));
        }
        if (eql(name, "alignment")) {
            const q_obj: ?Object = r.form.widgetAttr(i, w0, "Q") catch null;
            const q = if (q_obj) |o_| o_.asInt() orelse 0 else 0;
            return str(switch (q) {
                1 => "center",
                2 => "right",
                else => "left",
            });
        }
        if (eql(name, "textSize")) return .{ .number = (try r.daOf(a, i, w0)).size };
        if (eql(name, "textFont")) {
            const f = (try r.daOf(a, i, w0)).font;
            for (font_names) |e| if (eql(e[0], f)) return str(e[1]);
            return .{ .string = f };
        }
        if (eql(name, "textColor") or eql(name, "fgColor")) return try daColor(a, (try r.daOf(a, i, w0)).color);
        if (eql(name, "fillColor") or eql(name, "bgColor")) return try r.mkColor(a, i, w0, "BG");
        if (eql(name, "strokeColor") or eql(name, "borderColor")) return try r.mkColor(a, i, w0, "BC");
        if (eql(name, "borderStyle")) {
            const wd = r.form.widgetDict(i, w0);
            const bs = (r.doc.getDict(wd, "BS") catch null) orelse return str("solid");
            const s = (r.doc.getName(bs, "S") catch null) orelse "S";
            for (border_styles) |e| if (eql(e[0], s)) return str(e[1]);
            return str("solid");
        }
        if (eql(name, "lineWidth")) {
            const wd = r.form.widgetDict(i, w0);
            const bs = (r.doc.getDict(wd, "BS") catch null) orelse return num(1);
            return .{ .number = (r.doc.getNumber(bs, "W") catch null) orelse 1 };
        }
        if (eql(name, "rect")) {
            const rect = (r.doc.getRect(r.form.widgetDict(i, w0), "Rect") catch null) orelse [4]f64{ 0, 0, 0, 0 };
            const out = try a.alloc(HValue, 4);
            out[0] = .{ .number = @min(rect[0], rect[2]) };
            out[1] = .{ .number = @max(rect[1], rect[3]) };
            out[2] = .{ .number = @max(rect[0], rect[2]) };
            out[3] = .{ .number = @min(rect[1], rect[3]) };
            return .{ .array = out };
        }
        if (eql(name, "page")) {
            if (wr.to - wr.from == 1) return num(@as(f64, @floatFromInt(r.form.widgetPage(i, wr.from) orelse 0)));
            const out = try a.alloc(HValue, wr.to - wr.from);
            for (out, wr.from..) |*p, w| p.* = num(@as(f64, @floatFromInt(r.form.widgetPage(i, w) orelse 0)));
            return .{ .array = out };
        }
        if (eql(name, "numItems")) return num((try r.form.options(a, i)).len);
        if (eql(name, "currentValueIndices")) return try r.currentIndices(a, i);
        if (eql(name, "exportValues")) {
            const opts = try r.form.options(a, i);
            var out: std.ArrayList(HValue) = .empty;
            if (opts.len > 0 and (fi.kind == .checkbox or fi.kind == .radio)) {
                for (opts) |op| try out.append(a, .{ .string = op.export_value });
            } else for (0..r.form.widgetCount(i)) |w| {
                if (r.form.onState(a, i, w) catch null) |s| try out.append(a, .{ .string = s });
            }
            return .{ .array = out.items };
        }
        if (eql(name, "calcOrderIndex")) {
            for (r.order.items, 0..) |x, n| if (x == i) return num(n);
            return num(-1);
        }
        if (eql(name, "userName")) return try r.textAttr(a, r.form.fieldDict(i), "TU");
        if (eql(name, "submitName")) return try r.textAttr(a, r.form.fieldDict(i), "TM");
        if (eql(name, "rotation")) {
            const mk = (r.doc.getDict(r.form.widgetDict(i, w0), "MK") catch null) orelse return num(0);
            return num(@as(f64, @floatFromInt((r.doc.getInt(mk, "R") catch null) orelse 0)));
        }
        if (eql(name, "style")) {
            const mk = (r.doc.getDict(r.form.widgetDict(i, w0), "MK") catch null) orelse return str("check");
            const ca = (r.doc.getString(mk, "CA") catch null) orelse return str("check");
            for (check_styles) |e| if (eql(e[0], ca)) return str(e[1]);
            return str("check");
        }
        if (eql(name, "highlight")) {
            const h = (r.doc.getName(r.form.widgetDict(i, w0), "H") catch null) orelse "I";
            for (highlights) |e| if (eql(e[0], h)) return str(e[1]);
            return str("invert");
        }
        if (eql(name, "delay") or eql(name, "buttonFitBounds") or eql(name, "richText")) return .{ .boolean = false };
        if (eql(name, "buttonAlignX") or eql(name, "buttonAlignY")) return num(50);
        if (eql(name, "buttonPosition") or eql(name, "buttonScaleHow") or eql(name, "buttonScaleWhen")) return num(0);
        if (eql(name, "richValue")) return .{ .array = &.{} };
        return null;
    }

    fn fieldSet(r: *Runner, a: Allocator, o: Ref, name: []const u8, v: HValue) Error!bool {
        const wr = r.widgetRange(o);
        const i = wr.i;
        const fi = &r.fields[i];
        if (eql(name, "value")) {
            try r.setValue(a, i, v);
            return true;
        }
        try r.budget.step(4);
        if (fieldMethod(name) or eql(name, "name") or eql(name, "type") or eql(name, "doc") or eql(name, "numItems") or
            eql(name, "valueAsString") or eql(name, "page") or eql(name, "exportValues")) return true;
        try r.account(0);
        if (eql(name, "display") or eql(name, "hidden") or eql(name, "print")) {
            for (wr.from..wr.to) |w| {
                const wd = r.form.widgetDict(i, w);
                var fl = r.annotFlags(i, w);
                if (eql(name, "display")) {
                    fl = withDisplay(fl, number(v) orelse 0);
                } else if (eql(name, "hidden")) {
                    fl = withDisplay(fl, if (truthy(v)) 1 else 0);
                } else if (truthy(v)) fl |= af_print else fl &= ~af_print;
                try wd.put(r.doc.allocator(), "F", Object.int(fl));
            }
            return true;
        }
        for (flag_props) |p| if (eql(name, p.name)) {
            if (p.kinds.len > 0 and std.mem.indexOfScalar(forms.Kind, p.kinds, fi.kind) == null) return true;
            var ff: i64 = @intCast(r.form.flags(i) catch 0);
            if (truthy(v)) ff |= p.bit else ff &= ~@as(i64, p.bit);
            try r.form.fieldDict(i).put(r.doc.allocator(), "Ff", Object.int(ff));
            fi.restyled = true;
            return true;
        };
        const da_alloc = r.doc.allocator();
        if (eql(name, "charLimit")) {
            const n = number(v) orelse 0;
            if (n >= 1 and n < 1e9) try r.form.fieldDict(i).put(da_alloc, "MaxLen", Object.int(@as(i64, @intFromFloat(n)))) else _ = r.form.fieldDict(i).remove("MaxLen");
            fi.restyled = true;
            return true;
        }
        if (eql(name, "alignment")) {
            const s = try r.textOf(a, v, 0);
            const q: i64 = if (eql(s, "center")) 1 else if (eql(s, "right")) 2 else 0;
            try r.form.fieldDict(i).put(da_alloc, "Q", Object.int(q));
            for (wr.from..wr.to) |w| {
                const wd = r.form.widgetDict(i, w);
                if (wd != r.form.fieldDict(i) and wd.contains("Q")) try wd.put(da_alloc, "Q", Object.int(q));
            }
            fi.restyled = true;
            return true;
        }
        if (eql(name, "textSize") or eql(name, "textFont") or eql(name, "textColor") or eql(name, "fgColor")) {
            var info = try r.daOf(a, i, wr.from);
            if (eql(name, "textSize")) {
                const n = number(v) orelse 0;
                info.size = if (n >= 0 and n <= 1000) n else 0;
            } else if (eql(name, "textFont")) {
                const f = try r.textOf(a, v, 0);
                info.font = f;
                for (font_names) |e| if (eql(e[1], f) or eql(e[0], f)) {
                    info.font = e[0];
                };
                if (info.font.len == 0 or info.font.len > 64) return true;
            } else {
                info.color = (try colorOp(a, v)) orelse return true;
            }
            try r.setDa(a, i, wr, info);
            fi.restyled = true;
            return true;
        }
        if (eql(name, "fillColor") or eql(name, "bgColor") or eql(name, "strokeColor") or eql(name, "borderColor")) {
            const key = if (eql(name, "fillColor") or eql(name, "bgColor")) "BG" else "BC";
            const comps = colorComponents(v) orelse return true;
            for (wr.from..wr.to) |w| {
                const wd = r.form.widgetDict(i, w);
                const mk = try ensureDict(r.doc, wd, "MK");
                if (comps.len == 0) {
                    _ = mk.remove(key);
                } else {
                    var items: [4]Object = undefined;
                    for (comps.slice(), 0..) |c, n| items[n] = Object.num(c);
                    try mk.put(da_alloc, key, try Object.newArray(da_alloc, items[0..comps.len]));
                }
            }
            fi.restyled = true;
            return true;
        }
        if (eql(name, "borderStyle") or eql(name, "lineWidth")) {
            for (wr.from..wr.to) |w| {
                const wd = r.form.widgetDict(i, w);
                const bs = try ensureDict(r.doc, wd, "BS");
                if (eql(name, "lineWidth")) {
                    const n = number(v) orelse 1;
                    try bs.put(da_alloc, "W", Object.num(if (n >= 0 and n <= 12) n else 1));
                } else {
                    const s = try r.textOf(a, v, 0);
                    for (border_styles) |e| if (eql(e[1], s)) try bs.put(da_alloc, "S", .{ .name = e[0] });
                }
            }
            fi.restyled = true;
            return true;
        }
        if (eql(name, "rect")) {
            const c = colorComponentsAny(v, 4) orelse return true;
            if (c.len != 4) return true;
            const x = c.slice();
            for (x) |n| if (!std.math.isFinite(n) or @abs(n) > 1e6) return true;
            for (wr.from..wr.to) |w| {
                try r.form.widgetDict(i, w).put(da_alloc, "Rect", try Object.rect(da_alloc, .{ @min(x[0], x[2]), @min(x[1], x[3]), @max(x[0], x[2]), @max(x[1], x[3]) }));
            }
            fi.restyled = true;
            return true;
        }
        if (eql(name, "userName") or eql(name, "submitName")) {
            const t = try r.textOf(a, v, 0);
            try r.account(t.len);
            try r.form.fieldDict(i).put(da_alloc, if (eql(name, "userName")) "TU" else "TM", Object.str(try textstr.fromUtf8(da_alloc, t)));
            return true;
        }
        if (eql(name, "defaultValue")) {
            const t = try r.textOf(a, v, 0);
            try r.account(t.len);
            const dv: Object = switch (fi.kind) {
                .checkbox, .radio => .{ .name = try da_alloc.dupe(u8, if (t.len == 0) "Off" else t) },
                else => Object.str(try textstr.fromUtf8(da_alloc, t)),
            };
            try r.form.fieldDict(i).put(da_alloc, "DV", dv);
            return true;
        }
        if (eql(name, "currentValueIndices")) {
            try r.setIndices(a, i, v);
            return true;
        }
        if (eql(name, "calcOrderIndex")) {
            const n = number(v) orelse return true;
            var at: ?usize = null;
            for (r.order.items, 0..) |x, k| if (x == i) {
                at = k;
            };
            const from = at orelse return true;
            _ = r.order.orderedRemove(from);
            const to: usize = if (n <= 0) 0 else @min(@as(usize, @intFromFloat(@min(n, 1e9))), r.order.items.len);
            try r.order.insert(r.a, to, i);
            return true;
        }
        if (eql(name, "rotation")) {
            const n = number(v) orelse 0;
            const rot: i64 = @mod(@as(i64, @intFromFloat(std.math.clamp(@round(n / 90), -4, 4))) * 90, 360);
            for (wr.from..wr.to) |w| {
                const mk = try ensureDict(r.doc, r.form.widgetDict(i, w), "MK");
                try mk.put(da_alloc, "R", Object.int(rot));
            }
            fi.restyled = true;
            return true;
        }
        if (eql(name, "style")) {
            const s = try r.textOf(a, v, 0);
            for (check_styles) |e| if (eql(e[1], s)) for (wr.from..wr.to) |w| {
                const mk = try ensureDict(r.doc, r.form.widgetDict(i, w), "MK");
                try mk.put(da_alloc, "CA", Object.str(try da_alloc.dupe(u8, e[0])));
            };
            return true;
        }
        if (eql(name, "highlight")) {
            const s = try r.textOf(a, v, 0);
            for (highlights) |e| if (eql(e[1], s)) for (wr.from..wr.to) |w| {
                try r.form.widgetDict(i, w).put(da_alloc, "H", .{ .name = e[0] });
            };
            return true;
        }
        // Properties without an effect here.
        if (eql(name, "delay") or eql(name, "buttonAlignX") or eql(name, "buttonAlignY") or eql(name, "buttonFitBounds") or
            eql(name, "buttonPosition") or eql(name, "buttonScaleHow") or eql(name, "buttonScaleWhen") or eql(name, "richValue") or
            eql(name, "defaultStyle")) return true;
        return false;
    }

    fn fieldCall(r: *Runner, a: Allocator, o: Ref, name: []const u8, args: []const HValue) Error!?HValue {
        const wr = r.widgetRange(o);
        const i = wr.i;
        const fi = &r.fields[i];
        if (eql(name, "getArray")) {
            const out = try a.alloc(HValue, 1);
            out[0] = .{ .ref = r.fieldRef(i) };
            return .{ .array = out };
        }
        if (eql(name, "getItemAt")) {
            const opts = try r.form.options(a, i);
            if (opts.len == 0) return .null;
            const x = number(arg(args, 0)) orelse 0;
            const n: usize = if (x < 0 or x >= @as(f64, @floatFromInt(opts.len))) opts.len - 1 else @intFromFloat(x);
            const export_value = if (args.len > 1) truthy(args[1]) else true;
            return .{ .string = if (export_value) opts[n].export_value else opts[n].display };
        }
        if (eql(name, "setItems")) {
            var opts: std.ArrayList(forms.Option) = .empty;
            const items = switch (arg(args, 0)) {
                .array => |x| x,
                else => return r.fail("setItems needs an array"),
            };
            try r.budget.step(items.len);
            for (items) |item| switch (item) {
                .array => |pair| {
                    const disp = try r.textOf(a, arg(pair, 0), 0);
                    const ex = if (pair.len > 1) try r.textOf(a, pair[1], 0) else disp;
                    try opts.append(a, .{ .display = disp, .export_value = ex });
                },
                else => {
                    const t = try r.textOf(a, item, 0);
                    try opts.append(a, .{ .display = t, .export_value = t });
                },
            };
            try r.writeOptions(i, opts.items);
            return .undefined;
        }
        if (eql(name, "insertItemAt")) {
            var opts: std.ArrayList(forms.Option) = .empty;
            try opts.appendSlice(a, try r.form.options(a, i));
            const disp = try r.textOf(a, arg(args, 0), 0);
            const ex = if (args.len > 1 and args[1] != .undefined and args[1] != .null) try r.textOf(a, args[1], 0) else disp;
            const x = number(arg(args, 2)) orelse 0;
            const at: usize = if (x < 0 or x > @as(f64, @floatFromInt(opts.items.len))) opts.items.len else @intFromFloat(x);
            try opts.insert(a, at, .{ .display = disp, .export_value = ex });
            try r.writeOptions(i, opts.items);
            return .undefined;
        }
        if (eql(name, "deleteItemAt")) {
            var opts: std.ArrayList(forms.Option) = .empty;
            try opts.appendSlice(a, try r.form.options(a, i));
            if (opts.items.len == 0) return .undefined;
            var at: usize = 0;
            if (number(arg(args, 0))) |x| {
                if (x < 0 or x >= @as(f64, @floatFromInt(opts.items.len))) return .undefined;
                at = @intFromFloat(x);
            } else {
                // The selected item.
                const cur = try r.valueText(a, i);
                for (opts.items, 0..) |op, n| if (eql(op.export_value, cur)) {
                    at = n;
                };
            }
            _ = opts.orderedRemove(at);
            try r.writeOptions(i, opts.items);
            return .undefined;
        }
        if (eql(name, "clearItems")) {
            try r.writeOptions(i, &.{});
            return .undefined;
        }
        if (eql(name, "checkThisBox")) {
            const w = widgetArg(args, 0, r.form.widgetCount(i)) orelse return r.fail("checkThisBox: no such widget");
            const check = if (args.len > 1) truthy(args[1]) else true;
            const on = (r.form.onState(a, i, w) catch null) orelse return .undefined;
            if (check) {
                try r.setValue(a, i, .{ .string = on });
            } else if (eql(try r.valueText(a, i), on)) {
                // A radio button only turns off when the group allows it.
                if (fi.kind == .radio and (r.form.flags(i) catch 0) & forms.ff_no_toggle_to_off != 0) return .undefined;
                try r.setValue(a, i, .{ .string = "Off" });
            }
            return .undefined;
        }
        if (eql(name, "isBoxChecked")) {
            const w = widgetArg(args, 0, r.form.widgetCount(i)) orelse return .{ .boolean = false };
            const on = (r.form.onState(a, i, w) catch null) orelse return .{ .boolean = false };
            return .{ .boolean = eql(try r.valueText(a, i), on) };
        }
        if (eql(name, "isDefaultChecked")) {
            const w = widgetArg(args, 0, r.form.widgetCount(i)) orelse return .{ .boolean = false };
            const on = (r.form.onState(a, i, w) catch null) orelse return .{ .boolean = false };
            const d = try r.form.defaults(a, i);
            return .{ .boolean = d.len > 0 and eql(d[0], on) };
        }
        if (eql(name, "defaultIsChecked")) {
            const w = widgetArg(args, 0, r.form.widgetCount(i)) orelse return .{ .boolean = false };
            const on = (r.form.onState(a, i, w) catch null) orelse return .{ .boolean = false };
            const check = if (args.len > 1) truthy(args[1]) else true;
            const da_alloc = r.doc.allocator();
            try r.account(on.len);
            try r.form.fieldDict(i).put(da_alloc, "DV", .{ .name = try da_alloc.dupe(u8, if (check) on else "Off") });
            return .{ .boolean = true };
        }
        if (eql(name, "setAction")) {
            try r.fieldAction(wr, try r.textOf(a, arg(args, 0), 0), try r.textOf(a, arg(args, 1), 0));
            return .undefined;
        }
        if (eql(name, "buttonGetCaption")) {
            const mk = (r.doc.getDict(r.form.widgetDict(i, if (wr.from < wr.to) wr.from else 0), "MK") catch null) orelse return str("");
            const ca = (r.doc.getString(mk, "CA") catch null) orelse return str("");
            return .{ .string = try forms.decodeText(a, ca) };
        }
        if (eql(name, "buttonSetCaption")) {
            const t = try r.textOf(a, arg(args, 0), 0);
            try r.account(t.len);
            const da_alloc = r.doc.allocator();
            for (wr.from..wr.to) |w| {
                const mk = try ensureDict(r.doc, r.form.widgetDict(i, w), "MK");
                try mk.put(da_alloc, "CA", Object.str(try textstr.fromUtf8(da_alloc, t)));
            }
            return .undefined;
        }
        if (eql(name, "setFocus") or eql(name, "signatureSetSeedValue")) return .undefined;
        if (eql(name, "buttonGetIcon") or eql(name, "getLock") or eql(name, "signatureGetSeedValue") or eql(name, "signatureInfo")) return .null;
        if (eql(name, "setLock")) return .{ .boolean = false };
        if (eql(name, "signatureValidate")) return num(0);
        if (eql(name, "buttonSetIcon") or eql(name, "buttonImportIcon") or eql(name, "browseForFileToSubmit") or eql(name, "signatureSign")) {
            try r.outside(name, "");
            return if (eql(name, "buttonImportIcon")) num(-1) else if (eql(name, "signatureSign")) HValue{ .boolean = false } else .undefined;
        }
        return null;
    }

    fn groupOf(o: Ref) *Group {
        return @ptrCast(@alignCast(o.ptr));
    }

    /// A parent field: its name and children; other properties are its
    /// first child's, and setting one sets it on all children.
    fn groupGet(r: *Runner, a: Allocator, o: Ref, name: []const u8) Error!?HValue {
        const g = groupOf(o);
        if (eql(name, "name")) return str(g.name);
        if (eql(name, "getArray")) return .{ .method = .{ .obj = o, .name = name } };
        return r.fieldGet(a, r.fieldRef(g.members[0]), name);
    }

    fn groupSet(r: *Runner, a: Allocator, o: Ref, name: []const u8, v: HValue) Error!bool {
        const g = groupOf(o);
        if (eql(name, "name")) return true;
        var any = false;
        for (g.members) |i| any = (try r.fieldSet(a, r.fieldRef(i), name, v)) or any;
        return any;
    }

    fn groupCall(r: *Runner, a: Allocator, o: Ref, name: []const u8, args: []const HValue) Error!?HValue {
        const g = groupOf(o);
        if (eql(name, "getArray")) {
            const out = try a.alloc(HValue, g.members.len);
            for (g.members, out) |i, *x| x.* = .{ .ref = r.fieldRef(i) };
            return .{ .array = out };
        }
        return r.fieldCall(a, r.fieldRef(g.members[0]), name, args);
    }

    // Field properties in the document

    fn annotFlags(r: *Runner, i: usize, w: usize) i64 {
        if (w >= r.form.widgetCount(i)) return af_print;
        return (r.doc.getInt(r.form.widgetDict(i, w), "F") catch null) orelse 0;
    }

    fn daOf(r: *Runner, a: Allocator, i: usize, w: usize) !forms.DaInfo {
        const v = (r.form.widgetAttr(i, w, "DA") catch null) orelse return forms.parseDa(a, "/Helv 0 Tf 0 g");
        return forms.parseDa(a, v.asString() orelse "/Helv 0 Tf 0 g");
    }

    /// Write a field's /DA (and that of widgets with their own).
    fn setDa(r: *Runner, a: Allocator, i: usize, wr: anytype, info: forms.DaInfo) !void {
        _ = a;
        const da_alloc = r.doc.allocator();
        var aw: std.Io.Writer.Allocating = .init(da_alloc);
        obj.writeName(&aw.writer, info.font) catch return error.OutOfMemory;
        aw.writer.writeByte(' ') catch return error.OutOfMemory;
        obj.writeReal(&aw.writer, info.size) catch return error.OutOfMemory;
        aw.writer.print(" Tf {s}", .{info.color}) catch return error.OutOfMemory;
        const text_da = Object.str(aw.written());
        const fd = r.form.fieldDict(i);
        const whole = wr.from == 0 and wr.to == r.form.widgetCount(i);
        if (whole) try fd.put(da_alloc, "DA", text_da);
        for (wr.from..wr.to) |w| {
            const wd = r.form.widgetDict(i, w);
            if (wd != fd and (wd.contains("DA") or !whole)) try wd.put(da_alloc, "DA", text_da);
        }
    }

    fn mkColor(r: *Runner, a: Allocator, i: usize, w: usize, key: []const u8) !HValue {
        const mk = (r.doc.getDict(r.form.widgetDict(i, w), "MK") catch null) orelse return colorValue(a, &.{});
        const arr = (r.doc.getArray(mk, key) catch null) orelse return colorValue(a, &.{});
        var c: [4]f64 = undefined;
        const n = @min(arr.items.len, 4);
        for (arr.items[0..n], 0..) |x, k| c[k] = ((r.doc.resolve(x) catch Object.num(0)).asNumber()) orelse 0;
        return colorValue(a, c[0..n]);
    }

    fn textAttr(r: *Runner, a: Allocator, d: *Dict, key: []const u8) !HValue {
        const s = (r.doc.getString(d, key) catch null) orelse return str("");
        return .{ .string = try forms.decodeText(a, s) };
    }

    fn currentIndices(r: *Runner, a: Allocator, i: usize) !HValue {
        const opts = try r.form.options(a, i);
        const vals = try r.form.values(a, i);
        var found: std.ArrayList(HValue) = .empty;
        for (opts, 0..) |op, n| for (vals) |v| if (eql(op.export_value, v)) {
            try found.append(a, num(n));
            break;
        };
        if (r.fields[i].kind == .list and (r.form.flags(i) catch 0) & forms.ff_multi_select != 0 and found.items.len != 1)
            return .{ .array = found.items };
        return if (found.items.len > 0) found.items[0] else num(-1);
    }

    fn setIndices(r: *Runner, a: Allocator, i: usize, v: HValue) !void {
        const opts = try r.form.options(a, i);
        var vals: std.ArrayList(HValue) = .empty;
        const one = [1]HValue{v};
        const list: []const HValue = switch (v) {
            .array => |x| x,
            else => &one,
        };
        for (list) |x| {
            const n = number(x) orelse continue;
            if (n >= 0 and n < @as(f64, @floatFromInt(opts.len))) try vals.append(a, .{ .string = opts[@intFromFloat(n)].export_value });
        }
        if (vals.items.len == 1 or r.fields[i].kind != .list) {
            try r.setValue(a, i, if (vals.items.len > 0) vals.items[0] else HValue{ .string = "" });
        } else try r.setValue(a, i, .{ .array = vals.items });
    }

    /// Replace a choice field's options (setItems and friends).
    fn writeOptions(r: *Runner, i: usize, opts: []const forms.Option) !void {
        const fi = &r.fields[i];
        if (fi.kind != .combo and fi.kind != .list) return r.fail("only list and combo boxes have items");
        const da_alloc = r.doc.allocator();
        var len: usize = 0;
        for (opts) |o| len += o.display.len + o.export_value.len;
        try r.account(len + opts.len * 64);
        var items: std.ArrayList(Object) = .empty;
        try items.ensureTotalCapacityPrecise(da_alloc, opts.len);
        for (opts) |o| {
            const ev = Object.str(try textstr.fromUtf8(da_alloc, o.export_value));
            if (eql(o.export_value, o.display)) {
                items.appendAssumeCapacity(ev);
            } else {
                const pair = [2]Object{ ev, Object.str(try textstr.fromUtf8(da_alloc, o.display)) };
                items.appendAssumeCapacity(try Object.newArray(da_alloc, &pair));
            }
        }
        const fd = r.form.fieldDict(i);
        try fd.put(da_alloc, "Opt", try Object.newArray(da_alloc, items.items));
        _ = fd.remove("I");
        _ = fd.remove("TI");
        fi.restyled = true;
    }

    /// Field.setAction: the script written into the field's (or its
    /// widgets') /AA, and used from now on.
    fn fieldAction(r: *Runner, wr: anytype, trigger: []const u8, script: []const u8) !void {
        const i = wr.i;
        const fi = &r.fields[i];
        const map = [_][2][]const u8{
            .{ "Keystroke", "K" }, .{ "Validate", "V" },  .{ "Calculate", "C" },  .{ "Format", "F" },
            .{ "MouseUp", "U" },   .{ "MouseDown", "D" }, .{ "MouseEnter", "E" }, .{ "MouseExit", "X" },
            .{ "OnFocus", "Fo" },  .{ "OnBlur", "Bl" },
        };
        var key: ?[]const u8 = null;
        for (map) |m| if (eql(trigger, m[0])) {
            key = m[1];
        };
        const k = key orelse return r.fail("setAction: unknown trigger");
        try r.account(script.len);
        const action = try r.jsAction(script);
        const field_level = k.len == 1 and std.mem.indexOfScalar(u8, "KVCF", k[0]) != null;
        if (field_level) {
            const aa = try ensureDict(r.doc, r.form.fieldDict(i), "AA");
            try aa.put(r.doc.allocator(), k, action);
            const code = try r.a.create(Code);
            code.* = .{ .text = try r.a.dupe(u8, script) };
            switch (k[0]) {
                'K' => fi.k = code,
                'V' => fi.v = code,
                'F' => fi.f = code,
                'C' => {
                    fi.c = code;
                    if (std.mem.indexOfScalar(usize, r.order.items, i) == null) {
                        try r.order.append(r.a, i);
                        try r.addToCalcOrder(i);
                    }
                },
                else => {},
            }
            return;
        }
        for (wr.from..wr.to) |w| {
            const aa = try ensureDict(r.doc, r.form.widgetDict(i, w), "AA");
            try aa.put(r.doc.allocator(), k, action);
            if (eql(k, "U") and w < fi.up.len) {
                const code = try r.a.create(Code);
                code.* = .{ .text = try r.a.dupe(u8, script) };
                fi.up[w] = code;
            }
        }
    }

    fn addToCalcOrder(r: *Runner, i: usize) !void {
        const af = r.form.acroform() orelse return;
        const da_alloc = r.doc.allocator();
        const fd = r.form.fieldDict(i);
        const co = (r.doc.getArray(af, "CO") catch null) orelse blk: {
            const arr = try Object.newArray(da_alloc, &.{});
            try af.put(da_alloc, "CO", arr);
            break :blk arr.array;
        };
        // /CO holds references; a field without one cannot be listed.
        const ref = r.refOf(fd) orelse return;
        try co.append(da_alloc, .{ .ref = ref });
    }

    /// The reference of a field dictionary, when it has one.
    fn refOf(r: *Runner, d: *Dict) ?obj.Ref {
        const af = r.form.acroform() orelse return null;
        const fields = (r.doc.getArray(af, "Fields") catch null) orelse return null;
        var stack: std.ArrayList(Object) = .empty;
        stack.appendSlice(r.a, fields.items) catch return null;
        var n: usize = 0;
        while (stack.pop()) |o| {
            n += 1;
            if (n > 100_000) return null;
            const ref = o.asRef() orelse continue;
            const kd = (r.doc.resolve(o) catch continue).asDict() orelse continue;
            if (kd == d) return ref;
            if (r.doc.getArray(kd, "Kids") catch null) |kids| stack.appendSlice(r.a, kids.items) catch return null;
        }
        return null;
    }
};

// Starting a fill

/// The runner of a form's AcroForm scripts for one fill, after the
/// document's scripts ran; null when the form has no JavaScript.
/// `a` lives as long as the fill.
pub fn start(form: *forms.ScriptForm, gpa: Allocator, a: Allocator, opts: Options) !?*Runner {
    const doc = form.doc;
    const n = form.count();
    const fields = try a.alloc(FieldInfo, n);
    var any = false;
    for (fields, 0..) |*fi, i| {
        fi.* = .{ .index = i, .kind = try form.kind(i) };
        const fd = form.fieldDict(i);
        const nw = form.widgetCount(i);
        // K, V, C, F are the field's; on a widget dictionary when it is
        // also the field.
        var dicts: [2]?*Dict = .{ fd, if (nw > 0) form.widgetDict(i, 0) else null };
        if (dicts[1] == fd) dicts[1] = null;
        for (dicts) |dm| {
            const d = dm orelse continue;
            const aa = (doc.getDict(d, "AA") catch null) orelse continue;
            if (fi.k == null) fi.k = try actionCode(doc, a, aa, "K");
            if (fi.v == null) fi.v = try actionCode(doc, a, aa, "V");
            if (fi.c == null) fi.c = try actionCode(doc, a, aa, "C");
            if (fi.f == null) fi.f = try actionCode(doc, a, aa, "F");
        }
        if (fi.kind == .checkbox or fi.kind == .radio) {
            fi.up = try a.alloc(?*Code, nw);
            for (fi.up, 0..) |*u, w| {
                u.* = null;
                const aa = (doc.getDict(form.widgetDict(i, w), "AA") catch null) orelse continue;
                u.* = try actionCode(doc, a, aa, "U");
                if (u.* != null) any = true;
            }
        }
        if (fi.k != null or fi.v != null or fi.c != null or fi.f != null) any = true;
    }
    const doc_scripts = try docScripts(doc, a);
    const open_code = try openAction(doc, a);
    if (!any and doc_scripts.len == 0 and open_code == null) return null;

    const r = try a.create(Runner);
    r.* = .{
        .form = form,
        .doc = doc,
        .gpa = gpa,
        .a = a,
        .opts = opts,
        .budget = .{ .limits = opts.limits },
        .fields = fields,
        .doc_scripts = doc_scripts,
        .open_code = open_code,
        .ctx_limit = .init(gpa, opts.limits.run_memory),
        .ctx_arena = .init(gpa),
    };
    try calcOrder(r);
    // The document's scripts run first.
    _ = try r.context();
    return r;
}

/// /AcroForm /CO first, then the other fields with calculate scripts.
fn calcOrder(r: *Runner) !void {
    const doc = r.doc;
    var by_dict: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    for (r.fields, 0..) |fi, i| if (fi.c != null) try by_dict.put(r.a, @intFromPtr(r.form.fieldDict(i)), i);
    var listed: std.AutoHashMapUnmanaged(usize, void) = .empty;
    if (r.form.acroform()) |af| if (doc.getArray(af, "CO") catch null) |co| {
        for (co.items) |o| {
            const d = ((doc.resolve(o) catch continue).asDict()) orelse continue;
            const i = by_dict.get(@intFromPtr(d)) orelse continue;
            if ((try listed.getOrPut(r.a, i)).found_existing) continue;
            try r.order.append(r.a, i);
        }
    };
    for (r.fields, 0..) |fi, i| if (fi.c != null and !listed.contains(i)) try r.order.append(r.a, i);
}

/// The JavaScript of a document's /Names /JavaScript tree.
fn docScripts(doc: *Document, a: Allocator) ![]const DocScript {
    const cat = doc.catalog() catch return &.{};
    const names = (doc.getDict(cat, "Names") catch null) orelse return &.{};
    const tree = (doc.getDict(names, "JavaScript") catch null) orelse return &.{};
    const entries = nametree.flattenNames(doc, a, tree) catch return &.{};
    var out: std.ArrayList(DocScript) = .empty;
    for (entries) |e| {
        var count: usize = 0;
        const text = (try scriptText(doc, a, e.value, &count)) orelse continue;
        const code = try a.create(Code);
        code.* = .{ .text = text };
        try out.append(a, .{ .name = try cleanText(a, try forms.decodeText(a, e.key)), .code = code });
    }
    return out.items;
}

/// The JavaScript of the catalog's /OpenAction (when it is an action, not
/// a destination).
fn openAction(doc: *Document, a: Allocator) !?*Code {
    const cat = doc.catalog() catch return null;
    const action = cat.get("OpenAction") orelse return null;
    var count: usize = 0;
    const text = (try scriptText(doc, a, action, &count)) orelse return null;
    const code = try a.create(Code);
    code.* = .{ .text = text };
    return code;
}

fn actionCode(doc: *Document, a: Allocator, aa: *Dict, key: []const u8) !?*Code {
    const action = aa.get(key) orelse return null;
    var count: usize = 0;
    const text = (try scriptText(doc, a, action, &count)) orelse return null;
    const code = try a.create(Code);
    code.* = .{ .text = text };
    return code;
}

/// The JavaScript of an action and the actions after it (/Next), joined
/// by line breaks; null when there is none.
fn scriptText(doc: *Document, a: Allocator, action: Object, count: *usize) document.Error!?[]const u8 {
    count.* += 1;
    if (count.* > max_actions) return null;
    const d = ((doc.resolve(action) catch return null).asDict()) orelse return null;
    var parts: std.ArrayList([]const u8) = .empty;
    const s = (doc.getName(d, "S") catch null) orelse "";
    if (eql(s, "JavaScript")) if (doc.getObj(d, "JS") catch null) |js_obj| {
        const t: ?[]const u8 = switch (js_obj) {
            .string => |str_| try forms.decodeText(a, str_.bytes),
            .stream => |st| blk: {
                const bytes = doc.decodeStream(st) catch break :blk null;
                break :blk try forms.decodeText(a, bytes);
            },
            else => null,
        };
        if (t) |x| if (std.mem.trim(u8, x, " \t\r\n").len > 0) try parts.append(a, x);
    };
    if (doc.getObj(d, "Next") catch null) |next| switch (next) {
        .array => |arr| for (arr.items) |x| {
            if (try scriptText(doc, a, x, count)) |t| try parts.append(a, t);
        },
        else => if (try scriptText(doc, a, next, count)) |t| try parts.append(a, t),
    };
    if (parts.items.len == 0) return null;
    if (parts.items.len == 1) return parts.items[0];
    return try std.mem.join(a, "\n", parts.items);
}

// Helpers

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn str(s: []const u8) HValue {
    return .{ .string = s };
}

fn num(x: anytype) HValue {
    return .{ .number = switch (@typeInfo(@TypeOf(x))) {
        .float, .comptime_float => x,
        else => @floatFromInt(x),
    } };
}

fn arg(args: []const HValue, i: usize) HValue {
    return if (i < args.len) args[i] else .undefined;
}

/// A number argument; null for NaN and what is not a number.
fn number(v: HValue) ?f64 {
    return switch (v) {
        .number => |x| if (std.math.isNan(x)) null else x,
        .boolean => |b| if (b) 1 else 0,
        .string => |s| numeric(s),
        else => null,
    };
}

fn truthy(v: HValue) bool {
    return switch (v) {
        .undefined, .null => false,
        .boolean => |b| b,
        .number => |x| !(x == 0 or std.math.isNan(x)),
        .string => |s| s.len > 0,
        else => true,
    };
}

/// A widget number argument (0 when not given).
fn widgetArg(args: []const HValue, i: usize, count: usize) ?usize {
    const x = number(arg(args, i)) orelse 0;
    if (!(x >= 0 and x < @as(f64, @floatFromInt(count)))) return null;
    return @intFromFloat(x);
}

/// A field's text as scripts see it: a number when it is one (text and
/// choice fields), else the text.
fn typed(kind: forms.Kind, s: []const u8) HValue {
    switch (kind) {
        .text, .combo, .list => if (numeric(s)) |x| return .{ .number = x },
        else => {},
    }
    return .{ .string = s };
}

/// A decimal number as JavaScript writes one ("12", "-3.5", "1e3",
/// "007"); null for anything else.
fn numeric(s0: []const u8) ?f64 {
    const s = std.mem.trim(u8, s0, " \t\r\n");
    if (s.len == 0 or s.len > 64) return null;
    var i: usize = 0;
    if (s[i] == '+' or s[i] == '-') i += 1;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    }
    if (digits == 0) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const exp_at = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == exp_at) return null;
    }
    if (i != s.len) return null;
    const x = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(x)) x else null;
}

fn typeName(k: forms.Kind) []const u8 {
    return switch (k) {
        .text => "text",
        .checkbox => "checkbox",
        .radio => "radiobutton",
        .combo => "combobox",
        .list => "listbox",
        .pushbutton => "button",
        .signature => "signature",
        .unknown => "",
    };
}

// Annotation flags (ISO 32000 12.5.3).
const af_hidden: i64 = 2;
const af_print: i64 = 4;
const af_noview: i64 = 32;

/// display.visible, hidden, noPrint, noView from annotation flags.
fn displayOf(fl: i64) usize {
    if (fl & af_hidden != 0) return 1;
    if (fl & af_noview != 0) return 3;
    if (fl & af_print == 0) return 2;
    return 0;
}

fn withDisplay(fl0: i64, d: f64) i64 {
    var fl = fl0 & ~(af_hidden | af_noview | af_print);
    switch (@as(i64, @intFromFloat(std.math.clamp(@trunc(d), -1, 4)))) {
        1 => fl |= af_hidden,
        2 => {},
        3 => fl |= af_noview | af_print,
        else => fl |= af_print,
    }
    return fl;
}

const FlagProp = struct { name: []const u8, bit: u32, kinds: []const forms.Kind = &.{} };

const flag_props = [_]FlagProp{
    .{ .name = "readonly", .bit = forms.ff_read_only },
    .{ .name = "required", .bit = forms.ff_required },
    .{ .name = "multiline", .bit = forms.ff_multiline, .kinds = &.{.text} },
    .{ .name = "password", .bit = forms.ff_password, .kinds = &.{.text} },
    .{ .name = "fileSelect", .bit = forms.ff_file_select, .kinds = &.{.text} },
    .{ .name = "doNotSpellCheck", .bit = forms.ff_do_not_spell_check, .kinds = &.{ .text, .combo } },
    .{ .name = "doNotScroll", .bit = forms.ff_do_not_scroll, .kinds = &.{.text} },
    .{ .name = "comb", .bit = forms.ff_comb, .kinds = &.{.text} },
    .{ .name = "editable", .bit = forms.ff_edit, .kinds = &.{.combo} },
    .{ .name = "multipleSelection", .bit = forms.ff_multi_select, .kinds = &.{.list} },
    .{ .name = "commitOnSelChange", .bit = 1 << 26, .kinds = &.{ .combo, .list } },
    .{ .name = "radiosInUnison", .bit = forms.ff_radios_in_unison, .kinds = &.{.radio} },
};

const font_names = [_][2][]const u8{
    .{ "Helv", "Helvetica" },             .{ "HeBo", "Helvetica-Bold" },      .{ "HeOb", "Helvetica-Oblique" },
    .{ "HeBO", "Helvetica-BoldOblique" }, .{ "Cour", "Courier" },             .{ "CoBo", "Courier-Bold" },
    .{ "CoOb", "Courier-Oblique" },       .{ "CoBO", "Courier-BoldOblique" }, .{ "TiRo", "Times-Roman" },
    .{ "TiBo", "Times-Bold" },            .{ "TiIt", "Times-Italic" },        .{ "TiBI", "Times-BoldItalic" },
    .{ "Symb", "Symbol" },                .{ "ZaDb", "ZapfDingbats" },
};

const border_styles = [_][2][]const u8{ .{ "S", "solid" }, .{ "D", "dashed" }, .{ "B", "beveled" }, .{ "I", "inset" }, .{ "U", "underline" } };
const check_styles = [_][2][]const u8{ .{ "4", "check" }, .{ "8", "cross" }, .{ "u", "diamond" }, .{ "l", "circle" }, .{ "H", "star" }, .{ "n", "square" } };
const highlights = [_][2][]const u8{ .{ "N", "none" }, .{ "I", "invert" }, .{ "P", "push" }, .{ "O", "outline" } };

/// The document's properties that are its information entries.
const info_props = [_][2][]const u8{
    .{ "title", "Title" },     .{ "author", "Author" },     .{ "subject", "Subject" },           .{ "keywords", "Keywords" },
    .{ "creator", "Creator" }, .{ "producer", "Producer" }, .{ "creationDate", "CreationDate" }, .{ "modDate", "ModDate" },
};

const doc_methods = [_][]const u8{
    "getField",       "getNthFieldName", "calculateNow", "resetForm", "getPageBox", "getPageRotation", "getPageNumWords",
    "getPageNthWord", "getPageLabel",    "setAction",    "addScript", "getLinks",
};

/// Document methods that find nothing here.
const doc_null = [_][]const u8{
    "getAnnots",      "getAnnot",       "getAnnots3D", "getOCGs",               "getTemplate",     "getIcon",           "getDataObject", "getSound",
    "getNthTemplate", "getPrintParams", "getOCGOrder", "getColorConvertAction", "getUserUnitSize", "selectPageNthWord",
};

/// Document methods without an effect on a fill.
const doc_quiet = [_][]const u8{
    "syncAnnotScan", "scroll",         "bringToFront",      "gotoNamedDest", "setPageTabOrder",  "setPageLabels",      "setPageAction",
    "setOCGOrder",   "addRequirement", "removeRequirement", "setPageBoxes",  "setPageRotations", "setPageTransitions",
};

/// Document methods that would reach outside the document, or change it
/// beyond its fields: never performed, each call a note.
const doc_outside = [_][]const u8{
    "submitForm",            "mailDoc",                     "mailForm",           "print",                 "saveAs",               "exportAsFDF",
    "exportAsXFDF",          "exportAsText",                "exportXFAData",      "exportAsFDFStr",        "exportAsXFDFStr",      "importAnFDF",
    "importAnXFDF",          "importDataObject",            "importIcon",         "importSound",           "importTextData",       "importXFAData",
    "getURL",                "closeDoc",                    "openDataObject",     "exportDataObject",      "createDataObject",     "removeDataObject",
    "setDataObjectContents", "addField",                    "removeField",        "spawnPageFromTemplate", "createTemplate",       "removeTemplate",
    "insertPages",           "replacePages",                "deletePages",        "extractPages",          "newPage",              "movePage",
    "addWatermarkFromFile",  "addWatermarkFromText",        "flattenPages",       "addLink",               "removeLinks",          "addAnnot",
    "addIcon",               "removeIcon",                  "addThumbnails",      "removeThumbnails",      "addWeblinks",          "removeWeblinks",
    "encryptForRecipients",  "addRecipientListCryptFilter", "encryptUsingPolicy", "applyRedactions",       "embedDocAsDataObject", "removeScript",
    "createIcon",            "applyRedactions",
};

fn docMethod(name: []const u8) bool {
    for (doc_methods) |n| if (eql(name, n)) return true;
    for (doc_null) |n| if (eql(name, n)) return true;
    for (doc_quiet) |n| if (eql(name, n)) return true;
    for (doc_outside) |n| if (eql(name, n)) return true;
    return false;
}

const field_methods = [_][]const u8{
    "getItemAt",             "setItems",         "insertItemAt",     "deleteItemAt",  "clearItems",        "checkThisBox",
    "isBoxChecked",          "isDefaultChecked", "defaultIsChecked", "setAction",     "getArray",          "setFocus",
    "buttonGetCaption",      "buttonSetCaption", "buttonGetIcon",    "buttonSetIcon", "buttonImportIcon",  "browseForFileToSubmit",
    "getLock",               "setLock",          "signatureInfo",    "signatureSign", "signatureValidate", "signatureGetSeedValue",
    "signatureSetSeedValue",
};

fn fieldMethod(name: []const u8) bool {
    for (field_methods) |n| if (eql(name, n)) return true;
    return false;
}

fn hostMethod(name: []const u8) bool {
    return eql(name, "alert") or eql(name, "response") or eql(name, "timer") or eql(name, "outside");
}

/// A colour array (["RGB", 1, 0, 0]) for colour components: none
/// transparent, one gray, three RGB, four CMYK.
fn colorValue(a: Allocator, c: []const f64) !HValue {
    const space: []const u8 = switch (c.len) {
        1 => "G",
        3 => "RGB",
        4 => "CMYK",
        else => "T",
    };
    const n: usize = if (eql(space, "T")) 0 else c.len;
    const out = try a.alloc(HValue, 1 + n);
    out[0] = .{ .string = space };
    for (c[0..n], 1..) |x, k| out[k] = .{ .number = x };
    return .{ .array = out };
}

/// The colour of a /DA colour operator ("1 0 0 rg").
fn daColor(a: Allocator, op: []const u8) !HValue {
    var c: [4]f64 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, op, " \t\r\n");
    while (it.next()) |t| {
        const x = std.fmt.parseFloat(f64, t) catch continue;
        if (n < 4) c[n] = x;
        n += 1;
    }
    return colorValue(a, c[0..@min(n, 4)]);
}

const Comps = struct {
    buf: [4]f64 = undefined,
    len: usize = 0,

    fn slice(c: *const Comps) []const f64 {
        return c.buf[0..c.len];
    }
};

/// Colour components of a colour array; none for transparent; null when
/// it is not a colour.
fn colorComponents(v: HValue) ?Comps {
    const items = switch (v) {
        .array => |x| x,
        else => return null,
    };
    if (items.len == 0 or items[0] != .string) return null;
    const space = items[0].string;
    const want: usize = if (eql(space, "T")) 0 else if (eql(space, "G")) 1 else if (eql(space, "RGB")) 3 else if (eql(space, "CMYK")) 4 else return null;
    if (items.len < want + 1) return null;
    var c: Comps = .{ .len = want };
    for (0..want) |k| {
        const x = number(items[k + 1]) orelse return null;
        c.buf[k] = std.math.clamp(x, 0, 1);
    }
    return c;
}

/// Up to `max` numbers of an array.
fn colorComponentsAny(v: HValue, max: usize) ?Comps {
    const items = switch (v) {
        .array => |x| x,
        else => return null,
    };
    var c: Comps = .{};
    for (items[0..@min(items.len, max)]) |x| {
        c.buf[c.len] = number(x) orelse return null;
        c.len += 1;
    }
    return c;
}

/// A /DA colour operator for a colour array; null when it is not one or
/// transparent.
fn colorOp(a: Allocator, v: HValue) !?[]const u8 {
    const c = colorComponents(v) orelse return null;
    const op: []const u8 = switch (c.len) {
        1 => "g",
        3 => "rg",
        4 => "k",
        else => return null,
    };
    var aw: std.Io.Writer.Allocating = .init(a);
    for (c.slice()) |x| {
        obj.writeReal(&aw.writer, x) catch return error.OutOfMemory;
        aw.writer.writeByte(' ') catch return error.OutOfMemory;
    }
    aw.writer.writeAll(op) catch return error.OutOfMemory;
    return aw.written();
}

/// A dictionary entry of `d`, made when missing.
fn ensureDict(doc: *Document, d: *Dict, key: []const u8) !*Dict {
    if (doc.getDict(d, key) catch null) |x| return x;
    const da = doc.allocator();
    const x = try Dict.create(da);
    try d.put(da, key, .{ .dict = x });
    return x;
}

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

// Tests

const testing = std.testing;

const TestField = struct {
    name: []const u8,
    /// Field type and flags.
    ft: []const u8 = "/FT /Tx",
    k: ?[]const u8 = null,
    v: ?[]const u8 = null,
    c: ?[]const u8 = null,
    f: ?[]const u8 = null,
    extra: []const u8 = "",
};

/// A PDF string for test scripts.
fn testString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('(');
    for (s) |ch| {
        if (ch == '(' or ch == ')' or ch == '\\') try w.writeByte('\\');
        try w.writeByte(ch);
    }
    try w.writeByte(')');
}

/// A one-page form with `fields` (objects 10 on), the document-level
/// script `doc_js` and the calculation order `co` (field numbers).
fn testPdf(gpa: Allocator, fields: []const TestField, doc_js: ?[]const u8, co: []const usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n1 0 obj << /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [");
    for (fields, 0..) |_, i| try w.print("{d} 0 R ", .{10 + i});
    try w.writeAll("] /DR << /Font << /Helv 4 0 R >> >> /DA (/Helv 0 Tf 0 g) /CO [");
    for (co) |i| try w.print("{d} 0 R ", .{10 + i});
    try w.writeAll("] >>");
    if (doc_js) |src| {
        try w.writeAll(" /Names << /JavaScript << /Names [(init) << /S /JavaScript /JS ");
        try testString(w, src);
        try w.writeAll(" >>] >> >>");
    }
    try w.writeAll(" >> endobj\n2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Annots [");
    for (fields, 0..) |_, i| try w.print("{d} 0 R ", .{10 + i});
    try w.writeAll("] >> endobj\n4 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
    for (fields, 0..) |f, i| {
        try w.print("{d} 0 obj << /Type /Annot /Subtype /Widget {s} /T ", .{ 10 + i, f.ft });
        try testString(w, f.name);
        try w.print(" /Rect [10 {d} 200 {d}] /P 3 0 R /DA (/Helv 10 Tf 0 g) {s} /AA <<", .{ 10 + 20 * i, 28 + 20 * i, f.extra });
        const scripts = [4]?[]const u8{ f.k, f.v, f.c, f.f };
        for (scripts, [4][]const u8{ "K", "V", "C", "F" }) |src, key| if (src) |x| {
            try w.print(" /{s} << /S /JavaScript /JS ", .{key});
            try testString(w, x);
            try w.writeAll(" >>");
        };
        try w.writeAll(" >> >> endobj\n");
    }
    try w.writeAll("trailer << /Root 1 0 R >>\n%%EOF\n");
    return aw.toOwnedSlice();
}

/// A field's value as text, "" when it has none.
fn testValue(doc: *Document, name: []const u8) ![]const u8 {
    const fields = try forms.listFields(doc, doc.allocator());
    for (fields) |f| if (eql(f.name, name)) return if (f.values.len > 0) f.values[0] else "";
    return error.TestUnexpectedResult;
}

/// The content of a field's (first widget's) normal appearance.
fn testAppearance(doc: *Document, name: []const u8) ![]const u8 {
    const af = (try doc.getDict(try doc.catalog(), "AcroForm")).?;
    const fields = (try doc.getArray(af, "Fields")).?;
    for (fields.items) |o| {
        const d = (try doc.resolveDict(o)) orelse continue;
        const t = (try doc.getString(d, "T")) orelse continue;
        if (!eql(t, name)) continue;
        const ap = (try doc.getDict(d, "AP")) orelse return "";
        const n = (try doc.getStream(ap, "N")) orelse return "";
        return doc.decodeStream(n);
    }
    return error.TestUnexpectedResult;
}

fn testHasNote(notes: []const Note, part: []const u8) bool {
    for (notes) |n| if (std.mem.indexOf(u8, n.text, part) != null) return true;
    return false;
}

test "calculations in /CO order, formats and document scripts" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "total", .c = "event.value = sumOf([\"sub\", \"tax\"]);", .f = "AFNumber_Format(2, 0, 0, 0, \"$\", true);" },
        .{ .name = "qty", .k = "AFNumber_Keystroke(0, 0, 0, 0, \"\", true);" },
        .{ .name = "price", .k = "AFNumber_Keystroke(2, 0, 0, 0, \"$\", true);", .f = "AFNumber_Format(2, 0, 0, 0, \"$\", true);" },
        .{ .name = "sub", .c = "AFSimple_Calculate(\"PRD\", new Array(\"qty\", \"price\"));" },
        .{ .name = "tax", .c = "event.value = this.getField(\"sub\").value * RATE;" },
    };
    const co = [_]usize{ 3, 4, 0 };
    const bytes = try testPdf(gpa, &fields, "var RATE = 0.5;\nfunction sumOf(n) { var t = 0; for (var i = 0; i < n.length; i++) t += this.getField(n[i]).value; return t; }", &co);
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{ .{ .name = "qty", .value = "3" }, .{ .name = "price", .value = "$1,234.50" } };
    const rep = try forms.setValues(doc, gpa, &values, .{});
    try testing.expectEqual(@as(usize, 2), rep.filled);
    try testing.expectEqual(@as(usize, 3), rep.calculated);
    try testing.expectEqualStrings("1234.5", try testValue(doc, "price"));
    try testing.expectEqualStrings("3703.5", try testValue(doc, "sub"));
    try testing.expectEqualStrings("1851.75", try testValue(doc, "tax"));
    try testing.expectEqualStrings("5555.25", try testValue(doc, "total"));
    // The format script's text is drawn; the value stays a number.
    try testing.expect(std.mem.indexOf(u8, try testAppearance(doc, "total"), "($5,555.25) Tj") != null);
    try testing.expect(std.mem.indexOf(u8, try testAppearance(doc, "price"), "($1,234.50) Tj") != null);
    try testing.expect(testHasNote(rep.notes, "scripts set 3 field(s)"));

    // Without scripts nothing is calculated.
    const doc2 = try Document.open(gpa, bytes, .{});
    defer doc2.deinit();
    const rep2 = try forms.setValues(doc2, gpa, &values, .{ .scripts = false });
    try testing.expectEqual(@as(usize, 0), rep2.calculated);
    try testing.expectEqualStrings("", try testValue(doc2, "total"));
}

test "keystroke and validate scripts reject values" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "age", .k = "AFNumber_Keystroke(0, 0, 0, 0, \"\", true);", .v = "AFRange_Validate(true, 0, true, 120);", .extra = "/V (30)" },
        .{ .name = "code", .k = "if (event.willCommit && !/^[A-Z]+$/.test(event.value)) { app.alert(\"Capitals only.\"); event.rc = false; }" },
        .{ .name = "date", .k = "AFDate_KeystrokeEx(\"dd mmm yyyy\");", .f = "AFDate_FormatEx(\"dd mmm yyyy\");" },
        .{ .name = "zip", .k = "AFSpecial_Keystroke(0);" },
        .{ .name = "upper", .k = "if (event.willCommit) event.value = event.value.toUpperCase();" },
    };
    const bytes = try testPdf(gpa, &fields, null, &.{});
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{
        .{ .name = "age", .value = "130" },
        .{ .name = "code", .value = "abc" },
        .{ .name = "date", .value = "30 Feb 2024" },
        .{ .name = "zip", .value = "1234" },
        .{ .name = "upper", .value = "shout" },
    };
    const rep = try forms.setValues(doc, gpa, &values, .{});
    try testing.expectEqual(@as(usize, 4), rep.rejected);
    try testing.expectEqual(@as(usize, 1), rep.filled);
    try testing.expectEqualStrings("30", try testValue(doc, "age"));
    try testing.expectEqualStrings("", try testValue(doc, "code"));
    try testing.expectEqualStrings("SHOUT", try testValue(doc, "upper"));
    try testing.expect(testHasNote(rep.notes, "age: '130' was rejected by its validate script (Invalid value: must be greater than or equal to 0 and less than or equal to 120.)"));
    try testing.expect(testHasNote(rep.notes, "code: 'abc' was rejected by its keystroke script (Capitals only.)"));
    try testing.expect(testHasNote(rep.notes, "date: '30 Feb 2024' was rejected"));

    const ok = [_]forms.FieldValue{ .{ .name = "date", .value = "29 february 2024" }, .{ .name = "zip", .value = "12345" } };
    const rep2 = try forms.setValues(doc, gpa, &ok, .{});
    try testing.expectEqual(@as(usize, 0), rep2.rejected);
    try testing.expect(std.mem.indexOf(u8, try testAppearance(doc, "date"), "(29 Feb 2024) Tj") != null);
}

test "the AForm functions" {
    const gpa = testing.allocator;
    // Each check alerts its result; the notes are compared.
    const checks =
        \\function show(x) { app.alert(String(x)); }
        \\show(util.printd("yyyy-mm-dd", AFParseDateEx("3/5/24", "mm/dd/yy")));
        \\show(util.printd("yyyy-mm-dd", AFParseDateEx("March 5, 2024", "mmmm d, yyyy")));
        \\show(AFParseDateEx("13/40/2024", "mm/dd/yyyy") === null);
        \\show(AFMakeNumber("1,234.5") + "|" + AFMakeNumber("12,5") + "|" + AFMakeNumber("x"));
        \\show(AFMergeChange({value: "abc", change: "X", selStart: 1, selEnd: 2, willCommit: false}));
        \\show(AFExtractNums("a12b3.5c").join("/"));
        \\var e = {value: 1234567.891, target: {}}; event.value = 1234567.891;
        \\AFNumber_Format(2, 1, 0, 0, "", false); show(event.value);
        \\event.value = -42; AFNumber_Format(0, 0, 2, 0, "EUR ", true); show(event.value);
        \\event.value = 0.256; AFPercent_Format(1, 0); show(event.value);
        \\event.value = "5551234567"; AFSpecial_Format(2); show(event.value);
        \\event.value = "123456789"; AFSpecial_Format(1); show(event.value);
        \\event.value = "14:05"; AFTime_Format(2); show(event.value);
        \\show(util.printf("%,0.2f|%05d|%s|%x", 1234.5, 42, "hi", 255));
        \\show(util.printx("(999) 999-9999", "5551234567"));
        \\show(color.equal(color.convert(["RGB", 1, 0, 0], "CMYK"), ["CMYK", 0, 1, 1, 0]));
        \\show(typeof AFDate_FormatEx + typeof AFTime_KeystrokeEx + typeof AFSpecial_KeystrokeEx + typeof AFSimple);
    ;
    const fields = [_]TestField{.{ .name = "x" }};
    const bytes = try testPdf(gpa, &fields, checks, &.{});
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{.{ .name = "x", .value = "1" }};
    const rep = try forms.setValues(doc, gpa, &values, .{ .now = 1_700_000_000_000 });
    const want = [_][]const u8{
        "message: 2024-03-05",
        "message: 2024-03-05",
        "message: true",
        "message: 1234.5|12.5|null",
        "message: aXc",
        "message: 12/3/5",
        "message: 1234567.89",
        "message: (EUR 42)",
        "message: 25.6%",
        "message: (555) 123-4567",
        "message: 12345-6789",
        "message: 14:05:00",
        "message: 1,234.50|00042|hi|ff",
        "message: (555) 123-4567",
        "message: true",
        "message: functionfunctionfunctionfunction",
    };
    for (want) |part| {
        if (!testHasNote(rep.notes, part)) {
            for (rep.notes) |n| std.debug.print("note: {s}\n", .{n.text});
            std.debug.print("missing: {s}\n", .{part});
            return error.TestUnexpectedResult;
        }
    }
}

test "outside actions, alerts, runaway scripts and errors are notes" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "a" },
        .{ .name = "loop", .c = "while (true) {}" },
        .{ .name = "bad", .c = "event.value = nosuch.thing;" },
        .{ .name = "flood", .c = "for (;;) this.getField(\"a\").value = \"0123456789012345678901234567890123456789\";" },
        .{ .name = "look", .c = "var f = this.getField(\"a\"); f.textColor = color.blue; f.display = display.hidden; f.readonly = true; event.value = f.textColor[0] + f.display;" },
        .{ .name = "list", .ft = "/FT /Ch /Ff 131072", .c = "if (event.source && event.source.name == \"a\") { event.target.setItems([[\"One\", \"1\"], \"Two\"]); }" },
    };
    const bytes = try testPdf(gpa, &fields, "this.submitForm({cURL: \"https://example.com/in\"}); app.launchURL(\"https://example.com/x\"); this.print(); app.setTimeOut(\"x()\", 10); app.alert(\"Hello\"); console.println(\"logged\"); var r = app.response(\"Name?\");", &.{});
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{.{ .name = "a", .value = "1" }};
    const rep = try forms.setValues(doc, gpa, &values, .{});
    const want = [_][]const u8{
        "submitForm (https://example.com/in) was not performed",
        "launchURL (https://example.com/x) was not performed",
        "print was not performed",
        "the script it schedules does not run",
        "message: Hello",
        "message: logged",
        "question not answered",
        "script error in loop (calculate",
        "script error in bad (calculate, line 1)",
        "scripts stopped: the scripts changed the form too often",
    };
    for (want) |part| {
        if (!testHasNote(rep.notes, part)) {
            for (rep.notes) |n| std.debug.print("note: {s}\n", .{n.text});
            std.debug.print("missing: {s}\n", .{part});
            return error.TestUnexpectedResult;
        }
    }
}

test "field properties scripts change" {
    const gpa = testing.allocator;
    const fields = [_]TestField{
        .{ .name = "a" },
        .{ .name = "look", .c = "var f = this.getField(\"a\"); f.textColor = color.blue; f.textSize = 14; f.display = display.hidden; f.readonly = true; f.fillColor = [\"G\", 0.5]; event.value = f.textColor[0] + f.display + f.readonly;" },
        .{ .name = "list", .ft = "/FT /Ch /Ff 131072", .c = "event.target.setItems([[\"One\", \"1\"], \"Two\"]); event.value = \"1\";" },
        .{ .name = "box", .ft = "/FT /Btn /V /Off", .extra = "/AP << /N << /Yes 4 0 R /Off 4 0 R >> >>" },
        .{ .name = "check", .c = "this.getField(\"box\").checkThisBox(0, true); event.value = this.getField(\"box\").isBoxChecked(0) + \"/\" + this.getField(\"list\").numItems + \"/\" + this.getField(\"list\").getItemAt(0, false);" },
    };
    const bytes = try testPdf(gpa, &fields, null, &.{});
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const values = [_]forms.FieldValue{.{ .name = "a", .value = "1" }};
    const rep = try forms.setValues(doc, gpa, &values, .{});
    _ = rep;
    try testing.expectEqualStrings("RGB1true", try testValue(doc, "look"));
    try testing.expectEqualStrings("1", try testValue(doc, "list"));
    try testing.expectEqualStrings("Yes", try testValue(doc, "box"));
    try testing.expectEqualStrings("true/2/One", try testValue(doc, "check"));
    const af = (try doc.getDict(try doc.catalog(), "AcroForm")).?;
    const a_dict = (try doc.resolveDict((try doc.getArray(af, "Fields")).?.items[0])).?;
    try testing.expectEqualStrings("/Helv 14 Tf 0 0 1 rg", (try doc.getString(a_dict, "DA")).?);
    try testing.expectEqual(@as(?i64, 2 | 4 * 0), try doc.getInt(a_dict, "F"));
    try testing.expectEqual(@as(?i64, 1), try doc.getInt(a_dict, "Ff"));
}

test "notes text is clean" {
    const a = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const t = try cleanText(arena.allocator(), "a\x00b\xffc\n\u{e9}");
    try testing.expectEqualStrings("a b\u{fffd}c \u{e9}", t);
    try testing.expectEqual(@as(?f64, 12.5), numeric(" 12.5 "));
    try testing.expectEqual(@as(?f64, null), numeric("12,5"));
    try testing.expectEqual(@as(?f64, null), numeric("Infinity"));
    try testing.expectEqual(@as(?f64, -3e2), numeric("-3e2"));
}
