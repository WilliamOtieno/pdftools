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
//! managers (`_Item.count`) and a recorded `xfa.host.messageBox`. The
//! data DOM is Acrobat's: `xfa.datasets.createNode`, `loadXML`, `saveXML`
//! and `resolveNode(s)`, and on data nodes `nodes` (append, insert,
//! remove, item, namedItem), `resolveNode(s)`, `loadXML`, `saveXML`,
//! `clone`, `getAttribute` and `setAttribute` (xfa.zig makes the changes).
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
//! messages from scripts become notes; none of them stops the fill. What
//! scripts keep counts against the form's memory limit (xfa.max_bytes):
//! past it no more scripts run and the form is refused.
//! Scripts marked `runAt="server"` are left alone. The time scripts see
//! is the fill's (Options.now), in UTC; the locale is en_US.

const std = @import("std");
const Allocator = std.mem.Allocator;
const xml = @import("xml.zig");
const xfadd = @import("xfadd.zig");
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

/// The events of XFA 3.3 (`<event activity=...>`), with `ready` split by
/// its `ref` into form:ready and layout:ready, and what calculate and
/// validate scripts run as.
pub const Activity = enum {
    initialize,
    form_ready,
    layout_ready,
    click,
    change,
    enter,
    exit,
    full,
    mouse_down,
    mouse_enter,
    mouse_exit,
    mouse_up,
    pre_open,
    post_open,
    index_change,
    validation_state,
    doc_ready,
    doc_close,
    pre_save,
    post_save,
    pre_print,
    post_print,
    pre_submit,
    post_submit,
    pre_sign,
    post_sign,
    pre_execute,
    post_execute,
    calculate,
    validate,

    const names = [_][]const u8{
        "initialize",  "ready",           "ready",      "click",     "change",   "enter",      "exit",
        "full",        "mouseDown",       "mouseEnter", "mouseExit", "mouseUp",  "preOpen",    "postOpen",
        "indexChange", "validationState", "docReady",   "docClose",  "preSave",  "postSave",   "prePrint",
        "postPrint",   "preSubmit",       "postSubmit", "preSign",   "postSign", "preExecute", "postExecute",
        "calculate",   "validate",
    };

    /// The name scripts see in `xfa.event.name`.
    pub fn name(e: Activity) []const u8 {
        return names[@backingInt(e)];
    }

    /// The name in notes.
    pub fn text(e: Activity) []const u8 {
        return switch (e) {
            .layout_ready => "layout:ready",
            else => e.name(),
        };
    }

    /// The activity of an `<event>` with this `ref`; null for what no
    /// node does.
    fn of(activity: []const u8, ref: []const u8) ?Activity {
        if (eql(activity, "ready")) {
            if (eql(ref, "$form")) return .form_ready;
            if (eql(ref, "$layout")) return .layout_ready;
            return null;
        }
        for (names, 0..) |n, i| if (eql(n, activity)) {
            const e: Activity = @fromBackingInt(@intCast(i));
            if (e == .calculate or e == .validate or e == .form_ready or e == .layout_ready) return null;
            return e;
        };
        return null;
    }

    /// An event of a node of the form (not of the form as a whole):
    /// its `ref` may name another node to listen to.
    fn ofNode(e: Activity) bool {
        if (e == .form_ready or e == .layout_ready) return false;
        return @backingInt(e) <= @backingInt(Activity.validation_state);
    }
};

/// What an event does instead of running a script: submit the form, run
/// a data connection (execute) or sign the data (signData).
pub const Action = struct {
    kind: enum { submit, execute, sign_data },
    /// submit: the URL; execute: the connection; signData: the operation.
    target: []const u8 = "",
    /// submit: the format sent; execute: the execute type.
    format: []const u8 = "",
};

/// An `<event>` of a template node: its script, or its action.
pub const EventScript = struct {
    activity: Activity,
    script: ?Script = null,
    action: ?Action = null,
    /// The node listened to, when not the event's own (a SOM expression
    /// from the event's node).
    ref: ?[]const u8 = null,
};

/// What a template node has for scripts; null on nodes without any.
pub const Props = struct {
    calculate: ?Script = null,
    override: Override = .error_,
    validate: ?Validate = null,
    events: std.ArrayList(EventScript) = .empty,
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
        // The default activity is click (XFA 3.3).
        const ref = std.mem.trim(u8, c.attr("ref") orelse "$", " \t\r\n");
        const activity = Activity.of(c.attr("activity") orelse "click", ref) orelse return true;
        var e: EventScript = .{ .activity = activity };
        if (activity.ofNode() and !(ref.len == 0 or eql(ref, "$"))) e.ref = ref;
        if (c.child("script")) |s| e.script = try readScript(a, s);
        if (c.child("submit")) |x| {
            e.action = .{ .kind = .submit, .target = x.attr("target") orelse "", .format = x.attr("format") orelse "xdp" };
        } else if (c.child("execute")) |x| {
            e.action = .{ .kind = .execute, .target = x.attr("connection") orelse "", .format = x.attr("executeType") orelse "import" };
        } else if (c.child("signData")) |x| {
            e.action = .{ .kind = .sign_data, .target = x.attr("operation") orelse "sign" };
        }
        if (e.script == null and e.action == null) return true;
        try (try propsOf(a, t)).events.append(a, e);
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
        if (p.calculate != null or p.validate != null) return true;
        for (p.events.items) |e| if (e.script != null or e.action != null) return true;
    }
    for (t.members) |m| if (hasScripts(m)) return true;
    for (t.children.items) |c| if (hasScripts(c)) return true;
    return false;
}

/// Whether node `t` has a script for its own `activity`.
pub fn hasEvent(t: *const TNode, activity: Activity) bool {
    const p = t.props orelse return false;
    for (p.events.items) |e| if (e.activity == activity and (e.script != null or e.action != null) and e.ref == null) return true;
    return false;
}

/// The events node `t` (and, for an exclusion group, its radio buttons)
/// has scripts for, by name, each once.
pub fn eventNames(a: Allocator, t: *const TNode) ![]const []const u8 {
    var seen: std.EnumSet(Activity) = .empty;
    var out: std.ArrayList([]const u8) = .empty;
    try addEventNames(a, t, &seen, &out);
    for (t.members) |m| try addEventNames(a, m, &seen, &out);
    return out.items;
}

/// The events of the form as a whole (prePrint, postPrint, preSign,
/// postSign, docClose) that some node of `root` has a script for.
pub fn formEventNames(a: Allocator, root: *const TNode) ![]const []const u8 {
    var seen: std.EnumSet(Activity) = .empty;
    var stack: std.ArrayList(*const TNode) = .empty;
    try stack.append(a, root);
    while (stack.pop()) |t| {
        if (t.props) |p| for (p.events.items) |e| if (e.script != null) seen.insert(e.activity);
        for (t.members) |m| try stack.append(a, m);
        for (t.children.items) |c| try stack.append(a, c);
    }
    var out: std.ArrayList([]const u8) = .empty;
    for ([_]Activity{ .pre_print, .post_print, .pre_sign, .post_sign, .doc_close }) |e| if (seen.contains(e)) try out.append(a, e.name());
    return out.items;
}

fn addEventNames(a: Allocator, t: *const TNode, seen: *std.EnumSet(Activity), out: *std.ArrayList([]const u8)) !void {
    const p = t.props orelse return;
    for (p.events.items) |e| {
        if ((e.script == null and e.action == null) or e.ref != null or seen.contains(e.activity)) continue;
        seen.insert(e.activity);
        try out.append(a, e.activity.name());
    }
}

/// Whether node `t` listens to another node's events.
fn listens(t: *const TNode) bool {
    const p = t.props orelse return false;
    for (p.events.items) |e| if (e.ref != null) return true;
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
    /// The data scope of the children of a container.
    scope: ?*xfa.DNode = null,
    som: []const u8,
    /// Index among the siblings of the same name (of the same class when
    /// unnamed).
    index: usize = 0,

    // Script state.
    loaded: bool = false,
    value: []const u8 = "",
    /// The value before scripts ran.
    original: []const u8 = "",
    /// The value this fill gave the field, and the one it had before.
    user: ?[]const u8 = null,
    prev: []const u8 = "",
    presence: ?[]const u8 = null,
    access: ?[]const u8 = null,
    mandatory: ?Test = null,
    /// A calculation of this node was overridden or replaced (noted once).
    override_noted: bool = false,
    /// Taken out of the form (a removed subform instance and its fields).
    detached: bool = false,
    /// The items of a choice list once scripts changed them.
    items: ?*Items = null,
    /// Presentation properties scripts set (or the saved form state
    /// restored), by path from the node: "caption.value.text.value",
    /// "border.fill.color.value", "font.typeface", "w" (see propPath).
    props: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    /// Why its validation failed (errorText).
    error_text: ?[]const u8 = null,

    fn holdsValue(n: *const FNode) bool {
        return n.t.holdsValue();
    }

    /// A radio button of an exclusion group: its value is derived from
    /// the group's.
    fn isMember(n: *const FNode) bool {
        const p = n.parent orelse return false;
        return p.t.kind == .excl_group;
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

/// The items of a choice list: display texts and save values.
pub const Items = struct {
    display: std.ArrayList([]const u8) = .empty,
    save: std.ArrayList([]const u8) = .empty,
};

/// Add a node for template node `t` under `parent` (null: the root);
/// `scope` is the data scope of a container's children.
pub fn addNode(a: Allocator, parent: ?*FNode, t: *const TNode, som: []const u8, inst: ?*xfa.Inst, data: ?*xfa.DNode, scope: ?*xfa.DNode) !*FNode {
    const n = try a.create(FNode);
    n.* = .{ .t = t, .parent = parent, .inst = inst, .data = data, .scope = scope, .som = som, .index = somIndex(som) };
    if (parent) |p| try p.children.append(a, n);
    return n;
}

fn somIndex(som: []const u8) usize {
    if (som.len < 3 or som[som.len - 1] != ']') return 0;
    const open = std.mem.lastIndexOfScalar(u8, som, '[') orelse return 0;
    return std.fmt.parseInt(usize, som[open + 1 .. som.len - 1], 10) catch 0;
}

/// Most presentation properties set on one node.
pub const max_props = 64;

/// The path a presentation property is kept under: the shortcuts of
/// the form DOM (fillColor, borderColor ...) as the template elements
/// they set; other paths as they are.
pub fn propPath(path: []const u8) []const u8 {
    const map = [_][2][]const u8{
        .{ "fillColor", "border.fill.color.value" }, .{ "borderColor", "border.edge.color.value" },
        .{ "borderWidth", "border.edge.thickness" }, .{ "fontColor", "font.fill.color.value" },
        .{ "hAlign", "para.hAlign" },                .{ "vAlign", "para.vAlign" },
        .{ "toolTip", "assist.toolTip.value" },
    };
    for (map) |m| if (eql(path, m[0])) return m[1];
    return path;
}

/// How a field shows value `v`: formatted with its display picture, or
/// the display text of the list item saved as `v`.
pub fn displayText(a: Allocator, t: *const TNode, v: []const u8) ![]const u8 {
    if (v.len == 0) return v;
    if (t.kind == .field and t.ui == .choice and t.save.len > 0) {
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, v, '\n');
        var first = true;
        while (it.next()) |line| {
            if (!first) try out.append(a, '\n');
            first = false;
            var shown = line;
            for (t.save, 0..) |sv, i| if (eql(sv, line) and i < t.items.len) {
                shown = t.items[i];
                break;
            };
            try out.appendSlice(a, shown);
        }
        return out.items;
    }
    const pic = (if (t.props) |p| p.picture else null) orelse return v;
    const input: picture.Value = switch (valueType(t)) {
        .decimal, .float, .integer => if (number(v)) |x| .{ .number = x } else .{ .text = v },
        else => .{ .text = v },
    };
    return (try picture.format(a, pic, input, picture.locale(null))) orelse v;
}

/// Record the value this fill gives a field, and the one it had.
pub fn userValue(a: Allocator, n: *FNode, text: []const u8, prev: []const u8) !void {
    n.user = try a.dupe(u8, text);
    n.prev = try a.dupe(u8, prev);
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
    /// A button (or other field) to click once the values given are
    /// entered, by SOM path, as the editor does.
    click: ?[]const u8 = null,
    /// Only open the form (initialize, calculations, ready, docReady),
    /// as a viewer does to show it.
    open_only: bool = false,
    /// Open the form as a viewer does when the document is opened, and
    /// report what the scripts changed so that it is saved (the values,
    /// added instances, the form state); no validations, preSave or
    /// postSave.
    opening: bool = false,
    /// An event of the form as a whole to run after the click (prePrint,
    /// postPrint, preSign, postSign, docClose), as a viewer does around
    /// printing, signing and closing. After docClose nothing is saved.
    event: ?Activity = null,
};

/// What scripts asked the viewer to do once they have run: import or
/// export the form data, or print.
pub const Request = struct {
    kind: enum { import_data, export_data, print },
    /// The file named (importData, exportData).
    file: []const u8 = "",
    /// exportData: the whole XDP (else the data only).
    xdp: bool = true,
};

const max_requests = 4;
/// loadXML without its second argument ignores the XML's root element,
/// adding its children (Adobe's default).
const load_ignore_root = true;
/// Most xfa.form.remerge calls in one run.
const max_remerges = 16;

pub const Result = struct {
    notes: []const Note = &.{},
    /// Fields whose values the scripts changed (already in the data when
    /// they are bound to it).
    changed: []const *FNode = &.{},
    /// Subform instances the scripts added and removed.
    added: usize = 0,
    removed: usize = 0,
    /// The field to click was found.
    clicked: bool = false,
    /// Presentation properties, presence, access, list items or values of
    /// fields bound to no data changed (the form state to save).
    state_changed: bool = false,
    /// A script set xfa.event.cancelAction in the form event run
    /// (Options.event).
    cancelled: bool = false,
    requests: []const Request = &.{},
    /// The form, merged again when a script called xfa.form.remerge.
    form: ?*xfa.Form = null,
};

// Running

const Event = Activity;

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
/// The occur object of an instance manager.
const ref_occur: u8 = 4;
/// A presentation property of a node (border, font, caption ...).
const ref_prop: u8 = 5;
/// The children of a data node (`nodes`): a list with append, insert,
/// remove, item and namedItem.
const ref_datalist: u8 = 6;

const NameIndex = std.StringHashMapUnmanaged(std.ArrayList(*FNode));

/// The instance manager of a subform: the instances of `t` under
/// `parent`, and its occurrence limits (which scripts may change).
const Manager = struct {
    parent: *FNode,
    t: *const TNode,
    min: usize,
    max: ?usize,
    initial: usize,
    /// Its instances' data groups are kept (it has more than min).
    persisted: bool = false,
};

/// A presentation property: its owner and path (`border.fill.color`).
const Prop = struct { owner: *FNode, path: []const u8 };

/// Most runs nested in one another (a script running another's event).
const max_nesting = 8;

/// What `xfa.event` holds while an event runs.
const EventCtx = struct {
    change: []const u8 = "",
    prev_text: []const u8 = "",
    full_text: []const u8 = "",
    sel_start: f64 = 0,
    sel_end: f64 = 0,
    commit_key: f64 = 0,
    cancel: bool = false,
    target: ?*FNode = null,
};

/// Work queued while a script runs, done once it has finished.
const Pending = struct { node: *FNode, what: enum { initialize, index_change } };

const Runner = struct {
    f: *xfa.Form,
    gpa: Allocator,
    /// Lives as long as the fill.
    a: Allocator,
    root: *FNode,
    order: []const *FNode,
    /// The form changed shape since `order` was made.
    order_dirty: bool = false,
    budget: sandbox.Budget,
    d: Diag = .{},
    now: i64,
    this: *FNode,
    lang: Lang = .formcalc,
    event: Event = .initialize,
    ev: EventCtx = .{},
    /// Runs in progress (a script running another's event).
    depth: u8 = 0,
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
    /// A value or the shape of the form changed since calculations last
    /// ran.
    dirty: bool = true,
    calculating: bool = false,
    /// After the save (postSave): changes are not kept.
    saved: bool = false,
    /// Only open the form (Options.open_only, Options.opening).
    open_only: bool = false,
    opening: bool = false,
    /// Options.event.
    app_event: ?Activity = null,
    value_bytes: usize = 0,
    stopped: bool = false,
    pending: std.ArrayList(Pending) = .empty,
    draining: bool = false,
    /// Nodes with events listening to other nodes, and those events.
    listeners: std.ArrayList(*FNode) = .empty,
    listened: std.EnumSet(Activity) = .empty,
    /// Presentation properties, presence, access, list items or values
    /// of fields bound to no data changed: the form state to save.
    state_dirty: bool = false,
    requests: std.ArrayList(Request) = .empty,
    /// Times the form was merged again (xfa.form.remerge), and the fields
    /// whose values went into the data then.
    remerges: usize = 0,
    flushed: std.ArrayList(*FNode) = .empty,
    added: usize = 0,
    removed: usize = 0,
    /// Memory for what a host call hands a script: the running script's
    /// own (limited) arena, else `a`.
    tmp: Allocator,

    fn host(r: *Runner) sandbox.Host {
        return .{ .ctx = r, .vt = &vtable };
    }

    /// Note something once (scripts run again on every pass).
    fn note(r: *Runner, level: Note.Level, comptime fmt: []const u8, args: anytype) sandbox.Error!void {
        if (r.notes.items.len >= max_notes) {
            r.dropped_notes += 1;
            return;
        }
        // Formatted on the stack, no further than a note keeps (a script
        // may give a megabyte on every call), and kept only when new. Not
        // from the run's arena: it may be what ran out.
        var buf: [max_clean]u8 = undefined;
        const text = noteText(&buf, fmt, args);
        const gop = try r.noted.getOrPut(r.a, text);
        if (gop.found_existing) return;
        const kept = r.a.dupe(u8, text) catch |e| {
            _ = r.noted.remove(text);
            return e;
        };
        gop.key_ptr.* = kept;
        try r.notes.append(r.a, .{ .level = level, .text = kept });
    }

    // Values

    fn load(r: *Runner, n: *FNode) sandbox.Error![]const u8 {
        if (n.isMember()) {
            // A radio button is on when its group has its on value.
            const on = if (n.t.items.len > 0) n.t.items[0] else "";
            const gv = try r.load(n.parent.?);
            return if (on.len > 0 and eql(gv, on)) on else "";
        }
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
        if (n.isMember()) {
            const on = if (n.t.items.len > 0) n.t.items[0] else "";
            const group = n.parent.?;
            if (on.len > 0 and eql(text, on)) return r.setText(group, on);
            if (eql(try r.load(group), on)) return r.setText(group, "");
            return;
        }
        const old = try r.load(n);
        if (eql(old, text)) return;
        try r.account(text.len);
        n.value = try r.a.dupe(u8, text);
        r.changed = true;
        r.dirty = true;
        // A value the data does not keep is part of the form state.
        if (n.data == null and !r.saved) r.state_dirty = true;
    }

    /// Count bytes kept for the rest of the fill against max_value_bytes.
    fn account(r: *Runner, len: usize) sandbox.Error!void {
        r.value_bytes += len;
        if (r.value_bytes > max_value_bytes or r.f.tooLarge()) return r.fail("the form's values grew too large");
    }

    /// The value scripts see: null when empty, a number for numeric
    /// fields, else text.
    fn typed(r: *Runner, n: *FNode) sandbox.Error!HValue {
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

    fn formatted(r: *Runner, a: Allocator, n: *FNode) sandbox.Error![]const u8 {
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

    fn compile(r: *Runner, n: *const FNode, s: *const Script, event: Event) sandbox.Error!?Compiled {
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

    fn scriptError(r: *Runner, n: *const FNode, event: Event, msg: []const u8, line: u32) sandbox.Error!void {
        const gop = try r.reported.getOrPut(r.a, .{ n, event });
        if (gop.found_existing) return;
        if (line > 0) {
            try r.note(.warning, "script error in {s} ({s}, line {d}): {s}", .{ n.som, event.text(), line, msg });
        } else try r.note(.warning, "script error in {s} ({s}): {s}", .{ n.som, event.text(), msg });
    }

    /// Run a script of `n`; null when it failed (noted). A calculation's
    /// result becomes the node's value; a validation's is the verdict.
    /// A script may run another's (execEvent): the run in progress is
    /// set aside and taken up again.
    fn exec(r: *Runner, n: *FNode, s: *const Script, event: Event) sandbox.Error!?bool {
        if (r.stopped or n.detached) return null;
        if (r.budget.exhausted()) return r.halt("the form's scripts used up their step budget");
        if (r.depth >= max_nesting) {
            try r.scriptError(n, event, "scripts run one another too deeply", 0);
            return null;
        }
        // The form has taken too much memory (xfa.max_bytes): no more
        // scripts run, and the form is refused.
        if (r.f.tooLarge()) return error.OutOfMemory;
        const c = (try r.compile(n, s, event)) orelse return null;
        const saved_this = r.this;
        const saved_lang = r.lang;
        const saved_event = r.event;
        const saved_d = r.d;
        const saved_tmp = r.tmp;
        defer {
            r.this = saved_this;
            r.lang = saved_lang;
            r.event = saved_event;
            r.d = saved_d;
            r.tmp = saved_tmp;
        }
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
        if (r.depth == 0) r.budget.begin();
        r.depth += 1;
        defer r.depth -= 1;
        const result = switch (c) {
            .fc => |x| formcalc.run(a, x, r.host(), &r.budget, &r.d),
            .js => |x| js.run(a, x, r.host(), &r.budget, &r.d),
        } catch |e| {
            if (r.stopped) return null;
            const msg = switch (e) {
                error.ScriptError => r.d.message,
                else => sandbox.describe(e),
            };
            // No more of the message than a note keeps.
            try r.scriptError(n, event, msg[0..@min(msg.len, max_note + 8)], r.d.line);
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
            else => return true,
        }
    }

    /// Stop running scripts, noting why.
    fn halt(r: *Runner, why: []const u8) sandbox.Error!?bool {
        if (!r.stopped) try r.note(.warning, "scripts stopped: {s}", .{why});
        r.stopped = true;
        return null;
    }

    fn props(n: *const FNode) ?*const Props {
        return n.t.props;
    }

    /// Run the scripts node `n` has for an event. Calculations are brought
    /// up to date first (except for initialize events, which come before
    /// them), so that the scripts see current values.
    fn fire(r: *Runner, n: *FNode, activity: Activity) sandbox.Error!void {
        if (n.detached or r.stopped) return;
        var any = false;
        if (props(n)) |p| for (p.events.items) |*e| if (e.activity == activity and e.ref == null) {
            try r.runEvent(n, e, &any);
        };
        // Nodes listening to this one's events.
        if (r.listened.contains(activity)) {
            var i: usize = 0;
            while (i < r.listeners.items.len) : (i += 1) {
                const l = r.listeners.items[i];
                if (l.detached) continue;
                for (props(l).?.events.items) |*e| if (e.activity == activity) if (e.ref) |ref| {
                    if (!try r.listensTo(l, ref, n)) continue;
                    const saved = r.ev.target;
                    defer r.ev.target = saved;
                    r.ev.target = n;
                    try r.runEvent(l, e, &any);
                };
            }
        }
        if (any and r.depth == 0) try r.drain();
    }

    fn runEvent(r: *Runner, n: *FNode, e: *const EventScript, any: *bool) sandbox.Error!void {
        if (!any.* and e.activity != .initialize and e.script != null and r.depth == 0) try r.ensureCalculated();
        any.* = true;
        if (e.script) |*s| _ = try r.exec(n, s, e.activity);
        if (e.action) |act| try r.perform(n, act);
    }

    /// An event's action, with the events of the form around it
    /// (preSubmit and postSubmit, preExecute and postExecute, preSign
    /// and postSign). What would reach the network, or needs a
    /// certificate, is not done; a note says so.
    fn perform(r: *Runner, n: *FNode, act: Action) sandbox.Error!void {
        if (r.stopped or n.detached) return;
        if (r.saved) return r.note(.info, "{s}: {s} is not done after the form was saved", .{ n.som, actionName(act) });
        const pre: Activity, const post: Activity = switch (act.kind) {
            .submit => .{ .pre_submit, .post_submit },
            .execute => .{ .pre_execute, .post_execute },
            .sign_data => .{ .pre_sign, .post_sign },
        };
        if (act.kind == .submit) {
            // A viewer submits only a form whose fields are valid.
            try r.ensureCalculated();
            if (!try r.validateTree(r.root)) return r.note(.warning, "{s}: the form was not submitted: some fields failed their validations", .{n.som});
        }
        if (try r.formEvent(pre, n)) return r.note(.info, "{s}: a {s} script cancelled {s}", .{ n.som, pre.text(), actionName(act) });
        switch (act.kind) {
            .submit => try r.note(.info, "{s}: submitting the form ({s}) to {s} was not done: pdftools does not send forms over the network", .{ n.som, act.format, if (act.target.len > 0) act.target else "its server" }),
            .execute => try r.note(.info, "{s}: running the data connection {s} ({s}) was not done: pdftools does not connect to web services or databases", .{ n.som, if (act.target.len > 0) act.target else "(unnamed)", act.format }),
            .sign_data => try r.note(.info, "{s}: signing the form data ({s}) was not done: XML data signatures are not made; sign the PDF with pdftools sign", .{ n.som, act.target }),
        }
        _ = try r.formEvent(post, n);
    }

    fn actionName(act: Action) []const u8 {
        return switch (act.kind) {
            .submit => "the submission",
            .execute => "the data connection",
            .sign_data => "signing the data",
        };
    }

    /// Run event `activity` of the form as a whole (on every node that
    /// has it) for node `target`; whether a script cancelled the action
    /// (xfa.event.cancelAction).
    fn formEvent(r: *Runner, activity: Activity, target: ?*FNode) sandbox.Error!bool {
        const saved = r.ev;
        defer r.ev = saved;
        r.ev = .{ .target = target };
        try r.fireAll(activity);
        return r.ev.cancel;
    }

    /// xfa.form.remerge: the values so far go into the data, and the form
    /// is merged with it again. The old nodes are taken out of the form
    /// (scripts holding them change nothing); the new ones are
    /// initialized and calculated, as when the form opens.
    fn remerge(r: *Runner) sandbox.Error!void {
        if (r.saved) return r.fail("the form cannot be merged again after it was saved");
        r.remerges += 1;
        if (r.remerges > max_remerges) return r.fail("the form was merged with its data again too many times");
        try r.refreshOrder();
        for (r.order) |n| {
            if (n.detached or !n.loaded or !n.holdsValue() or n.isMember()) continue;
            if (eql(n.value, n.original)) continue;
            writeValue(r.f, r.a, n) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => r.fail("the form's data cannot be written"),
            };
            try r.flushed.append(r.a, n);
        }
        const g = r.f.remerge() catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => r.fail("the form cannot be merged with its data again"),
        };
        for (r.order) |n| n.detached = true;
        const old_this = r.this;
        r.f = g;
        r.root = g.root_node.?;
        r.names = .empty;
        r.bound = .empty;
        r.managers = .empty;
        r.listeners = .empty;
        r.listened = .empty;
        r.pending = .empty;
        r.order = try documentOrder(r.a, r.root);
        r.order_dirty = false;
        for (r.order) |n| {
            try r.addListener(n);
            if (n.holdsValue() and !n.isMember()) if (n.data) |d| {
                const gop = try r.bound.getOrPut(r.a, d);
                if (!gop.found_existing) gop.value_ptr.* = n;
            };
        }
        r.dirty = true;
        // The running script goes on from the same place in the new form.
        r.this = r.root;
        for (r.order) |n| if (eql(n.som, old_this.som)) {
            r.this = n;
            break;
        };
        try r.fireAll(.initialize);
        try r.fireAll(.index_change);
        try r.calculate();
    }

    /// Something for the viewer to do after the scripts have run.
    fn request(r: *Runner, req: Request) sandbox.Error!void {
        for (r.requests.items) |q| if (q.kind == req.kind) return;
        if (r.requests.items.len >= max_requests) return;
        var kept = req;
        kept.file = try r.a.dupe(u8, req.file[0..@min(req.file.len, 256)]);
        try r.requests.append(r.a, kept);
    }

    /// Whether the event `ref` of node `l` names node `n`.
    fn listensTo(r: *Runner, l: *FNode, ref: []const u8, n: *FNode) sandbox.Error!bool {
        const saved = r.this;
        defer r.this = saved;
        r.this = l;
        const refs = r.resolveSom(l, ref) catch |e| switch (e) {
            error.ScriptError => return false,
            else => |x| return x,
        };
        for (refs) |x| if (asForm(x) == n) return true;
        return false;
    }

    /// Whether events of `activity` on `n` may run any script.
    fn wants(r: *Runner, n: *const FNode, activity: Activity) bool {
        return hasEvent(n.t, activity) or r.listened.contains(activity);
    }

    /// Note the nodes listening to other nodes' events.
    fn addListener(r: *Runner, n: *FNode) !void {
        if (!listens(n.t)) return;
        try r.listeners.append(r.a, n);
        for (props(n).?.events.items) |e| if (e.ref != null) r.listened.insert(e.activity);
    }

    /// Run `activity` on every node, in document order.
    fn fireAll(r: *Runner, activity: Activity) sandbox.Error!void {
        try r.refreshOrder();
        for (r.order) |n| try r.fire(n, activity);
    }

    /// Do what scripts queued: initialize new instances, tell instances
    /// their index changed.
    fn drain(r: *Runner) sandbox.Error!void {
        if (r.draining) return;
        r.draining = true;
        defer r.draining = false;
        var i: usize = 0;
        while (i < r.pending.items.len and !r.stopped) : (i += 1) {
            const p = r.pending.items[i];
            if (p.node.detached) continue;
            switch (p.what) {
                .initialize => {
                    var stack: std.ArrayList(*FNode) = .empty;
                    try stack.append(r.a, p.node);
                    while (stack.pop()) |x| {
                        try r.fire(x, .initialize);
                        var k = x.children.items.len;
                        while (k > 0) {
                            k -= 1;
                            try stack.append(r.a, x.children.items[k]);
                        }
                    }
                },
                .index_change => try r.fire(p.node, .index_change),
            }
        }
        r.pending.clearRetainingCapacity();
    }

    /// The nodes in document order, made again when the form changed
    /// shape.
    fn refreshOrder(r: *Runner) sandbox.Error!void {
        if (!r.order_dirty) return;
        r.order_dirty = false;
        r.order = try documentOrder(r.a, r.root);
    }

    /// Calculations, pass after pass until no value changes (at most
    /// max_passes).
    fn calculate(r: *Runner) sandbox.Error!void {
        if (r.calculating or r.stopped) return;
        r.calculating = true;
        defer r.calculating = false;
        var settled = false;
        var pass: usize = 0;
        while (pass < max_passes and !r.stopped) : (pass += 1) {
            r.changed = false;
            try r.refreshOrder();
            for (r.order) |n| {
                if (n.detached) continue;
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
            try r.drain();
            if (!r.changed) {
                settled = true;
                break;
            }
        }
        r.dirty = false;
        if (!settled and !r.stopped) try r.note(.warning, "calculations did not settle after {d} passes", .{max_passes});
    }

    fn ensureCalculated(r: *Runner) sandbox.Error!void {
        if (r.dirty) try r.calculate();
    }

    /// Enter the value the fill gives field `n`, as a user would: enter,
    /// preOpen (drop-down lists), change (when the value differs; its
    /// script may change what is entered through xfa.event.change),
    /// postOpen, full (past maxChars), click (check boxes and radio
    /// buttons) and exit.
    fn enterValue(r: *Runner, n: *FNode, given: []const u8) sandbox.Error!void {
        const dropdown = n.t.kind == .field and n.t.ui == .choice and !n.t.list_box;
        const prev = try r.load(n);
        _ = try r.entryEvent(n, .enter, .{});
        if (dropdown) _ = try r.entryEvent(n, .pre_open, .{});
        var text = given;
        if (!eql(prev, given)) {
            if (r.wants(n, .change)) {
                const ctx: EventCtx = .{ .change = given, .prev_text = prev, .full_text = given, .sel_end = @floatFromInt(utf16Len(prev)) };
                text = try r.entryEvent(n, .change, ctx) orelse given;
            }
            r.setText(n, text) catch |e| switch (e) {
                error.ScriptError => _ = try r.halt(r.d.message),
                else => |x| return x,
            };
        }
        // What the data holds: the value given (a changed one is written
        // with the scripts' other changes).
        n.original = given;
        n.user = text;
        if (dropdown) _ = try r.entryEvent(n, .post_open, .{});
        if (n.t.max_chars) |mc| if (utf16Len(text) > mc) {
            _ = try r.entryEvent(n, .full, .{ .change = text, .full_text = text, .prev_text = prev });
        };
        if (n.t.kind == .excl_group) {
            for (n.children.items) |m| if (m.isMember() and text.len > 0 and m.t.items.len > 0 and eql(m.t.items[0], text)) {
                _ = try r.entryEvent(m, .click, .{});
            };
            _ = try r.entryEvent(n, .click, .{});
        } else if (n.t.ui == .check) _ = try r.entryEvent(n, .click, .{});
        _ = try r.entryEvent(n, .exit, .{ .commit_key = 3 });
    }

    /// Fire an event of a field being entered, with `ctx` in xfa.event;
    /// for change, the text entered after the scripts had their say.
    fn entryEvent(r: *Runner, n: *FNode, activity: Activity, ctx: EventCtx) sandbox.Error!?[]const u8 {
        if (!r.wants(n, activity)) return null;
        const saved = r.ev;
        defer r.ev = saved;
        r.ev = ctx;
        r.ev.target = n;
        try r.fire(n, activity);
        if (activity != .change) return null;
        return try r.newText(r.a);
    }

    /// prevText with the selection replaced by change.
    fn newText(r: *Runner, a: Allocator) sandbox.Error![]const u8 {
        const p = r.ev.prev_text;
        const n16 = utf16Len(p);
        const s = clampIndex(r.ev.sel_start, n16);
        const e = @max(s, clampIndex(r.ev.sel_end, n16));
        return std.mem.concat(a, u8, &.{ p[0..utf16Offset(p, s)], r.ev.change, p[utf16Offset(p, e)..] });
    }

    /// Click field `n` (a button), as the editor does: mouseEnter, enter,
    /// mouseDown, mouseUp, click, exit, mouseExit.
    fn clickField(r: *Runner, n: *FNode) sandbox.Error!void {
        for ([_]Activity{ .mouse_enter, .enter, .mouse_down, .mouse_up, .click, .exit, .mouse_exit }) |act| {
            _ = try r.entryEvent(n, act, .{ .commit_key = if (act == .exit) 1 else 0 });
        }
    }

    fn findSom(r: *Runner, som: []const u8) sandbox.Error!?*FNode {
        var want: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, som, '.');
        var first = true;
        while (it.next()) |st| {
            if (!first) try want.append(r.a, '.');
            first = false;
            try want.appendSlice(r.a, st);
            if (std.mem.indexOfScalar(u8, st, '[') == null) try want.appendSlice(r.a, "[0]");
        }
        try r.refreshOrder();
        for (r.order) |n| if (eql(n.som, want.items)) return n;
        return null;
    }

    fn runAll(r: *Runner, click: ?[]const u8) !Result {
        var res: Result = .{};
        // Fields given a value show the one they had until it is entered.
        for (r.order) |n| if (n.user != null) {
            n.loaded = true;
            n.value = n.prev;
            n.original = n.prev;
        };
        // Opening the form: initialize, indexChange (of the instances the
        // merge made), calculate, form:ready, layout:ready and docReady.
        try r.fireAll(.initialize);
        try r.fireAll(.index_change);
        try r.calculate();
        for ([_]Activity{ .form_ready, .layout_ready, .doc_ready }) |act| try r.fireAll(act);
        if (r.open_only) {
            try r.ensureCalculated();
            res.notes = r.notes.items;
            return res;
        }
        if (r.opening) try r.ensureCalculated() else {
            // The values given are entered, field by field in document order.
            try r.refreshOrder();
            for (r.order) |n| if (n.user) |u| if (!n.detached and !r.stopped) try r.enterValue(n, u);

            // A click.
            if (click) |som| if (try r.findSom(som)) |n| {
                res.clicked = true;
                try r.clickField(n);
            };

            // An event of the form as a whole: printing, signing, closing.
            if (r.app_event) |act| {
                try r.ensureCalculated();
                res.cancelled = try r.formEvent(act, null);
                if (act == .doc_close) {
                    // The form is closed: nothing is validated or saved.
                    res.notes = r.notes.items;
                    res.requests = r.requests.items;
                    return res;
                }
            }

            // Calculations, until the values settle; then validations.
            try r.ensureCalculated();
            try r.validateAll();

            // Saving: preSave may still change values.
            try r.fireAll(.pre_save);
            try r.ensureCalculated();
        }

        // What changed (before a remerge too).
        var changed: std.ArrayList(*FNode) = .empty;
        try changed.appendSlice(r.a, r.flushed.items);
        try r.refreshOrder();
        for (r.order) |n| {
            if (n.detached or !n.loaded or !n.holdsValue()) continue;
            if (eql(n.value, n.original)) continue;
            try changed.append(r.a, n);
        }
        if (r.flushed.items.len > 0) {
            // Each field once, as it is now.
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            var i = changed.items.len;
            while (i > 0) {
                i -= 1;
                if ((try seen.getOrPut(r.a, changed.items[i].som)).found_existing) _ = changed.orderedRemove(i);
            }
        }
        // postSave: what it changes is not saved.
        var kept: std.ArrayList([]const u8) = .empty;
        for (r.order) |n| try kept.append(r.a, n.value);
        const order = r.order;
        if (!r.opening) {
            r.saved = true;
            try r.fireAll(.post_save);
            for (order, kept.items) |n, v| n.value = v;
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
        if (r.added > 0 or r.removed > 0) {
            try r.notes.insert(r.a, 0, .{ .level = .info, .text = try std.fmt.allocPrint(r.a, "scripts added {d} and removed {d} subform instance(s)", .{ r.added, r.removed }) });
        }
        if (r.dropped_notes > 0) try r.notes.append(r.a, .{ .level = .info, .text = try std.fmt.allocPrint(r.a, "{d} more note(s) from scripts not shown", .{r.dropped_notes}) });
        res.notes = r.notes.items;
        res.changed = changed.items;
        res.added = r.added;
        res.removed = r.removed;
        res.requests = r.requests.items;
        res.state_changed = r.state_dirty;
        if (r.remerges > 0) res.form = r.f;
        return res;
    }

    /// Validations (`<validate>` null, format and script tests), then the
    /// validationState events of the fields that failed.
    fn validateAll(r: *Runner) sandbox.Error!void {
        try r.refreshOrder();
        var failed: std.ArrayList(*FNode) = .empty;
        for (r.order) |n| {
            if (r.stopped) break;
            if (try r.validateNode(n)) |msg| {
                n.error_text = msg;
                try failed.append(r.a, n);
            }
        }
        for (failed.items) |n| try r.fire(n, .validation_state);
    }

    /// Validate one node; the message when it fails.
    fn validateNode(r: *Runner, n: *FNode) sandbox.Error!?[]const u8 {
        if (n.detached or !n.holdsValue() or n.isMember()) return null;
        const val: ?*const Validate = if (props(n)) |p| (if (p.validate) |*v| v else null) else null;
        if (val == null and n.mandatory == null) return null;
        const v = try r.load(n);
        const label = n.som;
        const null_test = n.mandatory orelse val.?.null_test;
        if (v.len == 0) {
            if (null_test != .disabled) {
                const msg = (if (val) |x| x.msg_null else null) orelse "a value is required";
                try r.validationFailed(label, null_test, msg);
                return msg;
            }
            return null;
        }
        const x = val orelse return null;
        if (x.picture) |pic| if (x.format_test != .disabled) {
            const input: picture.Value = switch (valueType(n.t)) {
                .decimal, .float, .integer => if (number(v)) |y| .{ .number = y } else .{ .text = v },
                else => .{ .text = v },
            };
            if ((try picture.format(r.a, pic, input, picture.locale(null))) == null) {
                const msg = x.msg_format orelse try std.fmt.allocPrint(r.a, "the value does not fit the pattern {s}", .{pic});
                try r.validationFailed(label, x.format_test, msg);
                return msg;
            }
        };
        if (x.script) |*sc| if (x.script_test != .disabled) {
            const ok = (try r.exec(n, sc, .validate)) orelse return null;
            if (!ok) {
                const msg = x.msg_script orelse "the value is not valid";
                try r.validationFailed(label, x.script_test, msg);
                return msg;
            }
        };
        return null;
    }

    fn validationFailed(r: *Runner, label: []const u8, level: Test, msg: []const u8) sandbox.Error!void {
        try r.note(.warning, "{s}: validation {s}: {s}", .{ label, if (level == .error_) "error" else "warning", msg });
    }

    // Name resolution

    /// Children of `n` called `name`, looking through unnamed containers
    /// (an index per node, built once).
    fn childrenNamed(r: *Runner, n: *const FNode, name: []const u8, out: *std.ArrayList(*FNode)) sandbox.Error!void {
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
    fn pick(r: *Runner, cands: []const *FNode, index: sandbox.Index) sandbox.Error![]const Ref {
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

    fn scriptObject(r: *Runner, n: *const FNode, name: []const u8) sandbox.Error!?HValue {
        const p = props(n) orelse return null;
        for (p.objects.items) |*o| if (eql(o.name, name)) {
            if (r.lang != .javascript or o.script.lang != .javascript) return r.fail("script objects are supported in JavaScript only");
            return .{ .script = .{ .key = o, .text = o.script.text, .javascript = o.script.lang == .javascript } };
        };
        return null;
    }

    /// The instance manager of subform `name` in scope from `from`.
    fn manager(r: *Runner, from: *FNode, name: []const u8) sandbox.Error!?*Manager {
        var anc: ?*FNode = from;
        while (anc) |n| : (anc = n.parent) {
            try r.budget.step(1 + n.t.children.items.len);
            if (try findTemplateChild(n, name, 0)) |found| {
                const key = .{ found[0], found[1] };
                if (r.managers.get(key)) |m| return m;
                const m = try r.a.create(Manager);
                const t = found[1];
                m.* = .{ .parent = found[0], .t = t, .min = t.min, .max = t.max, .initial = t.initial };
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

    /// The instances of a manager: the children of its parent made from
    /// its template subform.
    fn instances(r: *Runner, m: *const Manager) sandbox.Error![]*FNode {
        try r.budget.step(m.parent.children.items.len);
        var out: std.ArrayList(*FNode) = .empty;
        for (m.parent.children.items) |c| if (c.t == m.t) try out.append(r.tmp, c);
        return out.items;
    }

    /// One step from a form node.
    fn stepForm(r: *Runner, n: *FNode, s: sandbox.Step) sandbox.Error![]const Ref {
        var cands: std.ArrayList(*FNode) = .empty;
        switch (s.kind) {
            .name => {
                try r.childrenNamed(n, s.name, &cands);
                if (cands.items.len == 0 and s.name.len > 1 and s.name[0] == '_') {
                    if (try r.manager(n, s.name[1..])) |m| return r.tmp.dupe(Ref, &.{managerRef(m)});
                }
            },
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
        return r.walkSom(s, i, cur);
    }

    /// Resolve a SOM expression string from a node of the data DOM (or
    /// the datasets): its names are that node's children; `$...`, `!` and
    /// `xfa` start from the top.
    fn resolveSomAt(r: *Runner, base: Ref, som: []const u8) sandbox.Error![]const Ref {
        if (asForm(base)) |n| return r.resolveSom(n, som);
        const s = std.mem.trim(u8, som, " \t\r\n");
        if (s.len == 0 or s.len > 4096) return &.{};
        if (s[0] == '!' or s[0] == '$') return r.resolveSom(r.this, s);
        var i: usize = 0;
        const st = parseStep(s, &i, .name) catch return r.badSom(s);
        if (st.kind != .name) return r.fail("the SOM expression must start with a name");
        if (eql(st.name, "xfa")) return r.resolveSom(r.this, s);
        return r.walkSom(s, i, try r.step(base, st));
    }

    /// The steps of SOM expression `s` after position `i`, from `cur`.
    fn walkSom(r: *Runner, s: []const u8, start: usize, cur0: []const Ref) sandbox.Error![]const Ref {
        var i = start;
        var cur = cur0;
        if (cur.len == 0) return cur;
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
        switch (obj.kind) {
            ref_datalist => return r.getDataList(@ptrCast(@alignCast(obj.ptr)), name),
            ref_manager => return r.getManager(asManager(obj), name),
            ref_occur => {
                const m = asManager(obj);
                if (eql(name, "min")) return .{ .number = @floatFromInt(m.min) };
                if (eql(name, "max")) return .{ .number = if (m.max) |x| @floatFromInt(x) else -1 };
                if (eql(name, "initial")) return .{ .number = @floatFromInt(m.initial) };
                if (eql(name, "className")) return .{ .string = "occur" };
                if (eql(name, "parent")) return .{ .ref = managerRef(m) };
                return null;
            },
            ref_prop => return r.getProp(@ptrCast(@alignCast(obj.ptr)), name),
            else => {},
        }
        if (r.asPseudo(obj)) |p| return r.getPseudo(p, name);
        return null;
    }

    const manager_methods = [_][]const u8{ "addInstance", "removeInstance", "setInstances", "moveInstance", "insertInstance" };

    fn getManager(r: *Runner, m: *Manager, name: []const u8) sandbox.Error!?HValue {
        if (eql(name, "count")) return .{ .number = @floatFromInt(try r.instanceCount(m)) };
        if (eql(name, "min")) return .{ .number = @floatFromInt(m.min) };
        if (eql(name, "max")) return .{ .number = if (m.max) |x| @floatFromInt(x) else -1 };
        if (eql(name, "occur")) return .{ .ref = .{ .ptr = m, .kind = ref_occur } };
        if (eql(name, "name")) return .{ .string = try std.mem.concat(r.tmp, u8, &.{ "_", m.t.name orelse "" }) };
        if (eql(name, "className")) return .{ .string = "instanceManager" };
        if (eql(name, "parent")) return .{ .ref = formRef(m.parent) };
        for (manager_methods) |meth| if (eql(name, meth)) return .{ .method = .{ .obj = managerRef(m), .name = meth } };
        return null;
    }

    const form_methods = [_][]const u8{
        "resolveNode",    "resolveNodes", "execCalculate",       "execValidate",   "execInitialize", "execEvent",  "boundItem",
        "getDisplayItem", "getSaveItem",  "isPropertySpecified", "clearItems",     "addItem",        "deleteItem", "setItems",
        "getItemState",   "setItemState", "getElement",          "clearErrorList",
    };

    /// Presentation properties that are objects (`this.border.fill ...`).
    const prop_roots = [_][]const u8{ "border", "font", "caption", "margin", "para", "ui", "assist", "traversal", "keep", "breakBefore", "breakAfter", "overflow", "bookend", "desc", "extras", "bind", "format", "validate", "calculate", "picture", "value" };
    /// Presentation properties that are text (layout, colours).
    const prop_scalars = [_][]const u8{ "fillColor", "borderColor", "borderWidth", "fontColor", "h", "w", "x", "y", "minH", "minW", "maxH", "maxW", "hAlign", "vAlign", "layout", "locale", "anchorType", "colSpan", "relevant", "rotate", "columnWidths", "validationMessage", "formatMessage", "mandatoryMessage", "use", "usehref", "id" };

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
        if (eql(name, "instanceManager") or eql(name, "occur")) {
            if (n.parent) |p| if (n.t.name) |nm| if (try r.manager(p, nm)) |m| {
                if (eql(name, "occur")) return .{ .ref = .{ .ptr = m, .kind = ref_occur } };
                return .{ .ref = managerRef(m) };
            };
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
        if (eql(name, "errorText")) return .{ .string = n.error_text orelse "" };
        if (eql(name, "toolTip")) return .{ .string = try r.attr(n, "assist.toolTip.value") };
        if (n.t.kind == .field and n.t.ui == .choice) {
            if (eql(name, "length")) return .{ .number = @floatFromInt(displayItems(n).len) };
            if (eql(name, "selectedIndex")) return .{ .number = try r.selectedIndex(n) };
        }
        for (form_methods) |m| if (eql(name, m)) return .{ .method = .{ .obj = formRef(n), .name = m } };
        // A child.
        var cands: std.ArrayList(*FNode) = .empty;
        try r.childrenNamed(n, name, &cands);
        if (cands.items.len > 0) {
            const refs = try r.pick(cands.items, .none);
            if (refs.len > 0) return .{ .ref = refs[0] };
        }
        if (name.len > 1 and name[0] == '_') if (try r.manager(n, name[1..])) |m| return .{ .ref = managerRef(m) };
        if (try r.scriptObject(n, name)) |so| return so;
        for (prop_roots) |p| if (eql(name, p)) return .{ .ref = try r.propRef(n, name) };
        for (prop_scalars) |p| if (eql(name, p)) return .{ .string = try r.attr(n, name) };
        return null;
    }

    // Presentation properties: kept for the rest of the fill (nothing
    // here draws the form), with the template's values where they matter.

    fn propRef(r: *Runner, owner: *FNode, path: []const u8) sandbox.Error!Ref {
        const p = try r.tmp.create(Prop);
        p.* = .{ .owner = owner, .path = path };
        return .{ .ptr = p, .kind = ref_prop };
    }

    /// The text of a presentation property.
    fn attr(r: *Runner, owner: *FNode, path0: []const u8) sandbox.Error![]const u8 {
        _ = r;
        const path = propPath(path0);
        if (owner.props.get(path)) |v| return v;
        if (eql(path, "assist.toolTip.value")) return owner.t.tooltip orelse "";
        if (eql(path, "caption.value.text.value")) return owner.t.caption orelse "";
        if (std.mem.endsWith(u8, path, "presence") or eql(path, "relevant")) return if (eql(path, "relevant")) "" else "visible";
        const p = props(owner);
        if (p) |pp| if (pp.validate) |v| {
            if (eql(path, "validationMessage")) return v.msg_script orelse "";
            if (eql(path, "formatMessage")) return v.msg_format orelse "";
            if (eql(path, "mandatoryMessage")) return v.msg_null orelse "";
        };
        return "";
    }

    fn setAttr(r: *Runner, owner: *FNode, path: []const u8, v: HValue) sandbox.Error!void {
        const text = switch (v) {
            .string => |s| s,
            .number => |x| try picture.numberText(r.tmp, x),
            .boolean => |b| if (b) "1" else "0",
            .null, .undefined => "",
            else => return r.fail("a property takes text"),
        };
        try r.account(text.len + path.len + 32);
        if (owner.props.count() >= max_props) return r.fail("too many properties set on one node");
        try owner.props.put(r.a, try r.a.dupe(u8, propPath(path)), try r.a.dupe(u8, text));
        r.state_dirty = true;
    }

    /// Steps under a presentation property that are objects, not text.
    fn propObject(parent_path: []const u8, name: []const u8) bool {
        const last = if (std.mem.lastIndexOfScalar(u8, parent_path, '.')) |i| parent_path[i + 1 ..] else parent_path;
        if (eql(name, "value")) return eql(last, "caption") or eql(last, "items");
        if (eql(name, "text")) return eql(last, "value");
        const objects = [_][]const u8{ "fill", "color", "edge", "corner", "border", "font", "caption", "margin", "para", "ui", "oneOfChild", "assist", "toolTip", "speak", "linear", "radial", "pattern", "stipple", "solid", "checkButton", "textEdit", "choiceList", "numericEdit", "dateTimeEdit", "button", "imageEdit", "signature", "passwordEdit", "barcode", "comb", "picture", "message", "script", "extras", "desc", "traversal", "keep", "items", "exData", "decimal", "float", "integer", "date", "time", "dateTime", "boolean", "image" };
        for (objects) |o| if (eql(name, o)) return true;
        return false;
    }

    fn getProp(r: *Runner, p: *Prop, name: []const u8) sandbox.Error!?HValue {
        if (eql(name, "className")) {
            const last = if (std.mem.lastIndexOfScalar(u8, p.path, '.')) |i| p.path[i + 1 ..] else p.path;
            return .{ .string = last };
        }
        if (eql(name, "parent")) return .{ .ref = formRef(p.owner) };
        if (eql(name, "getElement") or eql(name, "isPropertySpecified") or eql(name, "setElement")) return .{ .method = .{ .obj = .{ .ptr = p, .kind = ref_prop }, .name = name } };
        if (eql(name, "nodes")) return .{ .list = &.{} };
        const path = try std.mem.concat(r.tmp, u8, &.{ p.path, ".", name });
        if (path.len > 512) return r.fail("property path too long");
        if (propObject(p.path, name)) return .{ .ref = try r.propRef(p.owner, path) };
        return .{ .string = try r.attr(p.owner, path) };
    }

    // Choice lists

    fn displayItems(n: *const FNode) []const []const u8 {
        if (n.items) |it| return it.display.items;
        return n.t.items;
    }

    /// The save value of item `i` (its display text without one).
    fn saveItem(n: *const FNode, i: usize) []const u8 {
        const save = if (n.items) |it| it.save.items else n.t.save;
        if (i < save.len) return save[i];
        return displayItems(n)[i];
    }

    fn itemsOf(r: *Runner, n: *FNode) sandbox.Error!*Items {
        r.state_dirty = true;
        if (n.items) |it| return it;
        const it = try r.a.create(Items);
        it.* = .{};
        try it.display.appendSlice(r.a, n.t.items);
        try it.save.appendSlice(r.a, n.t.save);
        n.items = it;
        return it;
    }

    fn addItem(r: *Runner, n: *FNode, display: []const u8, save: ?[]const u8) sandbox.Error!void {
        const it = try r.itemsOf(n);
        if (it.display.items.len >= 100_000) return r.fail("too many list items");
        try r.account(display.len + (if (save) |s| s.len else 0) + 32);
        if (save != null or it.save.items.len > 0) {
            // Save values for the items before, as their display texts.
            while (it.save.items.len < it.display.items.len) try it.save.append(r.a, it.display.items[it.save.items.len]);
            try it.save.append(r.a, try r.a.dupe(u8, save orelse display));
        }
        try it.display.append(r.a, try r.a.dupe(u8, display));
    }

    fn itemSelected(r: *Runner, n: *FNode, i: usize) sandbox.Error!bool {
        const v = try r.load(n);
        const save = saveItem(n, i);
        var it = std.mem.splitScalar(u8, v, '\n');
        while (it.next()) |x| if (eql(x, save) or eql(x, displayItems(n)[i])) return true;
        return false;
    }

    fn selectedIndex(r: *Runner, n: *FNode) sandbox.Error!f64 {
        for (0..displayItems(n).len) |i| if (try r.itemSelected(n, i)) return @floatFromInt(i);
        return -1;
    }

    fn setItemState(r: *Runner, n: *FNode, i: usize, on: bool) sandbox.Error!void {
        const save = saveItem(n, i);
        if (!n.t.multi_select) {
            if (on) return r.setText(n, save);
            if (try r.itemSelected(n, i)) try r.setText(n, "");
            return;
        }
        var out: std.ArrayList(u8) = .empty;
        var found = false;
        var it = std.mem.splitScalar(u8, try r.load(n), '\n');
        while (it.next()) |x| {
            if (x.len == 0) continue;
            if (eql(x, save) or eql(x, displayItems(n)[i])) {
                found = true;
                if (!on) continue;
            }
            if (out.items.len > 0) try out.append(r.tmp, '\n');
            try out.appendSlice(r.tmp, x);
        }
        if (on and !found) {
            if (out.items.len > 0) try out.append(r.tmp, '\n');
            try out.appendSlice(r.tmp, save);
        }
        try r.setText(n, out.items);
    }

    const data_methods = [_][]const u8{ "resolveNode", "resolveNodes", "loadXML", "saveXML", "clone", "getAttribute", "setAttribute", "isPropertySpecified", "applyXSL" };

    fn getData(r: *Runner, d: *xfa.DNode, name: []const u8) sandbox.Error!?HValue {
        if (eql(name, "value")) return .{ .string = try r.dataValue(d) };
        if (eql(name, "isNull")) return .{ .boolean = (try r.dataValue(d)).len == 0 };
        if (eql(name, "name")) return .{ .string = d.name };
        if (eql(name, "className")) return .{ .string = if (isGroup(d)) "dataGroup" else "dataValue" };
        if (eql(name, "parent")) {
            if (d.parent) |p| return .{ .ref = dataRef(p) };
            return if (d.is_data) .{ .ref = r.pseudoRef(.datasets) } else .null;
        }
        if (eql(name, "nodes")) return .{ .ref = .{ .ptr = d, .kind = ref_datalist } };
        if (eql(name, "isRecord")) return .{ .boolean = d.parent != null and d.parent.?.is_data and isGroup(d) };
        if (eql(name, "contains")) return .{ .string = if (d.attr_owner != null) "metaData" else "data" };
        if (eql(name, "contentType")) return .{ .string = if (d.el) |el| el.attrLocal("contentType") orelse "" else "" };
        if (eql(name, "namespaceURI")) return .{ .string = if (d.el) |el| el.ns else "" };
        if (eql(name, "id") or eql(name, "ns")) return .{ .string = "" };
        if (eql(name, "isContainer")) return .{ .boolean = isGroup(d) };
        if (eql(name, "index") or eql(name, "classIndex") or eql(name, "all") or eql(name, "classAll")) {
            const class = eql(name, "classIndex") or eql(name, "classAll");
            const sibs = try r.dataSiblings(d, class);
            if (eql(name, "all") or eql(name, "classAll")) {
                const out = try r.tmp.alloc(Ref, sibs.len);
                for (sibs, out) |x, *o| o.* = dataRef(x);
                return .{ .list = out };
            }
            for (sibs, 0..) |x, k| if (x == d) return .{ .number = @floatFromInt(k) };
            return .{ .number = 0 };
        }
        for (data_methods) |m| if (eql(name, m)) return .{ .method = .{ .obj = dataRef(d), .name = m } };
        try r.budget.step(d.children.items.len);
        for (d.children.items) |c| if (eql(c.name, name)) return .{ .ref = dataRef(c) };
        return null;
    }

    /// `d` and the children of its parent with its name (or of its class).
    fn dataSiblings(r: *Runner, d: *xfa.DNode, class: bool) sandbox.Error![]const *xfa.DNode {
        const p = d.parent orelse return r.tmp.dupe(*xfa.DNode, &.{d});
        try r.budget.step(p.children.items.len);
        var out: std.ArrayList(*xfa.DNode) = .empty;
        const group = isGroup(d);
        for (p.children.items) |c| {
            const same = if (class) isGroup(c) == group and (c.attr_owner == null) == (d.attr_owner == null) else eql(c.name, d.name);
            if (same) try out.append(r.tmp, c);
        }
        return out.items;
    }

    fn getDataList(r: *Runner, d: *xfa.DNode, name: []const u8) sandbox.Error!?HValue {
        try r.budget.step(1);
        if (eql(name, "length")) return .{ .number = @floatFromInt(d.children.items.len) };
        if (eql(name, "className")) return .{ .string = "nodeList" };
        for ([_][]const u8{ "item", "namedItem", "append", "insert", "remove" }) |m| {
            if (eql(name, m)) return .{ .method = .{ .obj = .{ .ptr = d, .kind = ref_datalist }, .name = m } };
        }
        // nodes[2]
        const k = std.fmt.parseInt(usize, name, 10) catch return null;
        return if (k < d.children.items.len) .{ .ref = dataRef(d.children.items[k]) } else null;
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
                const ev = &r.ev;
                if (eql(name, "name")) return .{ .string = r.event.name() };
                if (eql(name, "target")) return .{ .ref = formRef(ev.target orelse r.this) };
                if (eql(name, "change")) return .{ .string = ev.change };
                if (eql(name, "prevText")) return .{ .string = ev.prev_text };
                if (eql(name, "fullText")) return .{ .string = if (r.event == .change) try r.newText(r.tmp) else ev.full_text };
                if (eql(name, "newText")) return .{ .string = if (r.event == .change) try r.newText(r.tmp) else ev.full_text };
                if (eql(name, "selStart")) return .{ .number = ev.sel_start };
                if (eql(name, "selEnd")) return .{ .number = ev.sel_end };
                if (eql(name, "commitKey")) return .{ .number = ev.commit_key };
                if (eql(name, "cancelAction")) return .{ .boolean = ev.cancel };
                for ([_][]const u8{ "newContentType", "prevContentType", "soapFaultCode", "soapFaultString" }) |s| {
                    if (eql(name, s)) return .{ .string = "" };
                }
                for ([_][]const u8{ "keyDown", "modifier", "shift", "reenter" }) |s| if (eql(name, s)) return .{ .boolean = false };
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
                if (eql(name, "className")) return .{ .string = "dataModel" };
                if (eql(name, "name")) return .{ .string = "datasets" };
                if (eql(name, "parent")) return .{ .ref = r.pseudoRef(.xfa) };
                if (eql(name, "nodes")) return .{ .list = try r.tmp.dupe(Ref, &.{dataRef(r.f.data)}) };
                for ([_][]const u8{ "createNode", "loadXML", "saveXML", "resolveNode", "resolveNodes", "isPropertySpecified", "normalizeNamespaces" }) |m| {
                    if (eql(name, m)) return .{ .method = .{ .obj = self, .name = m } };
                }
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
                r.state_dirty = true;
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
            if (eql(name, "selectedIndex") and n.t.kind == .field and n.t.ui == .choice) {
                const x = argNumber(&.{v}, 0) orelse return r.fail("selectedIndex takes a number");
                if (x < 0) {
                    try r.setText(n, "");
                    return true;
                }
                const i = r.itemIndex(n, x) orelse return r.fail("no such list item");
                try r.setText(n, saveItem(n, i));
                return true;
            }
            if (eql(name, "toolTip")) {
                try r.setAttr(n, "assist.toolTip.value", v);
                return true;
            }
            for (prop_scalars) |p| if (eql(name, p)) {
                try r.setAttr(n, name, v);
                return true;
            };
            return false;
        }
        if (asData(obj)) |d| {
            if (eql(name, "name")) {
                const nm = try argText(a, &.{v}, 0);
                if (r.saved) return true;
                r.f.renameData(d, nm) catch |e| return r.dataError(e, "the data node cannot have that name");
                return true;
            }
            // Null clears the value; a value makes it non-null.
            if (eql(name, "isNull")) {
                if (argBool(&.{v}, 0, false)) try r.writeData(d, "");
                return true;
            }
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
        switch (obj.kind) {
            ref_manager => {
                if (!eql(name, "count")) return false;
                const x = argNumber(&.{v}, 0) orelse return r.fail("count takes a number");
                try r.setInstances(asManager(obj), x);
                return true;
            },
            ref_occur => {
                const m = asManager(obj);
                const x = argNumber(&.{v}, 0) orelse return r.fail("occur values are numbers");
                if (!(x >= -1 and x <= 1e6)) return r.fail("not an occurrence count");
                if (eql(name, "max")) {
                    m.max = if (x < 0) null else @intFromFloat(x);
                } else if (x < 0) {
                    return r.fail("not an occurrence count");
                } else if (eql(name, "min")) {
                    m.min = @intFromFloat(x);
                } else if (eql(name, "initial")) {
                    m.initial = @intFromFloat(x);
                } else return false;
                return true;
            },
            ref_prop => {
                const p: *Prop = @ptrCast(@alignCast(obj.ptr));
                if (propObject(p.path, name)) return r.fail("not a property that takes a value");
                const path = try std.mem.concat(r.tmp, u8, &.{ p.path, ".", name });
                if (path.len > 512) return r.fail("property path too long");
                try r.setAttr(p.owner, path, v);
                return true;
            },
            else => {},
        }
        if (r.asPseudo(obj)) |p| if (p == .event) {
            if (eql(name, "change")) {
                const s = try argText(a, &.{v}, 0);
                try r.account(s.len);
                r.ev.change = try r.a.dupe(u8, s);
            } else if (eql(name, "selStart") or eql(name, "selEnd")) {
                const x = argNumber(&.{v}, 0) orelse 0;
                if (eql(name, "selStart")) r.ev.sel_start = x else r.ev.sel_end = x;
            } else if (eql(name, "cancelAction")) {
                r.ev.cancel = switch (v) {
                    .boolean => |b| b,
                    .number => |x| x != 0,
                    else => false,
                };
            }
            return true;
        };
        return false;
    }

    /// Write a data value: the value of the field bound to it, if any
    /// (it goes into the data with the others), else the data itself.
    fn writeData(r: *Runner, d: *xfa.DNode, text: []const u8) sandbox.Error!void {
        if (r.bound.get(d)) |n| return r.setText(n, text);
        // After the save, changes to the data are not kept.
        if (r.saved) return;
        try r.account(text.len + 64);
        r.f.setValue(d, .{ .one = try r.a.dupe(u8, text) }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => r.fail("the data could not be changed"),
        };
    }

    /// The text of a data value, as the field bound to it has it now.
    fn dataValue(r: *Runner, d: *xfa.DNode) sandbox.Error![]const u8 {
        if (r.bound.get(d)) |n| return r.load(n);
        return dataText(r.tmp, d);
    }

    fn value(r: *Runner, obj: Ref) sandbox.Error!?HValue {
        if (asForm(obj)) |n| return if (n.holdsValue()) try r.typed(n) else .null;
        if (asData(obj)) |d| {
            const t = try r.dataValue(d);
            return if (t.len == 0) .null else .{ .string = t };
        }
        if (obj.kind == ref_prop) {
            const p: *Prop = @ptrCast(@alignCast(obj.ptr));
            return .{ .string = try r.attr(p.owner, p.path) };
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

    /// A number argument (also given as text or a boolean); null when
    /// missing or not a number.
    fn argNumber(args: []const HValue, i: usize) ?f64 {
        if (i >= args.len) return null;
        const x: f64 = switch (args[i]) {
            .number => |x| x,
            .boolean => |b| if (b) 1 else 0,
            .string => |s| number(s) orelse return null,
            else => return null,
        };
        return if (std.math.isFinite(x)) x else null;
    }

    fn argBool(args: []const HValue, i: usize, default: bool) bool {
        if (i >= args.len) return default;
        return switch (args[i]) {
            .boolean => |b| b,
            .number => |x| x != 0 and !std.math.isNan(x),
            .string => |s| !(s.len == 0 or eql(s, "0") or eql(s, "false")),
            .undefined, .null => default,
            else => true,
        };
    }

    /// An index into a list of `len` things, from a number.
    fn indexIn(x: f64, len: usize) ?usize {
        if (!(x >= 0 and x < @as(f64, @floatFromInt(len)))) return null;
        return @intFromFloat(@floor(x));
    }

    fn itemIndex(r: *Runner, n: *const FNode, x: f64) ?usize {
        _ = r;
        return indexIn(x, displayItems(n).len);
    }

    fn call(r: *Runner, a: Allocator, obj: Ref, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
        try r.budget.step(1);
        if (asData(obj)) |d| return r.callData(a, d, name, args);
        if (obj.kind == ref_datalist) return r.callDataList(a, @ptrCast(@alignCast(obj.ptr)), name, args);
        if (r.asPseudo(obj) == .datasets) return r.callDatasets(a, name, args);
        if (eql(name, "resolveNode") or eql(name, "resolveNodes")) {
            const base: *FNode = if (asForm(obj)) |n| n else if (r.asPseudo(obj)) |p| (if (p == .form) r.root else r.this) else r.this;
            const som = try argText(a, args, 0);
            const refs = try r.resolveSom(base, som);
            if (eql(name, "resolveNodes")) return .{ .list = refs };
            return if (refs.len > 0) .{ .ref = refs[0] } else .null;
        }
        if (asForm(obj)) |n| return r.callForm(a, n, name, args);
        switch (obj.kind) {
            ref_manager => return r.callManager(asManager(obj), name, args),
            ref_prop => {
                const p: *Prop = @ptrCast(@alignCast(obj.ptr));
                if (eql(name, "getElement")) {
                    const el = try argText(a, args, 0);
                    if (el.len == 0 or el.len > 64) return .null;
                    const k = argNumber(args, 1) orelse 0;
                    const path = try std.fmt.allocPrint(r.tmp, "{s}.{s}[{d}]", .{ p.path, el, @as(u32, @intFromFloat(@min(@max(k, 0), 1000))) });
                    return .{ .ref = try r.propRef(p.owner, path) };
                }
                return .{ .boolean = false };
            },
            else => {},
        }
        if (r.asPseudo(obj)) |p| switch (p) {
            .host => return r.callHost(a, name, args),
            .layout => {
                if (eql(name, "pageCount") or eql(name, "absPageCount") or eql(name, "sheetCount") or eql(name, "absPageCountInBatch") or eql(name, "sheetCountInBatch")) return .{ .number = 1 };
                if (eql(name, "page") or eql(name, "sheet") or eql(name, "pageSpan")) return .{ .number = 1 };
                if (eql(name, "pageContent")) return .{ .list = &.{} };
                if (eql(name, "relayout")) return .undefined;
                return .{ .number = 0 };
            },
            .form => {
                if (eql(name, "recalculate") or eql(name, "execCalculate")) {
                    r.dirty = true;
                    try r.calculate();
                    return .{ .boolean = true };
                }
                if (eql(name, "execValidate")) return .{ .boolean = try r.validateTree(r.root) };
                if (eql(name, "execInitialize")) {
                    try r.initializeTree(r.root);
                    return .{ .boolean = true };
                }
                if (eql(name, "remerge")) {
                    try r.remerge();
                    return .undefined;
                }
                return .{ .boolean = true };
            },
            else => return null,
        };
        return null;
    }

    /// A failure of a change to the data DOM, as a script error.
    fn dataError(r: *Runner, e: xfa.Error, what: []const u8) sandbox.Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooComplex => error.StepLimit,
            else => r.fail(what),
        };
    }

    fn argData(args: []const HValue, i: usize) ?*xfa.DNode {
        if (i >= args.len) return null;
        return switch (args[i]) {
            .ref => |x| asData(x),
            else => null,
        };
    }

    fn callData(r: *Runner, a: Allocator, d: *xfa.DNode, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
        if (eql(name, "resolveNode") or eql(name, "resolveNodes")) {
            const refs = try r.resolveSomAt(dataRef(d), try argText(a, args, 0));
            if (eql(name, "resolveNodes")) return .{ .list = refs };
            return if (refs.len > 0) .{ .ref = refs[0] } else .null;
        }
        if (eql(name, "loadXML")) {
            const text = try argText(a, args, 0);
            try r.account(text.len + 256);
            if (r.saved) return .undefined;
            _ = r.f.loadXml(d, text, argBool(args, 1, load_ignore_root), argBool(args, 2, false)) catch |e| return r.dataError(e, "loadXML: the text is not XML, or this node cannot take it");
            return .undefined;
        }
        if (eql(name, "saveXML")) {
            const pretty = eql(try argText(a, args, 0), "pretty");
            const out = r.f.saveXml(r.tmp, d, pretty) catch |e| return r.dataError(e, "saveXML failed");
            try r.account(out.len);
            return .{ .string = out };
        }
        if (eql(name, "clone")) {
            if (d.is_data or d.attr_owner != null) return r.fail("this data node cannot be cloned");
            const c = r.f.cloneData(d, argBool(args, 0, true)) catch |e| return r.dataError(e, "the data node could not be cloned");
            return .{ .ref = dataRef(c) };
        }
        if (eql(name, "getAttribute")) {
            const el = d.el orelse return .{ .string = "" };
            return .{ .string = el.attr(try argText(a, args, 0)) orelse "" };
        }
        if (eql(name, "setAttribute")) {
            // setAttribute(value, name)
            const v = try argText(a, args, 0);
            try r.account(v.len + 64);
            if (r.saved) return .undefined;
            r.f.setDataAttr(d, try argText(a, args, 1), v) catch |e| return r.dataError(e, "setAttribute: invalid attribute name");
            return .undefined;
        }
        if (eql(name, "isPropertySpecified")) return .{ .boolean = false };
        if (eql(name, "applyXSL")) return r.fail("applyXSL is not supported: pdftools runs no XSL transforms");
        return null;
    }

    fn callDataList(r: *Runner, a: Allocator, d: *xfa.DNode, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
        try r.budget.step(d.children.items.len + 1);
        if (eql(name, "item")) {
            const x = argNumber(args, 0) orelse return .null;
            const k = indexIn(x, d.children.items.len) orelse return .null;
            return .{ .ref = dataRef(d.children.items[k]) };
        }
        if (eql(name, "namedItem")) {
            const n = try argText(a, args, 0);
            for (d.children.items) |c| if (eql(c.name, n)) return .{ .ref = dataRef(c) };
            return .null;
        }
        if (eql(name, "append") or eql(name, "insert")) {
            const c = argData(args, 0) orelse return r.fail("the node to add must be a data node (xfa.datasets.createNode)");
            const before: ?*xfa.DNode = if (eql(name, "insert")) (argData(args, 1) orelse return r.fail("insert: the second argument must be a child of this node")) else null;
            if (r.saved) return .undefined;
            r.f.moveData(c, d, before) catch |e| return r.dataError(e, "the data node cannot go there");
            return .undefined;
        }
        if (eql(name, "remove")) {
            const c = argData(args, 0) orelse return r.fail("remove: the argument must be a data node");
            if (c.parent != d) return r.fail("remove: the node is not a child of this node");
            if (r.saved) return .undefined;
            r.f.detachData(c) catch |e| return r.dataError(e, "the data node cannot be removed");
            return .undefined;
        }
        return null;
    }

    fn callDatasets(r: *Runner, a: Allocator, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
        if (eql(name, "createNode")) {
            const class = try argText(a, args, 0);
            const group = eql(class, "dataGroup");
            if (!group and !eql(class, "dataValue")) return r.fail("createNode: the data DOM has dataGroup and dataValue nodes");
            var nm = try argText(a, args, 1);
            if (nm.len == 0) nm = class;
            try r.account(nm.len + 128);
            const d = r.f.createData(group, nm, try argText(a, args, 2)) catch |e| return r.dataError(e, "createNode: invalid node name");
            return .{ .ref = dataRef(d) };
        }
        if (eql(name, "resolveNode") or eql(name, "resolveNodes")) {
            const refs = try r.resolveSomAt(r.pseudoRef(.datasets), try argText(a, args, 0));
            if (eql(name, "resolveNodes")) return .{ .list = refs };
            return if (refs.len > 0) .{ .ref = refs[0] } else .null;
        }
        if (eql(name, "loadXML")) {
            // Into the data: an <xfa:data> root gives its children.
            const text = try argText(a, args, 0);
            try r.account(text.len + 256);
            if (r.saved) return .undefined;
            const doc = xml.parse(r.tmp, text) catch return r.fail("loadXML: the text is not XML");
            const root = doc.root() orelse return r.fail("loadXML: the text is not XML");
            const ignore = argBool(args, 1, load_ignore_root) or eql(root.localName(), "data") or eql(root.localName(), "datasets");
            _ = r.f.loadXml(r.f.data, text, ignore, argBool(args, 2, false)) catch |e| return r.dataError(e, "loadXML: the text is not XML");
            return .undefined;
        }
        if (eql(name, "saveXML")) {
            const pretty = eql(try argText(a, args, 0), "pretty");
            const out = r.f.saveXml(r.tmp, r.f.data, pretty) catch |e| return r.dataError(e, "saveXML failed");
            try r.account(out.len);
            return .{ .string = out };
        }
        if (eql(name, "isPropertySpecified")) return .{ .boolean = false };
        if (eql(name, "normalizeNamespaces")) return .undefined;
        return null;
    }

    fn callForm(r: *Runner, a: Allocator, n: *FNode, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
        const choice = n.t.kind == .field and n.t.ui == .choice;
        if (eql(name, "boundItem")) {
            const display = try argText(a, args, 0);
            for (displayItems(n), 0..) |item, i| if (eql(item, display)) return .{ .string = saveItem(n, i) };
            return .{ .string = display };
        }
        if (eql(name, "getDisplayItem") or eql(name, "getSaveItem")) {
            const i = indexIn(argNumber(args, 0) orelse return .null, displayItems(n).len) orelse return .null;
            return .{ .string = if (eql(name, "getSaveItem")) saveItem(n, i) else displayItems(n)[i] };
        }
        if (eql(name, "getItemState")) {
            const i = indexIn(argNumber(args, 0) orelse return .{ .boolean = false }, displayItems(n).len) orelse return .{ .boolean = false };
            return .{ .boolean = try r.itemSelected(n, i) };
        }
        if (eql(name, "setItemState")) {
            if (!choice) return r.fail("setItemState is a method of choice lists");
            const i = indexIn(argNumber(args, 0) orelse return r.fail("setItemState takes an item index"), displayItems(n).len) orelse return r.fail("no such list item");
            try r.setItemState(n, i, argBool(args, 1, true));
            return .undefined;
        }
        if (eql(name, "addItem")) {
            if (!choice) return r.fail("addItem is a method of choice lists");
            const display = try argText(a, args, 0);
            const save: ?[]const u8 = if (args.len > 1 and args[1] != .undefined and args[1] != .null) try argText(a, args, 1) else null;
            try r.addItem(n, display, save);
            return .undefined;
        }
        if (eql(name, "clearItems")) {
            if (!choice) return r.fail("clearItems is a method of choice lists");
            const it = try r.itemsOf(n);
            it.display.clearRetainingCapacity();
            it.save.clearRetainingCapacity();
            return .undefined;
        }
        if (eql(name, "deleteItem")) {
            if (!choice) return r.fail("deleteItem is a method of choice lists");
            const i = indexIn(argNumber(args, 0) orelse return .{ .boolean = false }, displayItems(n).len) orelse return .{ .boolean = false };
            const it = try r.itemsOf(n);
            _ = it.display.orderedRemove(i);
            if (i < it.save.items.len) _ = it.save.orderedRemove(i);
            return .{ .boolean = true };
        }
        if (eql(name, "setItems")) {
            if (!choice) return r.fail("setItems is a method of choice lists");
            const text = try argText(a, args, 0);
            const per: usize = if (argNumber(args, 1)) |x| (if (x >= 2) 2 else 1) else 1;
            const it = try r.itemsOf(n);
            it.display.clearRetainingCapacity();
            it.save.clearRetainingCapacity();
            var parts = std.mem.splitScalar(u8, text, ',');
            while (parts.next()) |d| {
                const save = if (per == 2) parts.next() else null;
                try r.addItem(n, d, save);
            }
            return .{ .boolean = true };
        }
        if (eql(name, "isPropertySpecified")) return .{ .boolean = false };
        if (eql(name, "getElement")) {
            const el = try argText(a, args, 0);
            if (el.len == 0 or el.len > 64) return .null;
            // With the property's object, in the run's memory.
            return .{ .ref = try r.propRef(n, try r.tmp.dupe(u8, el)) };
        }
        if (eql(name, "clearErrorList")) return .undefined;
        if (eql(name, "execCalculate")) {
            try r.calculateTree(n);
            return .{ .boolean = true };
        }
        if (eql(name, "execValidate")) return .{ .boolean = try r.validateTree(n) };
        if (eql(name, "execInitialize")) {
            try r.initializeTree(n);
            return .{ .boolean = true };
        }
        if (eql(name, "execEvent")) {
            const which = try argText(a, args, 0);
            if (eql(which, "calculate")) {
                try r.calculateTree(n);
            } else if (eql(which, "validate")) {
                _ = try r.validateTree(n);
            } else {
                const act = Activity.of(which, "$") orelse Activity.of(which, "$host") orelse
                    (if (eql(which, "ready")) Activity.form_ready else return r.fail("unknown event"));
                try r.fire(n, act);
            }
            return .undefined;
        }
        return null;
    }

    fn callHost(r: *Runner, a: Allocator, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
        if (eql(name, "messageBox")) {
            const msg = try argText(a, args, 0);
            try r.note(.info, "{s} ({s}): message: {s}", .{ r.this.som, r.event.text(), msg });
            // No one to answer: OK, or Yes to a question.
            const buttons = argNumber(args, 3) orelse 0;
            return .{ .number = if (buttons == 2 or buttons == 3) 4 else 1 };
        }
        if (eql(name, "response")) {
            const q = try argText(a, args, 0);
            try r.note(.info, "{s} ({s}): question: {s}", .{ r.this.som, r.event.text(), q });
            if (args.len > 2 and args[2] != .undefined and args[2] != .null) return .{ .string = try argText(a, args, 2) };
            return .null;
        }
        if (eql(name, "getFocus")) return .null;
        if (eql(name, "resetData")) {
            try r.resetData(a, args);
            return .undefined;
        }
        if (eql(name, "print")) {
            // The viewer prints once the scripts have run (the editor
            // offers to; there is nothing to print to on the command line).
            try r.request(.{ .kind = .print });
            try r.note(.info, "{s} ({s}): the form asks to be printed", .{ r.this.som, r.event.text() });
            return .undefined;
        }
        if (eql(name, "gotoURL")) {
            try r.note(.info, "{s} ({s}): opening {s} was not done: pdftools does not open links from forms", .{ r.this.som, r.event.text(), try argText(a, args, 0) });
            return .undefined;
        }
        if (eql(name, "importData") or eql(name, "exportData")) {
            // Done by the viewer once the scripts have run, with the same
            // XML as pdftools xfa import and export.
            const import = eql(name, "importData");
            const file = if (args.len > 0 and args[0] != .undefined and args[0] != .null) try argText(a, args, 0) else "";
            const xdp = if (import or args.len < 2) true else switch (args[1]) {
                .boolean => |b| b,
                .number => |x| x != 0,
                .string => |t| !(eql(t, "0") or eql(t, "false")),
                else => true,
            };
            try r.request(.{ .kind = if (import) .import_data else .export_data, .file = file, .xdp = xdp });
            try r.note(.info, "{s} ({s}): the form asks to {s} its data (the editor asks for the file; pdftools fill takes it with --{s}-data FILE)", .{ r.this.som, r.event.text(), if (import) "import" else "export", if (import) "import" else "export" });
            return if (import) .undefined else .{ .boolean = true };
        }
        return .undefined;
    }

    /// xfa.host.resetData: the fields named (a comma-separated list of SOM
    /// expressions), or all of them, get their default values back.
    fn resetData(r: *Runner, a: Allocator, args: []const HValue) sandbox.Error!void {
        const list = std.mem.trim(u8, try argText(a, args, 0), " \t\r\n");
        var roots: std.ArrayList(*FNode) = .empty;
        if (list.len == 0) {
            try roots.append(r.tmp, r.root);
        } else {
            var it = std.mem.splitScalar(u8, list, ',');
            while (it.next()) |som| for (try r.resolveSom(r.root, som)) |ref| if (asForm(ref)) |n| try roots.append(r.tmp, n);
        }
        for (roots.items) |top| {
            var stack: std.ArrayList(*FNode) = .empty;
            try stack.append(r.tmp, top);
            while (stack.pop()) |n| {
                try r.budget.step(1);
                if (n.holdsValue() and !n.isMember()) {
                    try r.setText(n, n.t.default orelse "");
                    n.user = null;
                }
                try stack.appendSlice(r.tmp, n.children.items);
            }
        }
    }

    /// execCalculate: the calculations of `top` and below, once.
    fn calculateTree(r: *Runner, top: *FNode) sandbox.Error!void {
        var stack: std.ArrayList(*FNode) = .empty;
        try stack.append(r.tmp, top);
        while (stack.pop()) |n| {
            try r.budget.step(1);
            var i = n.children.items.len;
            while (i > 0) {
                i -= 1;
                try stack.append(r.tmp, n.children.items[i]);
            }
            const p = props(n) orelse continue;
            const calc: *const Script = if (p.calculate) |*c| c else continue;
            // A calculation asking for itself.
            if (n == r.this and r.event == .calculate) continue;
            if (p.override == .disabled) continue;
            _ = try r.exec(n, calc, .calculate);
        }
    }

    /// execValidate: whether `top` and what is below pass their
    /// validations.
    fn validateTree(r: *Runner, top: *FNode) sandbox.Error!bool {
        var ok = true;
        var stack: std.ArrayList(*FNode) = .empty;
        try stack.append(r.tmp, top);
        while (stack.pop()) |n| {
            try r.budget.step(1);
            var i = n.children.items.len;
            while (i > 0) {
                i -= 1;
                try stack.append(r.tmp, n.children.items[i]);
            }
            if (n == r.this and r.event == .validate) continue;
            if (try r.validateNode(n)) |msg| {
                n.error_text = msg;
                ok = false;
            }
        }
        return ok;
    }

    /// execInitialize: the initialize events of `top` and below.
    fn initializeTree(r: *Runner, top: *FNode) sandbox.Error!void {
        var stack: std.ArrayList(*FNode) = .empty;
        try stack.append(r.tmp, top);
        while (stack.pop()) |n| {
            try r.budget.step(1);
            var i = n.children.items.len;
            while (i > 0) {
                i -= 1;
                try stack.append(r.tmp, n.children.items[i]);
            }
            if (n == r.this and r.event == .initialize) continue;
            try r.fire(n, .initialize);
        }
    }

    // Instance managers

    fn callManager(r: *Runner, m: *Manager, name: []const u8, args: []const HValue) sandbox.Error!?HValue {
        if (eql(name, "addInstance")) return .{ .ref = formRef(try r.addInstance(m, argBool(args, 0, false), null)) };
        if (eql(name, "insertInstance")) {
            const x = argNumber(args, 0) orelse return r.fail("insertInstance takes an index");
            const i = indexIn(x, (try r.instanceCount(m)) + 1) orelse return r.managerError(m, "there is no place {d} to insert an instance", .{x});
            return .{ .ref = formRef(try r.addInstance(m, argBool(args, 1, false), i)) };
        }
        if (eql(name, "removeInstance")) {
            try r.removeInstance(m, argNumber(args, 0) orelse return r.fail("removeInstance takes an index"));
            return .undefined;
        }
        if (eql(name, "setInstances")) {
            try r.setInstances(m, argNumber(args, 0) orelse return r.fail("setInstances takes a number"));
            return .undefined;
        }
        if (eql(name, "moveInstance")) {
            const from = argNumber(args, 0) orelse return r.fail("moveInstance takes two indexes");
            const to = argNumber(args, 1) orelse return r.fail("moveInstance takes two indexes");
            try r.moveInstance(m, from, to);
            return .undefined;
        }
        return null;
    }

    fn managerError(r: *Runner, m: *const Manager, comptime fmt: []const u8, args: anytype) sandbox.Error {
        r.d.message = std.fmt.allocPrint(r.tmp, "_{s}: " ++ fmt, .{m.t.name orelse ""} ++ args) catch "the instance manager refused";
        return error.ScriptError;
    }

    /// Instances may change: in an XFA-only form, before it is saved.
    fn mutable(r: *Runner, m: *const Manager) sandbox.Error!void {
        if (!r.f.dynamic) return r.managerError(m, "subform instances cannot be added, removed or moved in a static form (its AcroForm fields are fixed)", .{});
        if (r.saved) return r.managerError(m, "subform instances cannot change once the form is saved", .{});
    }

    /// Add an instance (at `at`, else after the last one).
    fn addInstance(r: *Runner, m: *Manager, merge: bool, at: ?usize) sandbox.Error!*FNode {
        try r.mutable(m);
        const count = try r.instanceCount(m);
        if (m.max) |mx| if (count >= mx) return r.managerError(m, "there may be no more than {d} instance(s) (occur max)", .{mx});
        const k = @min(at orelse count, count);
        const scope = m.parent.scope orelse r.f.data;
        try r.budget.step(1 + m.t.children.items.len);
        const node = r.f.newInstance(m.parent, m.t, scope, count, merge) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => r.managerError(m, "the form would grow too large", .{}),
        };
        const pos = if (count == 0)
            r.templatePosition(m)
        else if (k < count)
            r.instanceAt(m, k).?
        else
            r.instanceAt(m, count - 1).? + 1;
        node.parent = m.parent;
        try m.parent.children.insert(r.a, pos, node);
        r.added += 1;
        if (k < count) try r.orderData(try r.instances(m));
        try r.reshaped(m, node);
        try r.bindTree(node);
        try r.pending.append(r.a, .{ .node = node, .what = .initialize });
        return node;
    }

    /// How many instances a manager has.
    fn instanceCount(r: *Runner, m: *const Manager) sandbox.Error!usize {
        try r.budget.step(m.parent.children.items.len);
        var n: usize = 0;
        for (m.parent.children.items) |c| n += @intFromBool(c.t == m.t);
        return n;
    }

    /// Where instance `k` is among its parent's children.
    fn instanceAt(r: *Runner, m: *const Manager, k: usize) ?usize {
        _ = r;
        var n: usize = 0;
        for (m.parent.children.items, 0..) |c, pos| if (c.t == m.t) {
            if (n == k) return pos;
            n += 1;
        };
        return null;
    }

    fn removeInstance(r: *Runner, m: *Manager, x: f64) sandbox.Error!void {
        try r.mutable(m);
        const count = try r.instanceCount(m);
        const i = indexIn(x, count) orelse return r.managerError(m, "there is no instance {d}", .{x});
        if (count <= m.min) return r.managerError(m, "there must be at least {d} instance(s) (occur min)", .{m.min});
        const node = m.parent.children.orderedRemove(r.instanceAt(m, i).?);
        try r.detach(node);
        if (node.data) |d| if (d != m.parent.scope and (m.t.match == .once or m.t.match == .data_ref)) {
            r.f.removeData(d) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => r.managerError(m, "the data could not be changed", .{}),
            };
        };
        r.removed += 1;
        try r.reshaped(m, null);
    }

    fn setInstances(r: *Runner, m: *Manager, x: f64) sandbox.Error!void {
        try r.mutable(m);
        if (!(x >= 0 and x <= xfa.max_added)) return r.managerError(m, "cannot have {d} instance(s)", .{x});
        const n: usize = @intFromFloat(@floor(x));
        if (n < m.min) return r.managerError(m, "there must be at least {d} instance(s) (occur min)", .{m.min});
        if (m.max) |mx| if (n > mx) return r.managerError(m, "there may be no more than {d} instance(s) (occur max)", .{mx});
        var count = try r.instanceCount(m);
        while (count < n) : (count += 1) _ = try r.addInstance(m, true, null);
        while (count > n) : (count -= 1) try r.removeInstance(m, @floatFromInt(count - 1));
    }

    fn moveInstance(r: *Runner, m: *Manager, from_x: f64, to_x: f64) sandbox.Error!void {
        try r.mutable(m);
        const list = try r.instances(m);
        const from = indexIn(from_x, list.len) orelse return r.managerError(m, "there is no instance {d}", .{from_x});
        const to = indexIn(to_x, list.len) orelse return r.managerError(m, "there is no instance {d}", .{to_x});
        if (from == to) return;
        var now: std.ArrayList(*FNode) = .empty;
        try now.appendSlice(r.tmp, list);
        const node = now.orderedRemove(from);
        try now.insert(r.tmp, to, node);
        // The instances are next to one another among the children.
        const base = indexOfNode(m.parent.children.items, list[0]).?;
        for (now.items, 0..) |x, j| m.parent.children.items[base + j] = x;
        try r.orderData(now.items);
        try r.reshaped(m, null);
    }

    /// Where the first instance of a manager without instances goes among
    /// its parent's children: before those of later template children.
    fn templatePosition(r: *Runner, m: *const Manager) usize {
        _ = r;
        const kids = m.parent.t.children.items;
        var ti: usize = kids.len;
        for (kids, 0..) |c, i| if (c == m.t) {
            ti = i;
            break;
        };
        for (m.parent.children.items, 0..) |c, pos| {
            var ci: usize = kids.len;
            for (kids, 0..) |k, i| if (k == c.t) {
                ci = i;
                break;
            };
            if (ci > ti) return pos;
        }
        return m.parent.children.items.len;
    }

    /// Put the data groups of instances in their order.
    fn orderData(r: *Runner, list: []const *FNode) sandbox.Error!void {
        var groups: std.ArrayList(*xfa.DNode) = .empty;
        for (list) |x| {
            const d = x.data orelse return;
            try groups.append(r.tmp, d);
        }
        r.f.orderGroups(groups.items) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => r.fail("the data could not be changed"),
        };
    }

    /// After instances of `m` were added, removed or moved: their indexes
    /// and SOM paths, the name indexes and document order, the data
    /// groups to keep; indexChange for the instances whose index changed
    /// and for a new one.
    fn reshaped(r: *Runner, m: *Manager, added: ?*FNode) sandbox.Error!void {
        try r.budget.step(m.parent.children.items.len);
        var count: usize = 0;
        var idx: usize = 0;
        for (m.parent.children.items) |c| {
            if (c.t.kind != m.t.kind or !eqlOpt(c.t.name, m.t.name)) continue;
            defer idx += 1;
            if (c.t != m.t) continue;
            count += 1;
            if (c.index == idx and c != added) continue;
            c.index = idx;
            try r.renumber(c);
            try r.pending.append(r.a, .{ .node = c, .what = .index_change });
        }
        var it = r.names.valueIterator();
        while (it.next()) |index| index.* = .empty;
        r.names.clearRetainingCapacity();
        r.order_dirty = true;
        r.dirty = true;
        r.changed = true;
        // The data keeps the instances past the minimum (the form is no
        // longer merged as one without data).
        if (count > m.min) {
            if (!m.persisted) {
                m.persisted = true;
                for (m.parent.children.items) |c| if (c.t == m.t) if (c.data) |d| if (d != m.parent.scope) try r.f.persist.append(r.f.a, d);
            } else if (added) |x| if (x.data) |d| if (d != m.parent.scope) try r.f.persist.append(r.f.a, d);
        }
        if (r.f.record) |rec| _ = r.f.materialize(rec) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => r.fail("the data could not be changed"),
        };
        r.f.changed = true;
    }

    /// The SOM paths of instance `x` (with its new index) and its subtree.
    fn renumber(r: *Runner, x: *FNode) sandbox.Error!void {
        var stack: std.ArrayList(*FNode) = .empty;
        try stack.append(r.tmp, x);
        while (stack.pop()) |n| {
            try r.budget.step(1);
            const seg = n.t.name orelse switch (n.t.kind) {
                .subform => "#subform",
                .subform_set => "#subformSet",
                .area => "#area",
                .page_set => "#pageSet",
                .page_area => "#pageArea",
                .excl_group => "#exclGroup",
                .field => "#field",
            };
            const parent = n.parent orelse continue;
            n.som = try std.fmt.allocPrint(r.a, "{s}.{s}[{d}]", .{ parent.som, seg, n.index });
            try r.account(n.som.len);
            try stack.appendSlice(r.tmp, n.children.items);
        }
    }

    /// Mark a removed subtree, and unbind its data.
    fn detach(r: *Runner, top: *FNode) sandbox.Error!void {
        var stack: std.ArrayList(*FNode) = .empty;
        try stack.append(r.tmp, top);
        while (stack.pop()) |n| {
            try r.budget.step(1);
            n.detached = true;
            if (n.data) |d| if (r.bound.get(d)) |b| if (b == n) {
                _ = r.bound.remove(d);
            };
            try stack.appendSlice(r.tmp, n.children.items);
        }
    }

    /// Bind the data of the fields of a new subtree.
    fn bindTree(r: *Runner, top: *FNode) sandbox.Error!void {
        var stack: std.ArrayList(*FNode) = .empty;
        try stack.append(r.tmp, top);
        while (stack.pop()) |n| {
            try r.budget.step(1);
            if (n.holdsValue() and !n.isMember()) if (n.data) |d| {
                const gop = try r.bound.getOrPut(r.a, d);
                if (!gop.found_existing) gop.value_ptr.* = n;
            };
            try r.addListener(n);
            try stack.appendSlice(r.tmp, n.children.items);
        }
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

fn managerRef(m: *Manager) Ref {
    return .{ .ptr = m, .kind = ref_manager };
}

/// The manager of a manager or occur reference.
fn asManager(r: Ref) *Manager {
    return @ptrCast(@alignCast(r.ptr));
}

fn indexOfNode(items: []const *FNode, n: *const FNode) ?usize {
    for (items, 0..) |x, i| if (x == n) return i;
    return null;
}

fn eqlOpt(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return eql(x.?, y.?);
}

/// The nodes under `root` (taken out ones aside) in document order.
fn documentOrder(a: Allocator, root: *FNode) ![]const *FNode {
    var order: std.ArrayList(*FNode) = .empty;
    var stack: std.ArrayList(*FNode) = .empty;
    try stack.append(a, root);
    while (stack.pop()) |n| {
        if (n.detached) continue;
        try order.append(a, n);
        var i = n.children.items.len;
        while (i > 0) {
            i -= 1;
            try stack.append(a, n.children.items[i]);
        }
    }
    return order.items;
}

/// One UTF-8 sequence at `s[i]`: its length in bytes and in UTF-16
/// units (a stray byte counts as one of each).
fn utf8Step(s: []const u8, i: usize) struct { usize, usize } {
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return .{ 1, 1 };
    if (i + n > s.len) return .{ 1, 1 };
    return .{ n, if (n == 4) 2 else 1 };
}

/// The length of UTF-8 text in UTF-16 units (what selStart and selEnd
/// count).
fn utf16Len(s: []const u8) usize {
    var i: usize = 0;
    var units: usize = 0;
    while (i < s.len) {
        const st = utf8Step(s, i);
        i += st[0];
        units += st[1];
    }
    return units;
}

/// The byte offset of UTF-16 unit `k` of UTF-8 text (inside a surrogate
/// pair, the character's start).
fn utf16Offset(s: []const u8, k: usize) usize {
    var i: usize = 0;
    var units: usize = 0;
    while (i < s.len) {
        const st = utf8Step(s, i);
        if (units + st[1] > k) break;
        units += st[1];
        i += st[0];
    }
    return i;
}

/// A selection index from a script, within 0..len.
fn clampIndex(x: f64, len: usize) usize {
    if (!(x > 0)) return 0;
    if (x >= @as(f64, @floatFromInt(len))) return len;
    return @intFromFloat(@floor(x));
}

/// Longest note, in bytes.
const max_note = 400;

/// Text for a note: valid UTF-8 (other bytes become U+FFFD, as do lone
/// surrogates from JavaScript strings), without control characters, cut
/// at max_note bytes.
fn cleanText(a: Allocator, s: []const u8) ![]const u8 {
    var buf: [max_clean]u8 = undefined;
    return a.dupe(u8, cleanInto(&buf, s));
}

/// cleanText's longest: max_note, a character more, and "...".
const max_clean = max_note + 4 + 3;

fn cleanInto(buf: *[max_clean]u8, s: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (n >= max_note) {
            @memcpy(buf[n..][0..3], "...");
            n += 3;
            break;
        }
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (len == 0 or i + len > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + len])) {
            @memcpy(buf[n..][0..3], "\u{fffd}");
            n += 3;
            i += 1;
            continue;
        }
        if (len == 1 and (s[i] < 0x20 or s[i] == 0x7f)) {
            buf[n] = ' ';
            n += 1;
        } else {
            @memcpy(buf[n..][0..len], s[i..][0..len]);
            n += len;
        }
        i += len;
    }
    return buf[0..n];
}

/// A note's text (cleanText's), formatted no further than a note keeps.
fn noteText(buf: *[max_clean]u8, comptime fmt: []const u8, args: anytype) []const u8 {
    // cleanInto writes a byte at least for each it reads, and stops at
    // max_note: what it reads past that does not change what it gives.
    var raw: [max_note + 8]u8 = undefined;
    var w: std.Io.Writer = .fixed(&raw);
    w.print(fmt, args) catch {};
    return cleanInto(buf, w.buffered());
}

/// A data group: an element with elements in it, or one made for a
/// subform.
fn isGroup(d: *const xfa.DNode) bool {
    if (d.el) |el| return el.hasElementChildren() or d.group;
    return d.group or d.children.items.len > 0;
}

fn dataText(a: Allocator, d: *const xfa.DNode) ![]const u8 {
    if (d.attr_owner) |owner| return owner.attr(d.attr_name) orelse "";
    const el = d.el orelse return "";
    if (xfadd.isNil(el)) return "";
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
    var r: Runner = .{
        .f = f,
        .gpa = gpa,
        .a = a,
        .root = root,
        .order = try documentOrder(a, root),
        .budget = .{ .limits = opts.limits },
        .now = opts.now,
        .this = root,
        .tmp = a,
        .open_only = opts.open_only,
        .opening = opts.opening,
        .app_event = opts.event,
    };
    for (r.order) |n| {
        try r.addListener(n);
        if (n.holdsValue() and !n.isMember()) if (n.data) |d| {
            const gop = try r.bound.getOrPut(a, d);
            if (!gop.found_existing) gop.value_ptr.* = n;
        };
    }
    var res = try r.runAll(opts.click);
    // The new values go into the data (of the form as merged last).
    for (res.changed) |n| if (!n.detached) try writeValue(r.f, a, n);
    if (r.remerges > 0) res.form = r.f;
    return res;
}

/// Write the value of field `n` into its data value.
fn writeValue(f: *xfa.Form, a: Allocator, n: *FNode) !void {
    const d = n.data orelse return;
    const multi = n.t.kind == .field and n.t.ui == .choice and n.t.multi_select and std.mem.indexOfScalar(u8, n.value, '\n') != null;
    if (multi) {
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, n.value, '\n');
        while (it.next()) |p| try parts.append(a, p);
        try f.setValue(d, .{ .many = parts.items });
    } else try f.setValue(d, .{ .one = n.value });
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
        \\ <field name="Eval"><calculate><script>Eval("1+")</script></calculate></field>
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

test "long messages and errors, over and over, make one short note each" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <field name="Msg"><calculate><script contentType="application/x-javascript">
        \\  var s = "x".repeat(1048000); for (var i = 0; i &lt; 60; i++) xfa.host.messageBox(s); "shown"</script></calculate></field>
        \\ <field name="Err"><calculate><script contentType="application/x-javascript">throw "e".repeat(1048000)</script></calculate></field>
        \\ <field name="Get"><calculate><script contentType="application/x-javascript">
        \\  for (var i = 0; i &lt; 10000; i++) this.getElement("font"); "got"</script></calculate></field>
        \\</subform>
    , &.{}, .{});
    defer t.deinit();
    try expectValue(&t, "Msg", "shown");
    try expectValue(&t, "Get", "got");
    var shown: usize = 0;
    for (t.res.notes) |note| {
        try testing.expect(note.text.len <= max_clean);
        if (std.mem.indexOf(u8, note.text, "message: xxxx") != null) shown += 1;
    }
    try testing.expectEqual(@as(usize, 1), shown);
    try testing.expect(t.hasNote("script error in form1[0].Err[0] (calculate, line 1): uncaught exception: eeee"));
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

/// Like fillTest, for a hybrid (static) form: one with AcroForm fields.
fn fillStatic(template: []const u8, entries: []const [2][]const u8, opts: xfa.ScriptOptions) !Filled {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, template);
    errdefer doc.deinit();
    const a = doc.allocator();
    const af = (try doc.getDict(try doc.catalog(), "AcroForm")).?;
    const widget = try doc.add(try Object.newDict(a));
    const fields = try Object.newArray(a, &.{.{ .ref = widget }});
    try af.put(a, "Fields", fields);
    var list: std.ArrayList(xfa.Entry) = .empty;
    for (entries) |e| try list.append(a, .{ .value = .{ .name = e[0], .value = e[1] } });
    const res = try xfa.fill(doc, gpa, list.items, opts);
    const data = try xfa.exportXml(doc, gpa, false);
    return .{ .doc = doc, .res = res, .data = data };
}

test "instance managers add, insert, move and remove instances" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t = try fillTest(
        \\<subform name="form1">
        \\ <subform name="Row"><occur min="1" max="4"/><field name="A"/></subform>
        \\ <field name="N"><calculate><script>_Row.count</script></calculate></field>
        \\ <field name="Idx"><calculate><script contentType="application/x-javascript">
        \\  var s = ""; for (var i = 0; i &lt; _Row.count; i++) s += form1.resolveNode("Row[" + i + "]").index; s</script></calculate></field>
        \\ <field name="Go"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">
        \\  var r = form1._Row.addInstance(false); r.A.rawValue = "b";
        \\  form1.Row.instanceManager.addInstance(false).A.rawValue = "c";
        \\  _Row.insertInstance(0).A.rawValue = "z";
        \\  _Row.moveInstance(0, 3);
        \\  _Row.removeInstance(1);
        \\  _Row.addInstance(); _Row.addInstance();
        \\ </script></event></field>
        \\</subform>
    , &.{.{ "form1.Row.A", "a" }}, .{ .click = "form1.Go" });
    defer t.deinit();
    try testing.expect(t.res.clicked);
    try testing.expectEqualStrings("a,c,z", try t.values(arena.allocator(), "A"));
    try expectValue(&t, "N", "4");
    try expectValue(&t, "Idx", "0123");
    try testing.expect(t.hasNote("_Row: there may be no more than 4 instance(s) (occur max)"));
    try testing.expectEqual(@as(usize, 4), t.res.script_added);
    try testing.expectEqual(@as(usize, 1), t.res.script_removed);
}

test "instance managers: occur, setInstances, minimum and new instances' scripts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t = try fillTest(
        \\<subform name="form1">
        \\ <subform name="Row"><occur min="1" max="-1" initial="2"/>
        \\  <field name="A"><event activity="initialize"><script contentType="application/x-javascript">this.rawValue = "row" + this.parent.index</script></event></field>
        \\  <subform name="Sub"><event activity="indexChange"><script contentType="application/x-javascript">Log.rawValue = (Log.rawValue || "") + this.parent.index + ";"</script></event></subform>
        \\ </subform>
        \\ <field name="Log"/>
        \\ <field name="Go"><event activity="initialize"><script contentType="application/x-javascript">
        \\  _Row.occur.max = 5;
        \\  _Row.setInstances(4);
        \\  _Row.count = 3;
        \\  try { _Row.setInstances(0); } catch (e) { Info.rawValue = "min " + _Row.min + " max " + _Row.occur.max; }
        \\ </script></event></field>
        \\ <field name="Info"/>
        \\</subform>
    , &.{}, .{});
    defer t.deinit();
    try testing.expectEqualStrings("row0,row1,row2", try t.values(arena.allocator(), "A"));
    try expectValue(&t, "Info", "min 1 max 5");
}

test "static forms keep their instances" {
    var t = try fillStatic(
        \\<subform name="form1">
        \\ <subform name="Row"><occur min="1" max="3" initial="2"/><field name="A"/></subform>
        \\ <field name="N"><calculate><script>_Row.count</script></calculate></field>
        \\ <field name="Max"><calculate><script contentType="application/x-javascript">form1.Row.instanceManager.occur.max</script></calculate></field>
        \\ <field name="Add"><event activity="initialize"><script contentType="application/x-javascript">_Row.addInstance()</script></event></field>
        \\</subform>
    , &.{.{ "form1.Row[2].A", "x" }}, .{});
    defer t.deinit();
    try expectValue(&t, "N", "2");
    try expectValue(&t, "Max", "3");
    try testing.expect(t.hasNote("in a static form"));
    try testing.expectEqual(@as(usize, 1), t.res.unknown.len);
    try testing.expectEqual(@as(usize, 0), t.res.added);
}

test "values for more records than instances add instances" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const template =
        \\<subform name="form1">
        \\ <subform name="Item"><occur min="1" max="-1"/><field name="Qty"/>
        \\  <subform name="Part"><occur min="0" max="2" initial="0"/><field name="P"/></subform></subform>
        \\ <field name="Total"><calculate><script>Sum(Item[*].Qty)</script></calculate></field>
        \\</subform>
    ;
    const entries = [_][2][]const u8{
        .{ "form1.Item[0].Qty", "1" },
        .{ "form1.Item[2].Qty", "5" },
        .{ "form1.Item[1].Part[1].P", "p" },
        .{ "form1.Item[1].Part[2].P", "beyond max" },
        .{ "form1.Item[9].Nothing", "no such field" },
    };
    var t = try fillTest(template, &entries, .{});
    defer t.deinit();
    try expectValue(&t, "Total", "6");
    try testing.expectEqualStrings("1,5", try t.values(arena.allocator(), "Qty"));
    try testing.expectEqualStrings("p", try t.values(arena.allocator(), "P"));
    try testing.expectEqual(@as(usize, 4), t.res.added);
    try testing.expectEqual(@as(usize, 2), t.res.unknown.len);
    try testing.expect(t.hasNote("added 4 subform instance(s)"));

    // Without scripts too.
    var u = try fillTest(template, &entries, .{ .scripts = false });
    defer u.deinit();
    try testing.expectEqualStrings("1,5", try u.values(arena.allocator(), "Qty"));
    try testing.expectEqual(@as(usize, 4), u.res.added);
}

test "entering values: enter, change, exit, click and the event object" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <field name="Name">
        \\  <event activity="enter"><script contentType="application/x-javascript">Log.rawValue += "enter;"</script></event>
        \\  <event activity="change"><script contentType="application/x-javascript">
        \\   Log.rawValue += "change:" + xfa.event.prevText + "-" + xfa.event.newText + "/" + xfa.event.selEnd + ";";
        \\   xfa.event.change = xfa.event.change.toUpperCase();</script></event>
        \\  <event activity="exit"><script contentType="application/x-javascript">Log.rawValue += "exit:" + xfa.event.commitKey + ":" + this.rawValue + ";"</script></event>
        \\ </field>
        \\ <field name="Same"><event activity="change"><script contentType="application/x-javascript">Log.rawValue += "same;"</script></event></field>
        \\ <field name="Short"><value><text maxChars="2"/></value>
        \\  <event activity="full"><script contentType="application/x-javascript">Log.rawValue += "full;"</script></event>
        \\  <event activity="change"><script>$event.change = Substr($event.change, 1, 2)</script></event></field>
        \\ <field name="Agree"><ui><checkButton/></ui><items><integer>1</integer><integer>0</integer></items>
        \\  <event activity="click"><script contentType="application/x-javascript">Log.rawValue += "click:" + this.rawValue + ";"</script></event></field>
        \\ <exclGroup name="G">
        \\  <field name="Yes"><ui><checkButton shape="round"/></ui><items><text>y</text></items>
        \\   <event activity="click"><script contentType="application/x-javascript">Log.rawValue += "yes:" + G.rawValue + this.rawValue + ";"</script></event></field>
        \\  <field name="No"><ui><checkButton shape="round"/></ui><items><text>n</text></items></field>
        \\ </exclGroup>
        \\ <field name="Log"><value><text>:</text></value></field>
        \\ <field name="Flip"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">G.No.rawValue = "n"</script></event></field>
        \\ <field name="Heard"><event activity="exit" ref="Name"><script contentType="application/x-javascript">this.rawValue = xfa.event.target.name + " " + xfa.event.target.rawValue</script></event>
        \\  <event activity="click" ref="$form.form1.Flip"><script>$ = Concat($, "+flip")</script></event></field>
        \\</subform>
    , &.{ .{ "form1.Name", "ann" }, .{ "form1.Same", "" }, .{ "form1.Short", "abcd" }, .{ "form1.Agree", "1" }, .{ "form1.G", "y" } }, .{ .click = "form1.Flip" });
    defer t.deinit();
    try expectValue(&t, "Name", "ANN");
    try expectValue(&t, "Short", "ab");
    try expectValue(&t, "Log", ":enter;change:-ann/0;exit:3:ANN;click:1;yes:yy;");
    try expectValue(&t, "G", "n");
    try expectValue(&t, "Heard", "Name ANN+flip");
}

test "form events: docReady, preSave and postSave" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <event activity="docReady" ref="$host"><script contentType="application/x-javascript">Ready.rawValue = "ready"</script></event>
        \\ <field name="Stamp">
        \\  <event activity="preSave" ref="$host"><script contentType="application/x-javascript">this.rawValue = "saved " + Total.rawValue</script></event>
        \\  <event activity="postSave" ref="$host"><script contentType="application/x-javascript">this.rawValue = "after"; xfa.host.messageBox("done")</script></event>
        \\ </field>
        \\ <field name="Total"><calculate><script>Ready == "ready"</script></calculate></field>
        \\ <field name="Ready"/>
        \\ <field name="Other"><event activity="prePrint" ref="$host"><script>$ = "printed"</script></event></field>
        \\ <field name="Ext"><event activity="click" ref="Other"><script>$ = "other's click"</script></event></field>
        \\</subform>
    , &.{}, .{});
    defer t.deinit();
    try expectValue(&t, "Stamp", "saved 1");
    try expectValue(&t, "Ready", "ready");
    try testing.expect(t.value("Other") == null);
    try testing.expect(t.value("Ext") == null);
    try testing.expect(t.hasNote("message: done"));
}

test "list items, presentation properties and resetData" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <field name="L"><ui><choiceList/></ui><items><text>One</text><text>Two</text></items><items save="1"><text>1</text><text>2</text></items>
        \\  <event activity="initialize"><script contentType="application/x-javascript">
        \\   this.addItem("Three", "3"); this.setItemState(2, true);
        \\   Info.rawValue = this.length + ":" + this.boundItem("Two") + ":" + this.getDisplayItem(2) + ":" + this.selectedIndex;
        \\  </script></event></field>
        \\ <field name="M"><ui><choiceList/></ui><items><text>x</text></items>
        \\  <event activity="initialize"><script contentType="application/x-javascript">
        \\   this.clearItems(); this.setItems("p,q", 1); this.selectedIndex = 1;
        \\  </script></event></field>
        \\ <field name="Info"/>
        \\ <field name="Styled"><assist><toolTip>Tip</toolTip></assist><event activity="initialize"><script contentType="application/x-javascript">
        \\   this.border.fill.color.value = "255,0,0"; this.caption.value.text.value = "Hi"; this.presence = "hidden";
        \\   this.fillColor = "1,2,3";
        \\   this.rawValue = this.caption.value.text.value + this.border.fill.color.value + this.presence + this.assist.toolTip.value + this.fillColor;
        \\  </script></event></field>
        \\ <field name="R"><value><text>def</text></value></field>
        \\ <field name="Reset"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">xfa.host.resetData("form1.R")</script></event></field>
        \\</subform>
    , &.{.{ "form1.R", "given" }}, .{ .click = "form1.Reset" });
    defer t.deinit();
    try expectValue(&t, "L", "3");
    try expectValue(&t, "M", "q");
    try expectValue(&t, "Info", "3:2:Three:2");
    // fillColor is border.fill.color.value.
    try expectValue(&t, "Styled", "Hi1,2,3hiddenTip1,2,3");
    try expectValue(&t, "R", "def");
}

test "events and instance changes stay within limits" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <subform name="Row"><occur min="0" max="-1" initial="0"/><field name="A"/></subform>
        \\ <field name="Loop"><event activity="initialize"><script contentType="application/x-javascript">
        \\  while (true) _Row.addInstance();</script></event></field>
        \\ <field name="Rec"><event activity="enter"><script contentType="application/x-javascript">this.execEvent("enter")</script></event></field>
        \\</subform>
    , &.{.{ "form1.Rec", "x" }}, .{});
    defer t.deinit();
    try testing.expect(t.hasNote("script error in form1[0].Loop[0] (initialize"));
    try testing.expect(t.hasNote("too deeply"));
}

test "formInfo lists fields, buttons and the events they run" {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa,
        \\<subform name="form1">
        \\ <subform name="Row"><occur min="1" max="-1" initial="2"/>
        \\  <field name="A"><caption><value><text>Amount</text></value></caption>
        \\   <event activity="change"><script>1</script></event><event activity="exit"><script>1</script></event></field>
        \\ </subform>
        \\ <field name="Add"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">_Row.addInstance()</script></event></field>
        \\ <exclGroup name="G"><field name="Y"><ui><checkButton/></ui><items><text>y</text></items><event activity="click"><script>1</script></event></field></exclGroup>
        \\ <field name="Hidden" presence="hidden" access="readOnly"/>
        \\</subform>
    );
    defer doc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const info = (try xfa.formInfo(doc, arena.allocator())).?;
    try testing.expect(info.dynamic and info.scripts);
    try testing.expectEqual(@as(usize, 5), info.fields.len);
    const a1 = info.fields[1];
    try testing.expectEqualStrings("form1[0].Row[1].A[0]", a1.name);
    try testing.expectEqualStrings("form1[0].Row[1]", a1.parent);
    try testing.expectEqualStrings("Amount", a1.label);
    try testing.expectEqual(@as(usize, 2), a1.events.len);
    try testing.expectEqualStrings("button", info.fields[2].kind);
    try testing.expectEqualStrings("click", info.fields[2].events[0]);
    try testing.expectEqualStrings("radio", info.fields[3].kind);
    try testing.expectEqualStrings("click", info.fields[3].events[0]);
    try testing.expect(info.fields[4].hidden and info.fields[4].read_only);
}

test "submit, execute and signData buttons run the events around them" {
    const form =
        \\<subform name="form1">
        \\ <field name="Log"><event activity="preSubmit" ref="$form"><script contentType="application/x-javascript">this.rawValue = (this.rawValue || "") + "pre:" + Cancel.rawValue + ";"; if (Cancel.rawValue == "1") xfa.event.cancelAction = true;</script></event>
        \\  <event activity="postSubmit" ref="$form"><script contentType="application/x-javascript">this.rawValue += "post;"</script></event>
        \\  <event activity="preExecute" ref="$form"><script contentType="application/x-javascript">this.rawValue = "exec;"</script></event>
        \\  <event activity="postExecute" ref="$form"><script contentType="application/x-javascript">this.rawValue += "done;"</script></event>
        \\  <event activity="preSign" ref="$form"><script>$ = "sign;"</script></event></field>
        \\ <field name="Cancel"/>
        \\ <field name="Need"><validate nullTest="error"/></field>
        \\ <field name="Send"><ui><button/></ui><event activity="click"><submit target="https://example.com/x" format="xml"/></event></field>
        \\ <field name="Run"><ui><button/></ui><event activity="click"><execute connection="DB" executeType="import"/></event></field>
        \\ <field name="Sign"><ui><button/></ui><event activity="click"><signData operation="sign"/></event></field>
        \\</subform>
    ;
    {
        var t = try fillTest(form, &.{.{ "form1.Need", "x" }}, .{ .click = "form1.Send" });
        defer t.deinit();
        try expectValue(&t, "Log", "pre:null;post;");
        try testing.expect(t.hasNote("submitting the form (xml) to https://example.com/x was not done"));
    }
    {
        var t = try fillTest(form, &.{ .{ "form1.Need", "x" }, .{ "form1.Cancel", "1" } }, .{ .click = "form1.Send" });
        defer t.deinit();
        try expectValue(&t, "Log", "pre:1;");
        try testing.expect(t.hasNote("cancelled the submission"));
    }
    {
        // Not valid: not submitted, no preSubmit.
        var t = try fillTest(form, &.{}, .{ .click = "form1.Send" });
        defer t.deinit();
        try testing.expect(t.value("Log") == null);
        try testing.expect(t.hasNote("the form was not submitted"));
    }
    {
        var t = try fillTest(form, &.{}, .{ .click = "form1.Run" });
        defer t.deinit();
        try expectValue(&t, "Log", "exec;done;");
        try testing.expect(t.hasNote("running the data connection DB (import) was not done"));
    }
    {
        var t = try fillTest(form, &.{}, .{ .click = "form1.Sign" });
        defer t.deinit();
        try expectValue(&t, "Log", "sign;");
        try testing.expect(t.hasNote("signing the form data (sign) was not done"));
    }
}

test "form events around printing, signing and closing; requests to the viewer" {
    const form =
        \\<subform name="form1">
        \\ <field name="Printed"><event activity="prePrint" ref="$host"><script>$ = "printing"</script></event>
        \\  <event activity="postPrint" ref="$host"><script>$ = "printed"</script></event>
        \\  <event activity="preSign" ref="$host"><script contentType="application/x-javascript">this.rawValue = "signing"; xfa.event.cancelAction = true;</script></event>
        \\  <event activity="docClose" ref="$host"><script contentType="application/x-javascript">this.rawValue = "closed"; xfa.host.messageBox("bye")</script></event></field>
        \\ <field name="Io"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">xfa.host.exportData("out.xml", 0); xfa.host.importData(); xfa.host.print(1, "0", "0", 0, 1, 0, 0, 0); xfa.host.exportData("again.xdp")</script></event></field>
        \\</subform>
    ;
    {
        var t = try fillTest(form, &.{}, .{ .event = .pre_print });
        defer t.deinit();
        try expectValue(&t, "Printed", "printing");
    }
    {
        var t = try fillTest(form, &.{}, .{ .event = .pre_sign });
        defer t.deinit();
        try expectValue(&t, "Printed", "signing");
        try testing.expect(t.res.cancelled);
    }
    {
        // Nothing is saved after docClose; its notes are kept.
        var t = try fillTest(form, &.{}, .{ .event = .doc_close });
        defer t.deinit();
        try testing.expect(t.value("Printed") == null);
        try testing.expect(t.hasNote("message: bye"));
    }
    {
        var t = try fillTest(form, &.{}, .{ .click = "form1.Io" });
        defer t.deinit();
        const q = t.res.requests;
        try testing.expectEqual(@as(usize, 3), q.len);
        try testing.expect(q[0].kind == .export_data and !q[0].xdp);
        try testing.expectEqualStrings("out.xml", q[0].file);
        try testing.expect(q[1].kind == .import_data and q[2].kind == .print);
    }
    try testing.expectEqual(xfa.FormEvent.post_sign, xfa.FormEvent.parse("postSign").?);
    try testing.expect(xfa.FormEvent.parse("click") == null);
}

test "xfa.form.remerge merges the form with its data again" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <subform name="Rows"><subform name="Row"><occur min="1" max="-1" initial="1"/><field name="A"/></subform></subform>
        \\ <field name="Go"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">
        \\  Before.rawValue = "kept";
        \\  var g = xfa.datasets.data.form1.Rows;
        \\  Rows._Row.addInstance(); Rows._Row.addInstance();
        \\  xfa.form.remerge();
        \\  Count.rawValue = xfa.resolveNode("Rows")._Row.count + ":" + Before.rawValue;
        \\ </script></event></field>
        \\ <field name="Before"/>
        \\ <field name="Count"/>
        \\ <field name="Inits"><event activity="initialize"><script contentType="application/x-javascript">this.rawValue = Number(this.rawValue || 0) + 1</script></event></field>
        \\</subform>
    , &.{}, .{ .click = "form1.Go" });
    defer t.deinit();
    try expectValue(&t, "Count", "3:kept");
    try expectValue(&t, "Before", "kept");
    // Initialized when the form opened, and again when merged again.
    try expectValue(&t, "Inits", "2");
    var u = try fillTest(
        \\<subform name="form1">
        \\ <field name="Loop"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">while (true) xfa.form.remerge();</script></event></field>
        \\</subform>
    , &.{}, .{ .click = "form1.Loop" });
    defer u.deinit();
    try testing.expect(u.hasNote("merged with its data again too many times"));
}

test "the form state is saved with restoreState auto and restored on open" {
    const gpa = testing.allocator;
    const template =
        \\<subform name="form1" restoreState="auto">
        \\ <field name="Note"><bind match="none"/></field>
        \\ <field name="Secret"/>
        \\ <field name="L"><ui><choiceList/></ui><items><text>a</text></items></field>
        \\ <field name="Go"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">
        \\  Secret.presence = "hidden"; Note.rawValue = "unbound"; Secret.caption.value.text.value = "Changed";
        \\  Secret.fillColor = "0,0,255"; L.addItem("b"); Note.access = "readOnly";
        \\ </script></event></field>
        \\ <field name="Seen"><event activity="initialize"><script contentType="application/x-javascript">
        \\  this.rawValue = Secret.presence + "/" + Note.rawValue + "/" + Secret.caption.value.text.value + "/" + Secret.fillColor + "/" + L.length;
        \\ </script></event></field>
        \\</subform>
    ;
    const doc = try testDoc(gpa, template);
    defer doc.deinit();
    _ = try xfa.fill(doc, gpa, &.{}, .{ .click = "form1.Go" });
    // Opened again: the state is back before the scripts run.
    const res = try xfa.fill(doc, gpa, &.{}, .{});
    _ = res;
    const data = try xfa.exportXml(doc, gpa, true);
    defer gpa.free(data);
    try testing.expect(std.mem.indexOf(u8, data, "<Seen>hidden/unbound/Changed/0,0,255/2</Seen>") != null);
    // The form packet, in the template's version, with its checksum.
    const form = std.mem.indexOf(u8, data, "<form checksum=\"").?;
    try testing.expect(std.mem.startsWith(u8, data[form + 44 ..], "\" xmlns=\"http://www.xfa.org/schema/xfa-form/3.3/\">"));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const info = (try xfa.formInfo(doc, arena.allocator())).?;
    for (info.fields) |f| {
        if (std.mem.eql(u8, f.name, "form1[0].Secret[0]")) try testing.expect(f.hidden);
        if (std.mem.eql(u8, f.name, "form1[0].Note[0]")) {
            try testing.expect(f.read_only);
            try testing.expectEqualStrings("unbound", f.value);
        }
    }

    // Without restoreState, nothing is kept.
    const plain = try testDoc(gpa, "<subform name=\"form1\"><field name=\"A\"/><field name=\"Go\"><ui><button/></ui><event activity=\"click\"><script contentType=\"application/x-javascript\">A.presence = \"hidden\"</script></event></field></subform>");
    defer plain.deinit();
    _ = try xfa.fill(plain, gpa, &.{}, .{ .click = "form1.Go" });
    const xdp = try xfa.exportXml(plain, gpa, true);
    defer gpa.free(xdp);
    try testing.expect(std.mem.indexOf(u8, xdp, "xfa-form/") == null);
}

test "the data DOM: createNode, nodes, resolveNode, loadXML, saveXML" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <field name="A"/>
        \\ <field name="Go"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">
        \\  var root = xfa.datasets.data.form1;
        \\  var drop = xfa.datasets.createNode("dataValue", "Drop");
        \\  root.nodes.append(drop);
        \\  var g = xfa.datasets.createNode("dataGroup", "Extra");
        \\  var v = xfa.datasets.createNode("dataValue", "Note");
        \\  v.value = "made";
        \\  g.nodes.append(v);
        \\  root.nodes.append(g);
        \\  var first = xfa.datasets.createNode("dataValue", "First");
        \\  first.value = "1";
        \\  root.nodes.insert(first, root.nodes.item(0));
        \\  var r = root.resolveNode("Extra.Note");
        \\  Found.rawValue = r.value + "," + root.nodes.item(0).name + "," + root.nodes.item(1).name + "," + g.className + "," + v.className + "," + g.parent.name;
        \\  root.loadXML("&lt;Batch&gt;&lt;X&gt;x1&lt;/X&gt;&lt;X&gt;x2&lt;/X&gt;&lt;/Batch&gt;", false, false);
        \\  Loaded.rawValue = root.resolveNodes("Batch.X[*]").length + ":" + root.Batch.nodes.namedItem("X").value + ":" + root.Batch.X.index;
        \\  var gone = root.resolveNode("Drop");
        \\  root.nodes.remove(gone);
        \\  Saved.rawValue = g.saveXML();
        \\  var c = g.clone(true);
        \\  c.name = "Copy";
        \\  root.nodes.append(c);
        \\  c.setAttribute("7", "id");
        \\  Attr.rawValue = c.getAttribute("id") + "," + c.nodes.item(0).contains + "," + c.isRecord + "," + root.isRecord;
        \\ </script></event></field>
        \\ <field name="Found"/><field name="Loaded"/><field name="Saved"/><field name="Attr"/>
        \\</subform>
    , &.{.{ "form1.A", "a" }}, .{ .click = "form1.Go" });
    defer t.deinit();
    // First was put before A, which came from the data.
    try expectValue(&t, "Found", "made,First,A,dataGroup,dataValue,form1");
    try expectValue(&t, "Loaded", "2:x1:0");
    try testing.expect(std.mem.indexOf(u8, t.data, "<First>1</First>") != null);
    try testing.expect(std.mem.indexOf(u8, t.data, "<Extra><Note>made</Note></Extra>") != null);
    try testing.expect(std.mem.indexOf(u8, t.data, "<Batch><X>x1</X><X>x2</X></Batch>") != null);
    if (std.mem.indexOf(u8, t.data, "<Copy id=\"7\"><Note>made</Note></Copy>") == null) {
        std.debug.print("{s}\n", .{t.data});
        t.dumpNotes();
        return error.TestUnexpectedResult;
    }
    try testing.expect(std.mem.indexOf(u8, t.data, "Drop") == null);
    try testing.expect(std.mem.indexOf(u8, t.data, "&lt;Extra&gt;&lt;Note&gt;made&lt;/Note&gt;&lt;/Extra&gt;") != null);
    try expectValue(&t, "Attr", "7,metaData,false,true");
}

test "the data DOM keeps what scripts made at run time" {
    // Text built by the script, and code made by eval and Function, live
    // in the run's memory: what the data keeps of them is copied.
    var t = try fillTest(
        \\<subform name="form1">
        \\ <field name="A"/>
        \\ <field name="Go"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">
        \\  var lt = String.fromCharCode(60), gt = String.fromCharCode(62);
        \\  new Function("root", "lt", "gt",
        \\   "root.loadXML(lt + 'Batch' + gt + lt + 'X a=\\'1\\'' + gt + 'x' + 1 + lt + '/X' + gt + lt + '/Batch' + gt, false, false);" +
        \\   "var g = xfa.datasets.createNode('dataGroup', 'Ex' + 'tra'); g.setAttribute('v' + 7, 'i' + 'd');" +
        \\   "var v = xfa.datasets.createNode('dataValue', 'No' + 'te'); v.value = 'ma' + 'de'; g.nodes.append(v);" +
        \\   "root.nodes.append(g); g.name = 'Re' + 'named';")(xfa.datasets.data.form1, lt, gt);
        \\  eval("xfa.datasets.loadXML(lt + 'Ev' + gt + 'e' + lt + '/Ev' + gt, false, false)");
        \\ </script></event></field>
        \\</subform>
    , &.{.{ "form1.A", "a" }}, .{ .click = "form1.Go" });
    defer t.deinit();
    for ([_][]const u8{ "<Batch><X a='1'>x1</X></Batch>", "<Renamed id=\"v7\"><Note>made</Note></Renamed>", "<Ev>e</Ev>" }) |want| {
        if (std.mem.indexOf(u8, t.data, want) == null) {
            std.debug.print("{s}\n", .{t.data});
            t.dumpNotes();
            return error.TestUnexpectedResult;
        }
    }
}

test "the data DOM refuses what cannot be" {
    var t = try fillTest(
        \\<subform name="form1">
        \\ <field name="Go"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">
        \\  var out = [];
        \\  var root = xfa.datasets.data.form1;
        \\  try { root.nodes.append(root); } catch (e) { out.push("self"); }
        \\  try { xfa.datasets.createNode("field", "x"); } catch (e) { out.push("class"); }
        \\  try { xfa.datasets.createNode("dataValue", "a b"); } catch (e) { out.push("name"); }
        \\  try { root.loadXML("&lt;a&gt;&lt;b&gt;&lt;/a&gt;"); } catch (e) { out.push("xml"); }
        \\  try { root.nodes.remove(xfa.datasets.createNode("dataValue", "z")); } catch (e) { out.push("child"); }
        \\  try { xfa.datasets.data.nodes.append(root.parent); } catch (e) { out.push("data"); }
        \\  R.rawValue = out.join(",");
        \\ </script></event></field>
        \\ <field name="R"/>
        \\</subform>
    , &.{}, .{ .click = "form1.Go" });
    defer t.deinit();
    try expectValue(&t, "R", "self,class,name,xml,child,data");
}
