//! XFA forms (XFA 3.3; ISO 32000-1 12.7.8): listing fields, and filling
//! them through the form data in the datasets packet.
//!
//! /XFA is one XDP stream or an array of (name, stream) packets. Filling
//! rewrites only the datasets packet, creating it when it is missing; the
//! other packets stay byte for byte. Fields are named as Designer names
//! the AcroForm fields of a hybrid form: a SOM path with an index on each
//! step and `#subform`, `#area`, ... for unnamed containers
//! (`form1[0].#subform[0].Name[0]`). The AcroForm fields of a hybrid form
//! therefore map onto template fields by name.
//!
//! The template is merged with the data as XFA 3.3 data binding (and
//! PDF.js) does, to find the data node each field shows:
//!   - normal binding by name: a named subform binds to the first unbound
//!     data group of its name in the current data scope, a field to a data
//!     value (looking one and two levels up when the scope has none);
//!     unnamed subforms, subforms with `bind match="none"`, areas,
//!     subform sets and page sets are transparent;
//!   - `match="none"` fields are not bound;
//!   - `match="global"` fields share one data value by name;
//!   - `match="dataRef"` binds to an explicit `$.a.b`, `$record.a.b` or
//!     `$data.a.b` path ([n], [*] and `..` included).
//! Data nodes are created only when a value is written to them. Without a
//! template, or for an AcroForm field the template lacks, the data node is
//! found from the field's name path instead.
//!
//! Not modelled: prototypes (`use`, `usehref`), the `consumeData` and
//! `matchTemplate` merge modes beyond the default, scripts and
//! calculations, data descriptions and values bound to XML attributes.
//!
//! Scratch memory comes from an arena over `gpa`; what stays attached to
//! the document is allocated from the document arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const xml = @import("xml.zig");
const obj = @import("object.zig");
const document = @import("document.zig");
const forms = @import("forms.zig");
const Document = document.Document;
const Object = obj.Object;
const Array = obj.Array;
const Stream = obj.Stream;
const FieldValue = forms.FieldValue;

pub const ns_datasets = "http://www.xfa.org/schema/xfa-data/1.0/";

pub const Error = error{ NoXfa, InvalidXfa } || document.Error || xml.Error;

/// Deepest template nesting followed.
const max_depth = 256;

// The /XFA entry

const Source = union(enum) {
    /// One XDP stream.
    single: *Stream,
    /// (name, stream) pairs.
    packets: *Array,
};

fn source(doc: *Document) !?Source {
    const cat = try doc.catalog();
    const af = (try doc.getDict(cat, "AcroForm")) orelse return null;
    return switch ((try doc.getObj(af, "XFA")) orelse return null) {
        .stream => |s| .{ .single = s },
        .array => |arr| if (arr.items.len >= 2) .{ .packets = arr } else null,
        else => null,
    };
}

/// Does the document have an XFA form?
pub fn hasXfa(doc: *Document) !bool {
    return (try source(doc)) != null;
}

/// An XFA form without AcroForm fields (a dynamic form): its pages exist
/// only in the XFA template.
pub fn isXfaOnly(doc: *Document) !bool {
    if (!try hasXfa(doc)) return false;
    const cat = try doc.catalog();
    const af = (try doc.getDict(cat, "AcroForm")) orelse return false;
    const fields = (try doc.getArray(af, "Fields")) orelse return true;
    return fields.items.len == 0;
}

fn packetName(doc: *Document, o: Object) !?[]const u8 {
    return switch (try doc.resolve(o)) {
        .string => |s| s.bytes,
        .name => |n| n,
        else => null,
    };
}

/// Index of the stream of packet `name` in the /XFA array.
fn packetIndex(doc: *Document, arr: *const Array, name: []const u8) !?usize {
    var i: usize = 0;
    while (i + 1 < arr.items.len) : (i += 2) {
        const n = (try packetName(doc, arr.items[i])) orelse continue;
        if (std.mem.eql(u8, n, name)) return i + 1;
    }
    return null;
}

fn packetStream(doc: *Document, arr: *const Array, name: []const u8) !?*Stream {
    const i = (try packetIndex(doc, arr, name)) orelse return null;
    return (try doc.resolve(arr.items[i])).asStream();
}

/// Where a new datasets packet goes: before the packets Designer writes
/// after it, else before the last one (the postamble).
fn datasetsSlot(doc: *Document, arr: *const Array) !usize {
    var i: usize = 0;
    while (i + 1 < arr.items.len) : (i += 2) {
        const n = (try packetName(doc, arr.items[i])) orelse continue;
        for ([_][]const u8{ "xmpmeta", "xfdf", "form", "postamble" }) |later| {
            if (std.mem.eql(u8, n, later)) return i;
        }
    }
    return if (arr.items.len >= 4) arr.items.len - 2 else arr.items.len;
}

// Template model

const Kind = enum { subform, subform_set, area, page_set, page_area, excl_group, field };
const Match = enum { once, none, global, data_ref };
const Ui = enum { text, check, choice, date, numeric, password, signature, button, image, barcode };

const TNode = struct {
    kind: Kind,
    name: ?[]const u8 = null,
    match: Match = .once,
    ref: ?[]const u8 = null,
    min: usize = 1,
    /// null: unbounded.
    max: ?usize = 1,
    initial: usize = 1,
    children: std.ArrayList(*TNode) = .empty,

    // Fields and exclusion groups.
    ui: Ui = .text,
    multi_line: bool = false,
    /// Choice list shown as a list box (`open="always"` or multiSelect).
    list_box: bool = false,
    multi_select: bool = false,
    /// Choice list that accepts typed text.
    editable: bool = false,
    /// Check button: on, off and neutral values. Choice list: display
    /// texts. Exclusion group: the on value of each member.
    items: []const []const u8 = &.{},
    /// Choice list save values. Exclusion group: member captions.
    save: []const []const u8 = &.{},
    default: ?[]const u8 = null,
    tooltip: ?[]const u8 = null,
    max_chars: ?u32 = null,

    fn onValue(t: *const TNode) []const u8 {
        return if (t.items.len > 0) t.items[0] else "1";
    }

    fn offValue(t: *const TNode) []const u8 {
        return if (t.items.len > 1) t.items[1] else "0";
    }

    fn holdsValue(t: *const TNode) bool {
        return t.kind == .excl_group or (t.kind == .field and t.ui != .button and t.ui != .signature);
    }
};

fn containerKind(local: []const u8) ?Kind {
    const map = [_]struct { []const u8, Kind }{
        .{ "subform", .subform },  .{ "subformSet", .subform_set }, .{ "area", .area },
        .{ "pageSet", .page_set }, .{ "pageArea", .page_area },     .{ "exclGroup", .excl_group },
        .{ "field", .field },
    };
    for (map) |e| if (std.mem.eql(u8, local, e[0])) return e[1];
    return null;
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

fn parseCount(s: ?[]const u8) ?i64 {
    const v = nonEmpty(s) orelse return null;
    return std.fmt.parseInt(i64, std.mem.trim(u8, v, " "), 10) catch null;
}

/// The template's root subform as a TNode tree; null when there is none.
fn buildTemplate(a: Allocator, template: *const xml.Node) Error!?*TNode {
    const root = template.child("subform") orelse return null;
    return try buildNode(a, root, .subform, 0);
}

fn buildNode(a: Allocator, el: *const xml.Node, kind: Kind, depth: usize) Error!*TNode {
    const t = try a.create(TNode);
    t.* = .{ .kind = kind, .name = nonEmpty(el.attr("name")) };
    var occur: ?*const xml.Node = null;
    for (el.children.items) |c| {
        if (c.kind != .element) continue;
        const local = c.localName();
        if (std.mem.eql(u8, local, "bind")) {
            const m = c.attr("match") orelse "once";
            t.match = if (std.mem.eql(u8, m, "none")) .none else if (std.mem.eql(u8, m, "global")) .global else if (std.mem.eql(u8, m, "dataRef")) .data_ref else .once;
            t.ref = nonEmpty(c.attr("ref"));
        } else if (std.mem.eql(u8, local, "occur")) {
            occur = c;
        } else if (std.mem.eql(u8, local, "assist")) {
            if (c.child("toolTip")) |tt| t.tooltip = nonEmpty(try tt.textContent(a));
        } else if (kind == .field) {
            try fieldProperty(a, t, c);
        } else if (kind == .excl_group) {
            if (std.mem.eql(u8, local, "field")) try exclMember(a, t, c);
        } else if (containerKind(local)) |k| {
            if (depth < max_depth) try t.children.append(a, try buildNode(a, c, k, depth + 1));
        }
    }
    readOccur(t, occur);
    return t;
}

/// Occurrence limits, defaulted as PDF.js does: min 1 (0 on page areas),
/// max = min when only min is given, initial = min.
fn readOccur(t: *TNode, occur: ?*const xml.Node) void {
    const page = t.kind == .page_area or t.kind == .page_set;
    const o = occur orelse {
        t.min = if (page) 0 else 1;
        t.max = if (page) null else 1;
        t.initial = t.min;
        return;
    };
    const min = parseCount(o.attr("min"));
    const max = parseCount(o.attr("max"));
    const initial = parseCount(o.attr("initial"));
    t.min = if (min) |m| @intCast(@max(m, 0)) else if (page) 0 else 1;
    if (max) |m| {
        t.max = if (m < 0) null else @intCast(m);
    } else t.max = if (min != null) t.min else if (page) null else 1;
    if (t.max) |m| if (m < t.min) {
        t.max = t.min;
    };
    t.initial = if (initial) |i| @intCast(@max(i, 0)) else t.min;
}

fn itemTexts(a: Allocator, items: *const xml.Node) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (items.children.items) |c| if (c.kind == .element) try out.append(a, std.mem.trim(u8, try c.textContent(a), " \t\r\n"));
    return out.toOwnedSlice(a);
}

fn fieldProperty(a: Allocator, t: *TNode, c: *const xml.Node) !void {
    const local = c.localName();
    if (std.mem.eql(u8, local, "ui")) {
        const w = c.firstElement() orelse return;
        const name = w.localName();
        const uis = [_]struct { []const u8, Ui }{
            .{ "textEdit", .text },       .{ "checkButton", .check },   .{ "choiceList", .choice },
            .{ "dateTimeEdit", .date },   .{ "numericEdit", .numeric }, .{ "passwordEdit", .password },
            .{ "signature", .signature }, .{ "button", .button },       .{ "imageEdit", .image },
            .{ "barcode", .barcode },
        };
        for (uis) |u| if (std.mem.eql(u8, name, u[0])) {
            t.ui = u[1];
        };
        t.multi_line = std.mem.eql(u8, w.attr("multiLine") orelse "", "1");
        if (t.ui == .choice) {
            const open = w.attr("open") orelse "userInput";
            t.multi_select = std.mem.eql(u8, open, "multiSelect");
            t.list_box = t.multi_select or std.mem.eql(u8, open, "always");
            t.editable = std.mem.eql(u8, w.attr("textEntry") orelse "", "1");
        }
    } else if (std.mem.eql(u8, local, "items")) {
        const texts = try itemTexts(a, c);
        if (std.mem.eql(u8, c.attr("save") orelse "", "1")) {
            t.save = texts;
        } else if (t.items.len == 0) t.items = texts;
    } else if (std.mem.eql(u8, local, "value")) {
        const v = c.firstElement() orelse return;
        if (!std.mem.eql(u8, v.localName(), "exData")) t.default = nonEmpty(try v.textContent(a));
        if (parseCount(v.attr("maxChars"))) |n| if (n > 0) {
            t.max_chars = @intCast(@min(n, std.math.maxInt(u32)));
        };
    }
}

/// A radio button of an exclusion group: its on value, and its caption
/// (also the group's default when its value is the on value).
fn exclMember(a: Allocator, t: *TNode, f: *const xml.Node) !void {
    var on: []const u8 = "";
    var caption: []const u8 = "";
    var value: ?[]const u8 = null;
    for (f.children.items) |c| {
        if (c.is(null, "items")) {
            if (std.mem.eql(u8, c.attr("save") orelse "", "1")) continue;
            const texts = try itemTexts(a, c);
            if (texts.len > 0) on = texts[0];
        } else if (c.is(null, "caption")) {
            if (c.child("value")) |v| if (v.firstElement()) |tx| {
                caption = std.mem.trim(u8, try tx.textContent(a), " \t\r\n");
            };
        } else if (c.is(null, "value")) {
            if (c.firstElement()) |v| value = try v.textContent(a);
        }
    }
    if (value) |v| if (on.len > 0 and std.mem.eql(u8, v, on)) {
        t.default = on;
    };
    t.items = try appendOne(a, t.items, on);
    t.save = try appendOne(a, t.save, caption);
}

fn appendOne(a: Allocator, list: []const []const u8, item: []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, list.len + 1);
    @memcpy(out[0..list.len], list);
    out[list.len] = item;
    return out;
}

// Data binding

/// A node of the data DOM: an existing element, or one to be created
/// when a value is written.
const DNode = struct {
    name: []const u8,
    el: ?*xml.Node = null,
    parent: ?*DNode = null,
    children: std.ArrayList(*DNode) = .empty,
    /// Bound to a form node already.
    consumed: bool = false,
    /// The xfa:data node.
    is_data: bool = false,
    /// Created for a subform: marked as a data group if it stays empty.
    group: bool = false,
};

/// A field (or exclusion group) of the merged form.
const Inst = struct {
    som: []const u8,
    t: *const TNode,
    /// null: not bound to data.
    data: ?*DNode,
};

/// A loaded XFA form: packets, template model and merged data.
const Form = struct {
    a: Allocator,
    doc: *Document,
    src: Source,
    /// Single-stream form: the whole XDP.
    xdp: ?*xml.Document = null,
    /// Packet form: the datasets packet and its stream (null when missing).
    ds_doc: ?*xml.Document = null,
    ds_stream: ?*Stream = null,
    datasets: ?*xml.Node = null,
    template: ?*TNode = null,
    data: *DNode,
    record: ?*DNode = null,
    insts: std.ArrayList(*Inst) = .empty,
    by_som: std.StringHashMapUnmanaged(*Inst) = .empty,
    globals: std.StringHashMapUnmanaged(*DNode) = .empty,
    /// Data groups created by this fill.
    new_groups: std.ArrayList(*DNode) = .empty,
    changed: bool = false,

    fn load(doc: *Document, a: Allocator) Error!?*Form {
        const src = (try source(doc)) orelse return null;
        const f = try a.create(Form);
        const data = try a.create(DNode);
        data.* = .{ .name = "data", .is_data = true };
        f.* = .{ .a = a, .doc = doc, .src = src, .data = data };
        var template: ?*const xml.Node = null;
        switch (src) {
            .single => |s| {
                const d = xml.parse(a, try doc.decodeStream(s)) catch |err| return mapXml(err);
                f.xdp = d;
                const root = d.root() orelse return error.InvalidXfa;
                template = root.child("template");
                f.datasets = root.child("datasets");
            },
            .packets => |arr| {
                if (try packetStream(doc, arr, "template")) |s| {
                    // A broken template only loses the binding information.
                    if (xml.parse(a, try doc.decodeStream(s))) |d| {
                        template = if (d.root()) |r| (if (r.is(null, "template")) r else null) else null;
                    } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                }
                if (try packetStream(doc, arr, "datasets")) |s| {
                    const d = xml.parse(a, try doc.decodeStream(s)) catch |err| return mapXml(err);
                    const root = d.root() orelse return error.InvalidXfa;
                    if (!root.is(null, "datasets")) return error.InvalidXfa;
                    f.ds_doc = d;
                    f.ds_stream = s;
                    f.datasets = root;
                }
            },
        }
        if (template) |t| f.template = try buildTemplate(a, t);
        if (f.datasets) |ds| for (ds.children.items) |c| if (c.is(null, "data")) {
            data.el = c;
            try wrapChildren(a, data, c, 0);
            break;
        };
        return f;
    }

    fn wrapChildren(a: Allocator, d: *DNode, el: *xml.Node, depth: usize) Allocator.Error!void {
        if (depth > max_depth) return;
        for (el.children.items) |c| {
            if (c.kind != .element) continue;
            const n = try a.create(DNode);
            n.* = .{ .name = c.localName(), .el = c, .parent = d };
            try d.children.append(a, n);
            try wrapChildren(a, n, c, depth + 1);
        }
    }

    /// Merge the template with the data, recording every field.
    fn bind(f: *Form) Error!void {
        const t = f.template orelse return;
        // The root subform binds to the first record, whatever its name.
        const rec = if (f.data.children.items.len > 0) f.data.children.items[0] else try f.virtualChild(f.data, t.name orelse "form1");
        rec.consumed = true;
        f.record = rec;
        var counts: std.StringHashMapUnmanaged(usize) = .empty;
        try f.bindChildren(t, rec, try f.segment("", t, &counts), 0);
    }

    fn bindChildren(f: *Form, t: *const TNode, scope: *DNode, prefix: []const u8, depth: usize) Error!void {
        if (depth > max_depth) return;
        var counts: std.StringHashMapUnmanaged(usize) = .empty;
        for (t.children.items) |c| switch (c.kind) {
            .page_set, .page_area, .area, .subform_set => {
                try f.bindChildren(c, scope, try f.segment(prefix, c, &counts), depth + 1);
            },
            .subform => for (0..instanceCount(c, scope)) |k| {
                const som = try f.segment(prefix, c, &counts);
                const transparent = c.name == null or c.match == .none;
                const ds = if (transparent) scope else (try f.bindData(c, scope, k, false)) orelse scope;
                try f.bindChildren(c, ds, som, depth + 1);
            },
            .field, .excl_group => {
                const som = try f.segment(prefix, c, &counts);
                const bound = c.name != null and c.match != .none and c.holdsValue();
                const inst = try f.a.create(Inst);
                inst.* = .{ .som = som, .t = c, .data = if (bound) try f.bindData(c, scope, 0, true) else null };
                try f.insts.append(f.a, inst);
                try f.by_som.put(f.a, som, inst);
            },
        };
    }

    /// The SOM step for the next instance of `c` among its siblings.
    fn segment(f: *Form, prefix: []const u8, c: *const TNode, counts: *std.StringHashMapUnmanaged(usize)) ![]const u8 {
        const step = c.name orelse switch (c.kind) {
            .subform => "#subform",
            .subform_set => "#subformSet",
            .area => "#area",
            .page_set => "#pageSet",
            .page_area => "#pageArea",
            .excl_group => "#exclGroup",
            .field => "#field",
        };
        const gop = try counts.getOrPut(f.a, step);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        const i = gop.value_ptr.*;
        gop.value_ptr.* += 1;
        if (prefix.len == 0) return std.fmt.allocPrint(f.a, "{s}[{d}]", .{ step, i });
        return std.fmt.allocPrint(f.a, "{s}.{s}[{d}]", .{ prefix, step, i });
    }

    /// Instances of a subform: its initial count, or as many as the data
    /// has groups for (within its occurrence limits).
    fn instanceCount(c: *const TNode, scope: *const DNode) usize {
        var n: usize = 0;
        if (c.name) |name| if (c.match == .once) for (scope.children.items) |d| {
            if (!d.consumed and std.mem.eql(u8, d.name, name)) n += 1;
        };
        if (c.max) |m| n = @min(n, m);
        return @max(n, @max(c.initial, c.min));
    }

    fn bindData(f: *Form, c: *const TNode, scope: *DNode, k: usize, value: bool) Error!?*DNode {
        const name = c.name orelse return null;
        const d = switch (c.match) {
            .none => return null,
            .data_ref => (try f.resolveRef(c.ref orelse return null, scope, k)) orelse return null,
            .global => try f.bindGlobal(name, scope),
            .once => findOnce(name, scope, value) orelse try f.virtualChild(scope, name),
        };
        if (!value and d.el == null) d.group = true;
        return d;
    }

    /// The first unbound node `name` of the right kind in the scope, or
    /// failing that in its parent and grandparent.
    fn findOnce(name: []const u8, scope: *DNode, value: bool) ?*DNode {
        var s: ?*DNode = scope;
        var level: usize = 0;
        while (s) |sn| : (level += 1) {
            if (level == 3) break;
            for (sn.children.items) |d| {
                if (!d.consumed and std.mem.eql(u8, d.name, name) and kindFits(d, value)) {
                    d.consumed = true;
                    return d;
                }
            }
            if (sn.is_data) break;
            s = sn.parent;
        }
        return null;
    }

    fn bindGlobal(f: *Form, name: []const u8, scope: *DNode) Error!*DNode {
        if (f.globals.get(name)) |g| return g;
        var found: ?*DNode = null;
        var s: ?*DNode = scope;
        search: while (s) |sn| : (s = sn.parent) {
            for (sn.children.items) |d| if (std.mem.eql(u8, d.name, name) and kindFits(d, true)) {
                found = d;
                break :search;
            };
            if (sn.is_data) break;
        }
        const g = found orelse try f.virtualChild(scope, name);
        g.consumed = true;
        try f.globals.put(f.a, name, g);
        return g;
    }

    /// Resolve a `bind ref` data reference from `scope`; `k` stands for
    /// `[*]` (the instance number). null for unsupported references.
    fn resolveRef(f: *Form, ref: []const u8, scope: *DNode, k: usize) Error!?*DNode {
        var r = std.mem.trim(u8, ref, " \t\r\n");
        var cur: *DNode = scope;
        const roots = [_]struct { []const u8, enum { record, data, scope } }{
            .{ "$record", .record },         .{ "xfa.record", .record }, .{ "$data", .data },
            .{ "xfa.datasets.data", .data }, .{ "$", .scope },
        };
        var rooted = false;
        for (roots) |rt| if (std.mem.startsWith(u8, r, rt[0])) {
            const rest = r[rt[0].len..];
            if (rest.len > 0 and rest[0] != '.' and rest[0] != '[') continue;
            cur = switch (rt[1]) {
                .record => f.record orelse scope,
                .data => f.data,
                .scope => scope,
            };
            r = rest;
            rooted = true;
            break;
        };
        if (!rooted and (r.len == 0 or r[0] == '!' or r[0] == '$')) return null;
        var i: usize = 0;
        if (!rooted) r = try std.mem.concat(f.a, u8, &.{ ".", r });
        while (i < r.len) {
            if (r[i] != '.') return null;
            i += 1;
            var descendant = false;
            if (i < r.len and r[i] == '.') {
                descendant = true;
                i += 1;
            }
            const start = i;
            while (i < r.len and r[i] != '.' and r[i] != '[') i += 1;
            const name = r[start..i];
            if (name.len == 0 or name[0] == '#' or name[0] == '$') return null;
            var index: usize = 0;
            if (i < r.len and r[i] == '[') {
                const end = std.mem.indexOfScalarPos(u8, r, i, ']') orelse return null;
                const inner = std.mem.trim(u8, r[i + 1 .. end], " ");
                index = if (std.mem.eql(u8, inner, "*")) k else std.fmt.parseInt(usize, inner, 10) catch return null;
                i = end + 1;
            }
            if (descendant) {
                cur = findDescendant(cur, name, 0) orelse try f.virtualChild(cur, name);
            } else cur = try f.nthChild(cur, name, index);
        }
        cur.consumed = true;
        return cur;
    }

    /// The `n`-th child called `name`, created (with any missing
    /// predecessors) when the data has fewer.
    fn nthChild(f: *Form, parent: *DNode, name: []const u8, n: usize) !*DNode {
        var seen: usize = 0;
        for (parent.children.items) |d| if (std.mem.eql(u8, d.name, name)) {
            if (seen == n) return d;
            seen += 1;
        };
        var last: *DNode = undefined;
        while (seen <= n) : (seen += 1) last = try f.virtualChild(parent, name);
        return last;
    }

    fn virtualChild(f: *Form, parent: *DNode, name: []const u8) !*DNode {
        const d = try f.a.create(DNode);
        d.* = .{ .name = name, .parent = parent, .consumed = true };
        try parent.children.append(f.a, d);
        return d;
    }

    /// The field instance named `name`: an exact SOM path, or one with
    /// the `[0]` indices left out.
    fn lookup(f: *Form, name: []const u8) !?*Inst {
        if (f.by_som.get(name)) |i| return i;
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, name, '.');
        var first = true;
        while (it.next()) |step| {
            if (!first) try out.append(f.a, '.');
            first = false;
            try out.appendSlice(f.a, step);
            if (std.mem.indexOfScalar(u8, step, '[') == null) try out.appendSlice(f.a, "[0]");
        }
        return f.by_som.get(out.items);
    }

    /// The data node for a field name path (`form1[0].#subform[0].Name[0]`)
    /// when the template has nothing better: the first step is the
    /// record, unnamed steps are transparent, `[n]` picks the n-th node.
    fn pathNode(f: *Form, name: []const u8) !?*DNode {
        var it = std.mem.splitScalar(u8, name, '.');
        const first = stepName(it.first());
        var cur: *DNode = if (f.record) |r| r else if (f.data.children.items.len > 0) f.data.children.items[0] else blk: {
            if (first.base.len == 0 or first.base[0] == '#') return null;
            break :blk try f.virtualChild(f.data, first.base);
        };
        f.record = cur;
        var any = false;
        while (it.next()) |raw| {
            const step = stepName(raw);
            if (step.base.len == 0) return null;
            if (step.base[0] == '#') continue;
            cur = try f.nthChild(cur, step.base, step.index);
            any = true;
        }
        return if (any) cur else null;
    }

    /// The element of a data node, creating it (and its ancestors, and any
    /// earlier same-named siblings, which keep their binding order). New
    /// elements go in binding order among their siblings.
    fn materialize(f: *Form, d: *DNode) Error!*xml.Node {
        if (d.el) |e| return e;
        const el = if (d.is_data) blk: {
            const ds = try f.ensureDatasets();
            const pfx = ds.prefix();
            const el = try xml.createElement(f.a, if (pfx.len > 0) try std.mem.concat(f.a, u8, &.{ pfx, ":data" }) else "data");
            try ds.insertChild(f.a, 0, el);
            break :blk el;
        } else blk: {
            const parent = d.parent.?;
            const pel = try f.materialize(parent);
            for (parent.children.items) |sib| {
                if (sib == d) break;
                if (sib.el == null and std.mem.eql(u8, sib.name, d.name)) _ = try f.materialize(sib);
            }
            var at = pel.children.items.len;
            var after = false;
            for (parent.children.items) |sib| {
                if (sib == d) {
                    after = true;
                } else if (after) if (sib.el) |sel| if (pel.indexOf(sel)) |i| {
                    at = i;
                    break;
                };
            }
            const el = try xml.createElement(f.a, d.name);
            try pel.insertChild(f.a, at, el);
            break :blk el;
        };
        d.el = el;
        if (d.group) try f.new_groups.append(f.a, d);
        f.changed = true;
        return el;
    }

    /// Mark new data groups that stayed empty as groups, as Acrobat does:
    /// an empty element would otherwise read as a data value.
    fn markGroups(f: *Form) Error!void {
        for (f.new_groups.items) |d| {
            const el = d.el.?;
            if (el.hasElementChildren()) continue;
            var pfx: ?[]const u8 = null;
            var cur: ?*const xml.Node = el;
            find: while (cur) |c| : (cur = c.parent) {
                for (c.attrs.items) |at| if (std.mem.startsWith(u8, at.name, "xmlns:") and std.mem.eql(u8, at.value, ns_datasets)) {
                    pfx = at.name[6..];
                    break :find;
                };
            }
            if (pfx == null) {
                try el.setAttr(f.a, "xmlns:xfa", ns_datasets);
                pfx = "xfa";
            }
            try el.setAttr(f.a, try std.mem.concat(f.a, u8, &.{ pfx.?, ":dataNode" }), "dataGroup");
        }
        f.new_groups.clearRetainingCapacity();
    }

    /// The datasets element, created when the form has none.
    fn ensureDatasets(f: *Form) Error!*xml.Node {
        if (f.datasets) |ds| return ds;
        const text = "<xfa:datasets xmlns:xfa=\"" ++ ns_datasets ++ "\"></xfa:datasets>";
        if (f.xdp) |x| {
            const root = x.root() orelse return error.InvalidXfa;
            const fresh = (try xml.parse(f.a, text)).root().?;
            try root.insertChild(f.a, insertionIndex(root), fresh);
            f.datasets = fresh;
        } else {
            const d = try xml.parse(f.a, text);
            f.ds_doc = d;
            f.datasets = d.root().?;
        }
        f.changed = true;
        return f.datasets.?;
    }

    fn setValue(f: *Form, d: *DNode, v: XValue) Error!void {
        const existed = d.el != null;
        const el = try f.materialize(d);
        switch (v) {
            .one => |s| {
                if (existed and !el.hasElementChildren() and std.mem.eql(u8, try el.textContent(f.a), s)) return;
                try el.setText(f.a, s);
            },
            .many => |list| {
                el.children.clearRetainingCapacity();
                const pfx = el.prefix();
                const vname = if (pfx.len > 0) try std.mem.concat(f.a, u8, &.{ pfx, ":value" }) else "value";
                for (list) |s| {
                    const c = try xml.createElement(f.a, vname);
                    try el.appendChild(f.a, c);
                    try c.setText(f.a, s);
                }
            },
        }
        f.changed = true;
    }

    /// Write the datasets packet back into the document.
    fn save(f: *Form) Error!void {
        if (!f.changed) return;
        try f.markGroups();
        const da = f.doc.allocator();
        switch (f.src) {
            .single => |s| try s.setDecoded(da, try da.dupe(u8, try f.xdp.?.toBytes(f.a))),
            .packets => |arr| {
                const bytes = try da.dupe(u8, try f.ds_doc.?.toBytes(f.a));
                if (f.ds_stream) |s| {
                    try s.setDecoded(da, bytes);
                } else {
                    const ref = try f.doc.addStream(null, bytes);
                    const at = try datasetsSlot(f.doc, arr);
                    try arr.insertSlice(da, at, &.{ Object.str("datasets"), .{ .ref = ref } });
                }
            },
        }
        f.changed = false;
    }

    /// The current value of a field: its data, or the template default.
    fn current(f: *Form, inst: *const Inst) ![]const []const u8 {
        if (inst.data) |d| if (d.el) |el| {
            var vals: std.ArrayList([]const u8) = .empty;
            if (el.hasElementChildren()) {
                for (el.children.items) |c| if (c.is(null, "value")) try vals.append(f.a, try c.textContent(f.a));
                if (vals.items.len > 0) return vals.toOwnedSlice(f.a);
            }
            try vals.append(f.a, try el.textContent(f.a));
            return vals.toOwnedSlice(f.a);
        };
        if (inst.t.default) |v| return f.a.dupe([]const u8, &.{v});
        return &.{};
    }
};

fn mapXml(err: xml.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidXml => error.InvalidXfa,
    };
}

/// A data value or (with element children other than `<value>` or XHTML)
/// a data group; nodes still to be created fit either.
fn kindFits(d: *const DNode, value: bool) bool {
    const el = d.el orelse return true;
    if (el.attrLocal("dataNode")) |kind| {
        if (std.mem.eql(u8, kind, "dataGroup")) return !value;
        if (std.mem.eql(u8, kind, "dataValue")) return value;
    }
    if (value) {
        for (el.children.items) |c| if (c.kind == .element) {
            if (std.mem.eql(u8, c.ns, xml.ns_xhtml) or c.is(null, "value")) continue;
            return false;
        };
        return true;
    }
    for (el.children.items) |c| if (c.kind == .text or c.kind == .cdata) {
        if (std.mem.trim(u8, c.text, " \t\r\n").len > 0) return false;
    };
    return true;
}

fn findDescendant(d: *DNode, name: []const u8, depth: usize) ?*DNode {
    if (depth > max_depth) return null;
    for (d.children.items) |c| if (std.mem.eql(u8, c.name, name)) return c;
    for (d.children.items) |c| if (findDescendant(c, name, depth + 1)) |x| return x;
    return null;
}

/// Where a new packet element goes in an XDP root: before the elements
/// Designer writes after the datasets, else after the last element.
fn insertionIndex(root: *const xml.Node) usize {
    var after_last: usize = root.children.items.len;
    for (root.children.items, 0..) |c, i| {
        if (c.kind != .element) continue;
        for ([_][]const u8{ "xmpmeta", "xfdf", "form" }) |later| if (c.is(null, later)) return i;
        after_last = i + 1;
    }
    return after_last;
}

const Step = struct { base: []const u8, index: usize };

fn stepName(step: []const u8) Step {
    const open = std.mem.indexOfScalar(u8, step, '[') orelse return .{ .base = step, .index = 0 };
    const close = std.mem.indexOfScalarPos(u8, step, open, ']') orelse return .{ .base = step[0..open], .index = 0 };
    return .{ .base = step[0..open], .index = std.fmt.parseInt(usize, step[open + 1 .. close], 10) catch 0 };
}

// Values

const XValue = union(enum) {
    one: []const u8,
    /// Several selections of a multi-select list, one `<value>` each.
    many: []const []const u8,
};

fn eqlFold(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// What a fill value becomes in the data: the on/off values of check
/// boxes and radio groups, the save values of choice lists, anything else
/// as given.
fn xfaValue(a: Allocator, t: *const TNode, fv: FieldValue) !XValue {
    const v = fv.value;
    if (t.kind == .excl_group) {
        if (fv.checked) |on| {
            if (!on) return .{ .one = "" };
            if (t.items.len == 1) return .{ .one = t.items[0] };
        }
        for (t.items) |on| if (std.mem.eql(u8, on, v)) return .{ .one = on };
        for (t.save, 0..) |caption, i| if (caption.len > 0 and eqlFold(caption, v)) return .{ .one = t.items[i] };
        for (t.items) |on| if (eqlFold(on, v)) return .{ .one = on };
        if (forms.isFalsy(v) or eqlFold(v, "off")) return .{ .one = "" };
        if (forms.isTruthy(v) and t.items.len == 1) return .{ .one = t.items[0] };
        return .{ .one = v };
    }
    switch (t.ui) {
        .check => {
            const on = t.onValue();
            const off = t.offValue();
            if (fv.checked) |c| return .{ .one = if (c) on else off };
            if (std.mem.eql(u8, v, on) or std.mem.eql(u8, v, off)) return .{ .one = v };
            if (t.items.len > 2 and std.mem.eql(u8, v, t.items[2])) return .{ .one = v };
            if (forms.isFalsy(v) or eqlFold(v, "off")) return .{ .one = off };
            if (forms.isTruthy(v)) return .{ .one = on };
            return .{ .one = v };
        },
        .choice => {
            const wanted: []const []const u8 = if (fv.values.len > 0) fv.values else &.{v};
            const out = try a.alloc([]const u8, wanted.len);
            for (wanted, out) |w, *o| {
                o.* = w;
                var found = false;
                for (t.save) |s| if (std.mem.eql(u8, s, w)) {
                    found = true;
                };
                if (!found) for (t.items, 0..) |display, i| if (std.mem.eql(u8, display, w)) {
                    if (i < t.save.len) o.* = t.save[i];
                    break;
                };
            }
            // One selection is a plain value, which every XFA processor
            // binds; only several need the `<value>` list.
            if (t.multi_select and out.len > 1) return .{ .many = out };
            return .{ .one = if (out.len > 0) out[0] else "" };
        },
        else => return .{ .one = if (fv.values.len > 0) try std.mem.join(a, "\n", fv.values) else v },
    }
}

// Filling

pub const Entry = struct {
    value: FieldValue,
    /// The name matched an AcroForm field (of a hybrid form).
    acroform: bool = false,
};

pub const FillResult = struct {
    /// Values written into the data.
    written: usize = 0,
    /// Entries that matched an XFA field but no AcroForm field.
    xfa_only: usize = 0,
    /// Entries that matched no field at all (AcroForm entries never do).
    unknown: []const []const u8 = &.{},
    /// XFA fields that hold no value (buttons, signatures).
    skipped: []const []const u8 = &.{},
};

/// Write values into the XFA data. Entries that matched an AcroForm field
/// are written even when the template does not know them (by name path).
/// Name lists in the result are allocated from the document arena.
pub fn fill(doc: *Document, gpa: Allocator, entries: []const Entry) Error!FillResult {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const da = doc.allocator();
    var res: FillResult = .{};
    var unknown: std.ArrayList([]const u8) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    const f = (try Form.load(doc, a)) orelse {
        for (entries) |e| if (!e.acroform) try unknown.append(da, e.value.name);
        res.unknown = try unknown.toOwnedSlice(da);
        return res;
    };
    try f.bind();
    for (entries) |e| {
        const name = e.value.name;
        if (try f.lookup(name)) |inst| {
            if (!inst.t.holdsValue()) {
                if (!e.acroform) try skipped.append(da, name);
                continue;
            }
            if (!e.acroform) res.xfa_only += 1;
            // Fields bound to no data (match="none") keep their value in
            // the form only.
            const d = inst.data orelse continue;
            try f.setValue(d, try xfaValue(a, inst.t, e.value));
            res.written += 1;
        } else if (e.acroform) {
            const d = (try f.pathNode(name)) orelse continue;
            const v = e.value;
            try f.setValue(d, .{ .one = if (v.values.len > 0) try std.mem.join(a, "\n", v.values) else v.value });
            res.written += 1;
        } else try unknown.append(da, name);
    }
    try f.save();
    res.unknown = try unknown.toOwnedSlice(da);
    res.skipped = try skipped.toOwnedSlice(da);
    return res;
}

// Listing

/// The fields of the XFA form, named by SOM path, with their current
/// values. Memory belongs to the document arena. Empty without XFA.
pub fn listFields(doc: *Document, gpa: Allocator) Error![]forms.Field {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const da = doc.allocator();
    const f = (try Form.load(doc, a)) orelse return &.{};
    try f.bind();
    var out: std.ArrayList(forms.Field) = .empty;
    for (f.insts.items) |inst| {
        const t = inst.t;
        var fld: forms.Field = .{ .name = try da.dupe(u8, inst.som) };
        if (t.tooltip) |s| fld.alt_name = try da.dupe(u8, s);
        if (t.kind == .excl_group) {
            fld.kind = .radio;
            fld.flags = forms.ff_radio | forms.ff_no_toggle_to_off;
            fld.states = try dupeAll(da, t.items);
        } else switch (t.ui) {
            .check => {
                fld.kind = .checkbox;
                fld.states = try dupeAll(da, &.{t.onValue()});
            },
            .choice => {
                fld.kind = if (t.list_box) .list else .combo;
                if (t.multi_select) fld.flags |= forms.ff_multi_select;
                if (!t.list_box) fld.flags |= forms.ff_combo;
                if (t.editable) fld.flags |= forms.ff_edit;
                const opts = try da.alloc(forms.Option, t.items.len);
                for (t.items, opts, 0..) |display, *o, i| o.* = .{
                    .export_value = try da.dupe(u8, if (i < t.save.len) t.save[i] else display),
                    .display = try da.dupe(u8, display),
                };
                fld.options = opts;
            },
            .signature => fld.kind = .signature,
            .button => {
                fld.kind = .pushbutton;
                fld.flags = forms.ff_pushbutton;
            },
            .password => {
                fld.kind = .text;
                fld.flags = forms.ff_password;
            },
            else => {
                fld.kind = .text;
                if (t.multi_line) fld.flags = forms.ff_multiline;
            },
        }
        fld.type_name = switch (fld.kind) {
            .text => "Text",
            .checkbox, .radio, .pushbutton => "Button",
            .combo, .list => "Choice",
            .signature => "Signature",
            .unknown => "",
        };
        fld.max_len = t.max_chars;
        fld.values = try dupeAll(da, try f.current(inst));
        if (fld.values.len > 0) fld.value = fld.values[0];
        if (t.default) |d| fld.default_value = try da.dupe(u8, d);
        try out.append(da, fld);
    }
    return out.toOwnedSlice(da);
}

fn dupeAll(a: Allocator, list: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |s, *o| o.* = try a.dupe(u8, s);
    return out;
}

// Import and export

/// The form data as an XML document (the datasets packet), or with `xdp`
/// every packet as one XDP document. gpa-owned; error.NoXfa without XFA.
pub fn exportXml(doc: *Document, gpa: Allocator, xdp: bool) Error![]u8 {
    const src = (try source(doc)) orelse return error.NoXfa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    switch (src) {
        .single => |s| {
            const bytes = try doc.decodeStream(s);
            if (xdp) return gpa.dupe(u8, bytes);
            const d = xml.parse(a, bytes) catch |err| return mapXml(err);
            const ds = (d.root() orelse return error.InvalidXfa).child("datasets") orelse return emptyDatasets(gpa);
            return standalone(gpa, a, ds, true);
        },
        .packets => |arr| {
            if (!xdp) {
                const s = (try packetStream(doc, arr, "datasets")) orelse return emptyDatasets(gpa);
                return gpa.dupe(u8, try doc.decodeStream(s));
            }
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            var i: usize = 1;
            while (i < arr.items.len) : (i += 2) {
                const s = (try doc.resolve(arr.items[i])).asStream() orelse continue;
                try out.appendSlice(gpa, try doc.decodeStream(s));
            }
            return out.toOwnedSlice(gpa);
        },
    }
}

fn emptyDatasets(gpa: Allocator) ![]u8 {
    return gpa.dupe(u8, "<xfa:datasets xmlns:xfa=\"" ++ ns_datasets ++ "\"><xfa:data/></xfa:datasets>\n");
}

/// An element as UTF-8 text of its own, declaring its prefix if an
/// ancestor did; `with_decl` adds an XML declaration and a final newline.
fn standalone(gpa: Allocator, a: Allocator, el: *xml.Node, with_decl: bool) ![]u8 {
    const pfx = el.prefix();
    if (pfx.len > 0) {
        const decl = try std.mem.concat(a, u8, &.{ "xmlns:", pfx });
        if (el.attr(decl) == null) try el.setAttr(a, decl, el.ns);
    } else if (el.ns.len > 0 and el.attr("xmlns") == null) try el.setAttr(a, "xmlns", el.ns);
    var aw: Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    if (with_decl) w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n") catch return error.OutOfMemory;
    xml.writeNode(w, el) catch return error.OutOfMemory;
    if (with_decl) w.writeByte('\n') catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

pub const ImportResult = struct {
    /// AcroForm fields set from the new data (hybrid forms).
    synced: usize = 0,
};

/// Replace the form data with an XML document: a datasets packet, an XDP
/// document holding one, an `xfa:data` element, or a bare data record
/// (what Acrobat exports). The AcroForm fields of a hybrid form are then
/// set to the values their XFA fields show.
pub fn importXml(doc: *Document, gpa: Allocator, bytes: []const u8) Error!ImportResult {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const f = (try Form.load(doc, a)) orelse return error.NoXfa;
    const in = xml.parse(a, bytes) catch |err| return mapXml(err);
    const root = in.root() orelse return error.InvalidXfa;

    // The new datasets packet, as a document of its own.
    var packet: *xml.Document = undefined;
    if (root.is(null, "datasets")) {
        packet = in;
    } else if (root.is(null, "xdp")) {
        const ds = root.child("datasets") orelse return error.InvalidXfa;
        packet = xml.parse(a, try standalone(a, a, ds, true)) catch |err| return mapXml(err);
    } else {
        var aw: Writer.Allocating = .init(a);
        const w = &aw.writer;
        w.writeAll("<xfa:datasets xmlns:xfa=\"" ++ ns_datasets ++ "\">") catch return error.OutOfMemory;
        if (!root.is(null, "data")) w.writeAll("<xfa:data>") catch return error.OutOfMemory;
        w.writeAll(try standalone(a, a, root, false)) catch return error.OutOfMemory;
        if (!root.is(null, "data")) w.writeAll("</xfa:data>") catch return error.OutOfMemory;
        w.writeAll("</xfa:datasets>\n") catch return error.OutOfMemory;
        packet = xml.parse(a, aw.written()) catch |err| return mapXml(err);
    }

    switch (f.src) {
        .single => {
            const xroot = f.xdp.?.root() orelse return error.InvalidXfa;
            const fresh = packet.root().?;
            if (f.datasets) |old| {
                const i = xroot.indexOf(old).?;
                xroot.children.items[i] = fresh;
                fresh.parent = xroot;
            } else try xroot.insertChild(a, insertionIndex(xroot), fresh);
        },
        .packets => f.ds_doc = packet,
    }
    f.changed = true;
    try f.save();
    return .{ .synced = try syncAcroForm(doc, gpa) };
}

/// Set the AcroForm fields of a hybrid form to the values in the XFA
/// data (fields whose data node exists). Returns how many were set.
fn syncAcroForm(doc: *Document, gpa: Allocator) Error!usize {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const acro = forms.listFields(doc, gpa) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidXfa,
    };
    if (acro.len == 0) return 0;
    const f = (try Form.load(doc, a)) orelse return 0;
    try f.bind();
    var values: std.ArrayList(FieldValue) = .empty;
    for (acro) |fld| {
        const inst = f.by_som.get(fld.name) orelse continue;
        const d = inst.data orelse continue;
        if (d.el == null) continue;
        const vals = try f.current(inst);
        const v: []const u8 = if (vals.len > 0) vals[0] else "";
        var fv: FieldValue = .{ .name = fld.name, .value = v };
        const t = inst.t;
        if (t.kind == .excl_group) {
            // The AcroForm states correspond to the group's members in order.
            var state: []const u8 = "Off";
            for (fld.states) |s| if (std.mem.eql(u8, s, v)) {
                state = s;
            };
            if (std.mem.eql(u8, state, "Off")) for (t.items, 0..) |on, i| {
                if (v.len > 0 and std.mem.eql(u8, on, v) and i < fld.states.len) state = fld.states[i];
            };
            fv.value = state;
        } else if (t.ui == .check) {
            fv.checked = std.mem.eql(u8, v, t.onValue());
        } else if (t.ui == .choice and t.multi_select) {
            fv.values = vals;
        }
        try values.append(a, fv);
    }
    const report = forms.setValues(doc, gpa, values.items, .{ .update_xfa = false }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidXfa,
    };
    return report.filled;
}

// Tests

const testing = std.testing;

/// A one-page document whose AcroForm has no fields and the given /XFA:
/// one stream (`packets` with one entry), or (name, stream) pairs.
fn testDoc(gpa: Allocator, packets: []const [2][]const u8) !*Document {
    const doc = try Document.create(gpa);
    errdefer doc.deinit();
    const a = doc.allocator();
    const page = try Object.newDict(a);
    try page.dict.put(a, "MediaBox", try Object.rect(a, .{ 0, 0, 200, 200 }));
    try doc.setPages(&.{try doc.add(page)});
    const af = try obj.Dict.create(a);
    try af.put(a, "Fields", try Object.newArray(a, &.{}));
    if (packets.len == 1) {
        try af.put(a, "XFA", .{ .ref = try doc.addStream(null, packets[0][1]) });
    } else {
        var arr: std.ArrayList(Object) = .empty;
        for (packets) |p| {
            try arr.append(a, Object.str(p[0]));
            try arr.append(a, .{ .ref = try doc.addStream(null, p[1]) });
        }
        try af.put(a, "XFA", try Object.newArray(a, arr.items));
    }
    try (try doc.catalog()).put(a, "AcroForm", .{ .dict = af });
    return doc;
}

const test_template =
    \\<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/">
    \\ <subform name="form1" layout="tb">
    \\  <pageSet><pageArea name="Page1"><field name="Header"><bind match="global"/></field></pageArea></pageSet>
    \\  <subform name="P1">
    \\   <field name="Name"><ui><textEdit/></ui><value><text>Default</text></value></field>
    \\   <subform>
    \\    <field name="City"/>
    \\    <field name="Name"/>
    \\   </subform>
    \\   <field name="Agree"><ui><checkButton/></ui><items><integer>1</integer><integer>0</integer></items></field>
    \\   <exclGroup name="Color">
    \\    <field><ui><checkButton shape="round"/></ui><caption><value><text>Red</text></value></caption><items><text>red</text></items></field>
    \\    <field><ui><checkButton shape="round"/></ui><caption><value><text>Blue</text></value></caption><items><text>blue</text></items></field>
    \\   </exclGroup>
    \\   <field name="Country"><ui><choiceList/></ui>
    \\    <items><text>Kenya</text><text>Tanzania</text></items>
    \\    <items save="1" presence="hidden"><text>KE</text><text>TZ</text></items></field>
    \\   <field name="Langs"><ui><choiceList open="multiSelect"/></ui><items><text>en</text><text>sw</text></items></field>
    \\   <field name="Born"><ui><dateTimeEdit/></ui><value><date/></value></field>
    \\   <field name="Internal"><bind match="none"/></field>
    \\   <field name="Email"><bind match="dataRef" ref="$.Contact.Email"/></field>
    \\   <field name="Ref"><bind match="dataRef" ref="$record.Meta.Ref"/></field>
    \\   <field name="Submit"><ui><button/></ui></field>
    \\  </subform>
    \\  <subform name="Item"><occur min="0" max="-1" initial="2"/><field name="Qty"><ui><numericEdit/></ui></field></subform>
    \\  <subform name="Skip"><bind match="none"/><field name="Inner"/></subform>
    \\ </subform>
    \\</template>
;

const preamble = "<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\">";
const postamble = "</xdp:xdp>";

fn datasetsOf(doc: *Document, gpa: Allocator) ![]u8 {
    return exportXml(doc, gpa, false);
}

test "fill creates the datasets packet and binds as XFA does" {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, &.{ .{ "preamble", preamble }, .{ "template", test_template }, .{ "postamble", postamble } });
    defer doc.deinit();
    const vals = [_]Entry{
        .{ .value = .{ .name = "form1[0].P1[0].Name[0]", .value = "Ann & Bo" }, .acroform = true },
        .{ .value = .{ .name = "form1.P1.#subform.City", .value = "Mombasa" } },
        .{ .value = .{ .name = "form1[0].P1[0].#subform[0].Name[0]", .value = "Second" } },
        .{ .value = .{ .name = "form1[0].P1[0].Agree[0]", .value = "Yes" } },
        .{ .value = .{ .name = "form1[0].P1[0].Color[0]", .value = "Blue" } },
        .{ .value = .{ .name = "form1[0].P1[0].Country[0]", .value = "Tanzania" } },
        .{ .value = .{ .name = "form1[0].P1[0].Langs[0]", .values = &.{ "en", "sw" } } },
        .{ .value = .{ .name = "form1[0].P1[0].Born[0]", .value = "2001-02-03" } },
        .{ .value = .{ .name = "form1[0].P1[0].Internal[0]", .value = "hidden" } },
        .{ .value = .{ .name = "form1[0].P1[0].Email[0]", .value = "a@b.c" } },
        .{ .value = .{ .name = "form1[0].P1[0].Ref[0]", .value = "R-1" } },
        .{ .value = .{ .name = "form1[0].Item[1].Qty[0]", .value = "7" } },
        .{ .value = .{ .name = "form1[0].Skip[0].Inner[0]", .value = "in" } },
        .{ .value = .{ .name = "form1[0].#pageSet[0].Page1[0].Header[0]", .value = "H" } },
        .{ .value = .{ .name = "form1[0].P1[0].Submit[0]", .value = "x" } },
        .{ .value = .{ .name = "nope", .value = "x" } },
    };
    const res = try fill(doc, gpa, &vals);
    try testing.expectEqual(@as(usize, 13), res.written);
    try testing.expectEqual(@as(usize, 13), res.xfa_only);
    try testing.expectEqual(@as(usize, 1), res.unknown.len);
    try testing.expectEqualStrings("nope", res.unknown[0]);
    try testing.expectEqualStrings("form1[0].P1[0].Submit[0]", res.skipped[0]);

    // The packet goes before the postamble; the others are untouched.
    const arr = (try doc.getArray((try doc.getDict(try doc.catalog(), "AcroForm")).?, "XFA")).?;
    try testing.expectEqual(@as(usize, 8), arr.items.len);
    try testing.expectEqualStrings("datasets", arr.items[4].asString().?);
    try testing.expectEqualStrings(postamble, try doc.decodeStream((try doc.resolve(arr.items[7])).asStream().?));

    const ds = try datasetsOf(doc, gpa);
    defer gpa.free(ds);
    try testing.expectEqualStrings(
        "<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data><form1><Header>H</Header>" ++
            "<P1><Name>Ann &amp; Bo</Name><City>Mombasa</City><Name>Second</Name><Agree>1</Agree><Color>blue</Color>" ++
            "<Country>TZ</Country><Langs><value>en</value><value>sw</value></Langs><Born>2001-02-03</Born>" ++
            "<Contact><Email>a@b.c</Email></Contact></P1><Meta><Ref>R-1</Ref></Meta><Item xfa:dataNode=\"dataGroup\"/>" ++
            "<Item><Qty>7</Qty></Item><Inner>in</Inner></form1></xfa:data></xfa:datasets>",
        ds,
    );

    // Listing reads the values back.
    const fields = try listFields(doc, gpa);
    var by: std.StringHashMapUnmanaged(forms.Field) = .empty;
    defer by.deinit(gpa);
    for (fields) |fl| try by.put(gpa, fl.name, fl);
    try testing.expectEqualStrings("Ann & Bo", by.get("form1[0].P1[0].Name[0]").?.value.?);
    try testing.expectEqual(forms.Kind.radio, by.get("form1[0].P1[0].Color[0]").?.kind);
    try testing.expectEqualStrings("blue", by.get("form1[0].P1[0].Color[0]").?.value.?);
    try testing.expectEqual(forms.Kind.combo, by.get("form1[0].P1[0].Country[0]").?.kind);
    try testing.expectEqualStrings("TZ", by.get("form1[0].P1[0].Country[0]").?.options[1].export_value);
    try testing.expectEqual(@as(usize, 2), by.get("form1[0].P1[0].Langs[0]").?.values.len);
    try testing.expectEqualStrings("Mombasa", by.get("form1[0].P1[0].#subform[0].City[0]").?.value.?);
    try testing.expectEqual(@as(?[]const u8, null), by.get("form1[0].Item[0].Qty[0]").?.value);
    try testing.expectEqualStrings("7", by.get("form1[0].Item[1].Qty[0]").?.value.?);
    try testing.expect(by.get("form1[0].P1[0].Internal[0]") != null);
}

test "existing data is updated in place and the rest kept" {
    const gpa = testing.allocator;
    const xdp =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<xdp:xdp xmlns:xdp="http://ns.adobe.com/xdp/">
        \\<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><subform name="form1">
        \\ <subform name="P1"><field name="Name"/><field name="Agree"><ui><checkButton/></ui><items><text>Y</text><text>N</text></items></field></subform>
        \\ <subform name="Item"><occur max="-1"/><field name="Qty"/></subform>
        \\</subform></template>
        \\<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
        \\  <xfa:data>
        \\    <form1 xmlns:x="urn:x"><!-- kept -->
        \\      <P1><Name>Old</Name>  <Agree>Y</Agree><Extra a='1'>keep</Extra></P1>
        \\      <Item><Qty>1</Qty></Item><Item><Qty>2</Qty></Item>
        \\    </form1>
        \\  </xfa:data>
        \\</xfa:datasets>
        \\<form xmlns="http://www.xfa.org/schema/xfa-form/2.8/" checksum="abc"/>
        \\</xdp:xdp>
    ;
    const doc = try testDoc(gpa, &.{.{ "", xdp }});
    defer doc.deinit();
    const res = try fill(doc, gpa, &.{
        .{ .value = .{ .name = "form1[0].P1[0].Name[0]", .value = "New" }, .acroform = true },
        .{ .value = .{ .name = "form1[0].P1[0].Agree[0]", .value = "Off" }, .acroform = true },
        .{ .value = .{ .name = "form1[0].Item[1].Qty[0]", .value = "5" } },
    });
    try testing.expectEqual(@as(usize, 3), res.written);
    const whole = try exportXml(doc, gpa, true);
    defer gpa.free(whole);
    const want = try std.mem.replaceOwned(u8, gpa, xdp, "<Name>Old</Name>  <Agree>Y</Agree>", "<Name>New</Name>  <Agree>N</Agree>");
    defer gpa.free(want);
    const want2 = try std.mem.replaceOwned(u8, gpa, want, "<Qty>2</Qty>", "<Qty>5</Qty>");
    defer gpa.free(want2);
    try testing.expectEqualStrings(want2, whole);

    // Unchanged values leave the stream alone.
    const s = (try doc.resolve((try doc.getDict(try doc.catalog(), "AcroForm")).?.get("XFA").?)).asStream().?;
    const before = s.data.ptr;
    _ = try fill(doc, gpa, &.{.{ .value = .{ .name = "form1[0].P1[0].Name[0]", .value = "New" } }});
    try testing.expectEqual(before, s.data.ptr);
}

test "name path fallback without a template, and a single stream without datasets" {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, &.{.{ "", "<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\">\n<config/>\n<xmpmeta/>\n</xdp:xdp>" }});
    defer doc.deinit();
    const res = try fill(doc, gpa, &.{
        .{ .value = .{ .name = "form1[0].#subform[0].Name[0]", .value = "A" }, .acroform = true },
        .{ .value = .{ .name = "form1[0].Sub[0].Name[1]", .value = "B" }, .acroform = true },
        .{ .value = .{ .name = "other", .value = "C" } },
    });
    try testing.expectEqual(@as(usize, 2), res.written);
    try testing.expectEqual(@as(usize, 1), res.unknown.len);
    const whole = try exportXml(doc, gpa, true);
    defer gpa.free(whole);
    try testing.expectEqualStrings("<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\">\n<config/>\n" ++
        "<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data><form1><Name>A</Name>" ++
        "<Sub><Name/><Name>B</Name></Sub></form1></xfa:data></xfa:datasets><xmpmeta/>\n</xdp:xdp>", whole);
}

test "import replaces the data" {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, &.{ .{ "preamble", preamble }, .{ "template", test_template }, .{ "datasets", "<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data><form1><P1><Name>Old</Name></P1></form1></xfa:data></xfa:datasets>" }, .{ "postamble", postamble } });
    defer doc.deinit();
    _ = try importXml(doc, gpa, "<?xml version=\"1.0\"?>\n<form1><P1><Name>Imported</Name><Agree>1</Agree></P1></form1>");
    const fields = try listFields(doc, gpa);
    try testing.expectEqualStrings("Imported", fields[1].value.?);
    const ds = try datasetsOf(doc, gpa);
    defer gpa.free(ds);
    try testing.expectEqualStrings("<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data><form1><P1><Name>Imported</Name><Agree>1</Agree></P1></form1></xfa:data></xfa:datasets>\n", ds);
    try testing.expectError(error.InvalidXfa, importXml(doc, gpa, "<a>"));
}

test "dataRef paths" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try a.create(DNode);
    data.* = .{ .name = "data", .is_data = true };
    var f: Form = .{ .a = a, .doc = undefined, .src = undefined, .data = data };
    const rec = try f.virtualChild(data, "form1");
    f.record = rec;
    const scope = try f.virtualChild(rec, "P1");
    const x = (try f.resolveRef("$.a[2].b", scope, 0)).?;
    try testing.expectEqualStrings("b", x.name);
    try testing.expectEqual(@as(usize, 3), scope.children.items.len);
    try testing.expect((try f.resolveRef("$record.P1.a[2].b", scope, 0)).? == x);
    try testing.expect((try f.resolveRef("$data.form1.P1", scope, 0)).? == scope);
    try testing.expect((try f.resolveRef("$..b", rec, 0)).? == x);
    try testing.expect((try f.resolveRef("a[*]", scope, 1)).? == scope.children.items[1]);
    try testing.expectEqual(@as(?*DNode, null), try f.resolveRef("!data.x", scope, 0));
    try testing.expectEqual(@as(?*DNode, null), try f.resolveRef("$.a[x]", scope, 0));
}

/// The decoded packets of an /XFA array, as (name, bytes) pairs.
fn packetsOf(doc: *Document, a: Allocator) ![]const [2][]const u8 {
    const arr = (try source(doc)).?.packets;
    var out: std.ArrayList([2][]const u8) = .empty;
    var i: usize = 0;
    while (i + 1 < arr.items.len) : (i += 2) {
        const s = (try doc.resolve(arr.items[i + 1])).asStream().?;
        try out.append(a, .{ (try packetName(doc, arr.items[i])).?, try a.dupe(u8, try doc.decodeStream(s)) });
    }
    return out.toOwnedSlice(a);
}

fn openFixture(gpa: Allocator, name: []const u8) !*Document {
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/xfa", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    const bytes = dir.readFileAlloc(io, name, gpa, .unlimited) catch return error.SkipZigTest;
    defer gpa.free(bytes);
    return Document.open(gpa, bytes, .{});
}

/// Save and reopen, so the checks see what a reader of the file sees.
fn roundTrip(doc: *Document, gpa: Allocator) !*Document {
    const bytes = try @import("writer.zig").saveToBytes(doc, gpa, .{});
    defer gpa.free(bytes);
    return Document.open(gpa, bytes, .{});
}

test "hybrid fixture (tests/fixtures/xfa)" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try openFixture(gpa, "hybrid.pdf");
    defer doc.deinit();
    try testing.expect(!try isXfaOnly(doc));
    const before = try packetsOf(doc, a);

    const p = "form1[0].Page1[0].";
    const values = [_]FieldValue{
        .{ .name = p ++ "Name[0]", .value = "Ada <Lovelace>" },
        .{ .name = p ++ "Address[0].Street[0]", .value = "12 Square" },
        .{ .name = p ++ "Address[0].#subform[0].City[0]", .value = "London" },
        .{ .name = p ++ "Agree[0]", .value = "", .checked = true },
        .{ .name = p ++ "Color[0]", .value = "blue" },
        .{ .name = p ++ "Country[0]", .value = "Uganda" },
        .{ .name = p ++ "BirthDate[0]", .value = "1815-12-10" },
        .{ .name = p ++ "Notes[0]", .value = "not in the data" },
        .{ .name = p ++ "Email[0]", .value = "ada@example.org" },
    };
    const report = try forms.setValues(doc, gpa, &values, .{});
    try testing.expect(report.xfa_updated);
    try testing.expectEqual(@as(usize, 0), report.unknown.len);

    const saved = try roundTrip(doc, gpa);
    defer saved.deinit();
    const after = try packetsOf(saved, a);
    try testing.expectEqual(before.len, after.len);
    for (before, after) |b, n| {
        try testing.expectEqualStrings(b[0], n[0]);
        if (std.mem.eql(u8, b[0], "datasets")) continue;
        try testing.expectEqualStrings(b[1], n[1]);
    }
    const ds = try exportXml(saved, gpa, false);
    defer gpa.free(ds);
    try testing.expectEqualStrings(
        \\<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
        \\<xfa:data>
        \\<form1><Page1><Name>Ada &lt;Lovelace&gt;</Name><Address xfa:dataNode="dataGroup"><Street>12 Square</Street><City>London</City></Address><Agree>1</Agree><Color>blue</Color><Country>UG</Country><BirthDate>1815-12-10</BirthDate><Contact><Email>ada@example.org</Email></Contact></Page1></form1>
        \\</xfa:data>
        \\</xfa:datasets>
    , ds);

    // The AcroForm fields carry the same values.
    const acro = try forms.listFields(saved, gpa);
    for (acro) |f| {
        if (std.mem.endsWith(u8, f.name, ".Country[0]")) try testing.expectEqualStrings("UG", f.value.?);
        if (std.mem.endsWith(u8, f.name, ".Color[0]")) try testing.expectEqualStrings("blue", f.value.?);
        if (std.mem.endsWith(u8, f.name, ".Notes[0]")) try testing.expectEqualStrings("not in the data", f.value.?);
    }

    // Importing data sets the AcroForm fields to match.
    const res = try importXml(saved, gpa, "<form1><Page1><Name>Imported</Name><Agree>0</Agree><Color>red</Color></Page1></form1>");
    try testing.expectEqual(@as(usize, 3), res.synced);
    for (try forms.listFields(saved, gpa)) |f| {
        if (std.mem.endsWith(u8, f.name, ".Name[0]")) try testing.expectEqualStrings("Imported", f.value.?);
        if (std.mem.endsWith(u8, f.name, ".Agree[0]")) try testing.expectEqualStrings("Off", f.value.?);
        if (std.mem.endsWith(u8, f.name, ".Color[0]")) try testing.expectEqualStrings("red", f.value.?);
    }

    // drop_xfa still removes the XFA.
    _ = try forms.setValues(saved, gpa, &.{.{ .name = p ++ "Name[0]", .value = "Ada" }}, .{ .drop_xfa = true });
    try testing.expect(!try hasXfa(saved));
}

test "dynamic fixture (tests/fixtures/xfa)" {
    const gpa = testing.allocator;
    const doc = try openFixture(gpa, "dynamic.pdf");
    defer doc.deinit();
    try testing.expect(try isXfaOnly(doc));
    const names = [_][]const u8{
        "form1[0].Applicant[0].FullName[0]",
        "form1[0].Applicant[0].Age[0]",
        "form1[0].Applicant[0].Member[0]",
        "form1[0].Applicant[0].Plan[0]",
        "form1[0].Applicant[0].Languages[0]",
        "form1[0].Items[0].Item[0].Description[0]",
        "form1[0].Items[0].Item[0].Quantity[0]",
        "form1[0].Items[0].Item[1].Description[0]",
        "form1[0].Items[0].Item[1].Quantity[0]",
    };
    const listed = try listFields(doc, gpa);
    try testing.expectEqual(names.len, listed.len);
    for (names, listed) |n, f| try testing.expectEqualStrings(n, f.name);
    try testing.expect(listed[3].kind == .radio);
    try testing.expectEqual(@as(usize, 2), listed[3].states.len);

    const values = [_]FieldValue{
        .{ .name = "form1.Applicant.FullName", .value = "Grace" },
        .{ .name = "form1[0].Applicant[0].Member[0]", .value = "Yes" },
        .{ .name = "form1[0].Applicant[0].Plan[0]", .value = "Premium" },
        .{ .name = "form1[0].Applicant[0].Languages[0]", .value = "", .values = &.{ "English", "French" } },
        .{ .name = "form1[0].Items[0].Item[1].Quantity[0]", .value = "12" },
        .{ .name = "form1[0].Nope[0]", .value = "x" },
    };
    const report = try forms.setValues(doc, gpa, &values, .{});
    try testing.expectEqual(@as(usize, 5), report.filled);
    try testing.expectEqual(@as(usize, 1), report.unknown.len);
    const saved = try roundTrip(doc, gpa);
    defer saved.deinit();
    try testing.expect(try isXfaOnly(saved));
    const ds = try exportXml(saved, gpa, false);
    defer gpa.free(ds);
    try testing.expectEqualStrings("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
        "<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data><form1><Applicant>" ++
        "<FullName>Grace</FullName><Member>1</Member><Plan>premium</Plan><Languages><value>English</value><value>French</value></Languages>" ++
        "</Applicant><Items><Item xfa:dataNode=\"dataGroup\"/><Item><Quantity>12</Quantity></Item></Items></form1></xfa:data></xfa:datasets>\n", ds);
    const filled = try listFields(saved, gpa);
    try testing.expectEqualStrings("Grace", filled[0].value.?);
    try testing.expectEqualStrings("premium", filled[3].value.?);
    try testing.expectEqual(@as(usize, 2), filled[4].values.len);
    try testing.expectEqualStrings("12", filled[8].value.?);
}
