//! Form field authoring: create AcroForm fields with appearance streams,
//! change their properties, and move, resize or delete their widgets.
//!
//! Rectangles are [llx lly urx ury] in the page's default user space
//! (points). A new field is a top-level entry of /AcroForm /Fields whose
//! dictionary is also its widget, except a radio group: a parent field with
//! one widget kid per button (ISO 32000 12.7.4.2.4). Widgets created here
//! carry an /NM starting with "pdftools-"; their check box, radio and
//! signature appearances are regenerated on resize, foreign ones are not.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const obj = @import("object.zig");
const document = @import("document.zig");
const forms = @import("forms.zig");
const textstr = @import("textstr.zig");
const Document = document.Document;
const Object = obj.Object;
const Dict = obj.Dict;
const Array = obj.Array;
const Ref = obj.Ref;

pub const FieldType = enum { text, checkbox, radio, combo, list, signature };
pub const Alignment = forms.Justification;
pub const Option = forms.Option;

pub const Color = union(enum) { none, rgb: [3]f64 };

/// Field properties. Null leaves a property unchanged (or at its default
/// when creating a field).
pub const Properties = struct {
    /// Partial field name (/T); may not contain a period.
    name: ?[]const u8 = null,
    tooltip: ?[]const u8 = null,
    required: ?bool = null,
    read_only: ?bool = null,
    multiline: ?bool = null,
    password: ?bool = null,
    comb: ?bool = null,
    /// 0 removes the limit.
    max_len: ?u32 = null,
    multi_select: ?bool = null,
    editable: ?bool = null,
    options: ?[]const Option = null,
    value: ?[]const u8 = null,
    default_value: ?[]const u8 = null,
    /// On-state name of a check box or radio button.
    export_value: ?[]const u8 = null,
    /// Points; 0 sizes the text to fit.
    font_size: ?f64 = null,
    alignment: ?Alignment = null,
    text_color: ?[3]f64 = null,
    border_color: ?Color = null,
    background_color: ?Color = null,
    border_width: ?f64 = null,
};

pub const NewField = struct {
    type: FieldType,
    page: usize,
    rect: [4]f64,
    /// Add the radio button to this existing radio group.
    group: ?[]const u8 = null,
    /// Annotation name (/NM); derived from the object number when null.
    nm: ?[]const u8 = null,
    props: Properties = .{},
};

/// A widget: page index and position in the page's /Annots array.
pub const Location = struct { page: usize, index: usize };

pub const Placed = struct { name: []const u8, page: usize, index: usize };

pub const Error = error{
    InvalidFieldName,
    DuplicateFieldName,
    FieldNotFound,
    AnnotationNotFound,
    NotAWidget,
    NotARadioGroup,
    InvalidRect,
    InvalidExportValue,
};

const default_border: [3]f64 = .{ 0.55, 0.58, 0.62 };

// Creation

/// Create a field with one widget (a new radio group gets its first
/// button) and its appearance streams. Returns the field's full name and
/// where the widget went.
pub fn addField(doc: *Document, nf: NewField) !Placed {
    const a = doc.allocator();
    if (nf.page >= try doc.pageCount()) return error.PageOutOfRange;
    const rect = normRect(nf.rect);
    if (!validRect(rect) or rect[2] - rect[0] < 2 or rect[3] - rect[1] < 2) return error.InvalidRect;
    const page_ref = try doc.pageRef(nf.page);
    const page = try doc.pageDict(nf.page);
    const rotation = @mod(try doc.pageRotation(page), 360);
    const af = try ensureAcroForm(doc);
    // A stale XFA form would hide the new field in viewers that prefer XFA.
    try forms.dropXfa(doc);
    const p = nf.props;

    if (nf.type == .radio) if (nf.group) |g| return addRadioButton(doc, nf, g, rect, rotation);

    var taken = try takenNames(doc, a);
    const name = if (p.name) |n| blk: {
        try checkPartialName(n);
        if (taken.contains(n)) return error.DuplicateFieldName;
        break :blk n;
    } else try uniqueName(a, &taken, switch (nf.type) {
        .text => "Text",
        .checkbox => "Checkbox",
        .radio => "Radio",
        .combo => "Dropdown",
        .list => "List",
        .signature => "Signature",
    });

    const fields = (try doc.getArray(af, "Fields")).?;
    const w = try newWidget(doc, page_ref, rect, rotation, nf.type, p);
    const w_ref = try doc.add(.{ .dict = w });
    try setNm(doc, w, w_ref, nf.nm);

    var field = w;
    var field_ref = w_ref;
    switch (nf.type) {
        .radio => {
            field = try Dict.create(a);
            field_ref = try doc.add(.{ .dict = field });
            try field.put(a, "FT", .{ .name = "Btn" });
            try field.put(a, "Ff", Object.int(forms.ff_radio | forms.ff_no_toggle_to_off));
            try field.put(a, "Kids", try Object.newArray(a, &.{.{ .ref = w_ref }}));
            try field.put(a, "V", .{ .name = "Off" });
            try w.put(a, "Parent", .{ .ref = field_ref });
        },
        .checkbox => {
            try field.put(a, "FT", .{ .name = "Btn" });
            try field.put(a, "Ff", Object.int(0));
            try field.put(a, "V", .{ .name = "Off" });
        },
        .text => {
            try field.put(a, "FT", .{ .name = "Tx" });
            try field.put(a, "Ff", Object.int(0));
        },
        .combo, .list => {
            try field.put(a, "FT", .{ .name = "Ch" });
            try field.put(a, "Ff", Object.int(if (nf.type == .combo) forms.ff_combo else 0));
            try field.put(a, "Opt", try Object.newArray(a, &.{}));
        },
        .signature => try field.put(a, "FT", .{ .name = "Sig" }),
    }
    try field.put(a, "T", Object.str(try textstr.fromUtf8(a, name)));
    switch (nf.type) {
        .checkbox, .radio => try field.put(a, "DA", Object.str("/ZaDb 0 Tf 0 g")),
        .signature => {},
        else => try field.put(a, "DA", Object.str("/Helv 0 Tf 0 g")),
    }
    try applyProps(doc, field, &.{w}, nf.type, p);
    if (nf.type == .checkbox or nf.type == .radio) {
        const on = p.export_value orelse if (nf.type == .radio) "Choice1" else "Yes";
        try checkExportValue(on);
        try w.put(a, "AS", .{ .name = "Off" });
        try buttonAppearance(doc, w, nf.type, on);
    } else if (nf.type == .signature) {
        try plainAppearance(doc, w);
    }

    const index = try appendAnnot(doc, page, w_ref);
    try fields.append(a, .{ .ref = field_ref });

    if (p.value) |v| _ = try forms.setValues(doc, a, &.{.{ .name = name, .value = v }}, .{ .scripts = false });
    switch (nf.type) {
        .text, .combo, .list => _ = try forms.refreshFieldAppearance(doc, name),
        else => {},
    }
    return .{ .name = name, .page = nf.page, .index = index };
}

fn addRadioButton(doc: *Document, nf: NewField, group: []const u8, rect: [4]f64, rotation: i64) !Placed {
    const a = doc.allocator();
    const node = (try findField(doc, a, group)) orelse return error.FieldNotFound;
    if (try fieldKind(doc, node.dict) != .radio) return error.NotARadioGroup;
    const kids = (try doc.getArray(node.dict, "Kids")) orelse return error.NotARadioGroup;
    const parent_ref = node.entry.asRef() orelse return error.NotARadioGroup;

    var states: std.ArrayList([]const u8) = .empty;
    var template: ?*Dict = null;
    for (kids.items) |k| {
        const kd = (try doc.resolveDict(k)) orelse continue;
        if (template == null) template = kd;
        if (try onState(doc, kd)) |st| try states.append(a, st);
    }
    const on = if (nf.props.export_value) |e| blk: {
        try checkExportValue(e);
        for (states.items) |st| if (std.mem.eql(u8, st, e)) return error.InvalidExportValue;
        break :blk e;
    } else blk: {
        var n: usize = states.items.len + 1;
        while (true) : (n += 1) {
            const cand = try std.fmt.allocPrint(a, "Choice{d}", .{n});
            var used = false;
            for (states.items) |st| used = used or std.mem.eql(u8, st, cand);
            if (!used) break :blk cand;
        }
    };

    var p = nf.props;
    if (template) |t| {
        const look = try widgetLook(doc, t);
        if (p.border_color == null) p.border_color = if (look.border) |c| .{ .rgb = c } else .none;
        if (p.background_color == null) p.background_color = if (look.background) |c| .{ .rgb = c } else .none;
        if (p.border_width == null) p.border_width = look.width;
    }
    const page_ref = try doc.pageRef(nf.page);
    const page = try doc.pageDict(nf.page);
    const w = try newWidget(doc, page_ref, rect, rotation, .radio, p);
    const w_ref = try doc.add(.{ .dict = w });
    try setNm(doc, w, w_ref, nf.nm);
    try w.put(a, "Parent", .{ .ref = parent_ref });
    try w.put(a, "AS", .{ .name = "Off" });
    try applyLook(doc, &.{w}, p);
    try buttonAppearance(doc, w, .radio, on);
    try kids.append(a, .{ .ref = w_ref });
    const index = try appendAnnot(doc, page, w_ref);
    return .{ .name = node.full, .page = nf.page, .index = index };
}

fn newWidget(doc: *Document, page_ref: Ref, rect: [4]f64, rotation: i64, kind: FieldType, p: Properties) !*Dict {
    const a = doc.allocator();
    const w = try Dict.create(a);
    try w.put(a, "Type", .{ .name = "Annot" });
    try w.put(a, "Subtype", .{ .name = "Widget" });
    try w.put(a, "Rect", try Object.rect(a, rect));
    try w.put(a, "P", .{ .ref = page_ref });
    try w.put(a, "F", Object.int(4)); // Print
    const mk = try Dict.create(a);
    // Keep the content upright on rotated pages (MK /R, 12.5.6.19).
    if (rotation != 0) try mk.put(a, "R", Object.int(rotation));
    switch (kind) {
        .checkbox => try mk.put(a, "CA", Object.str("4")),
        .radio => try mk.put(a, "CA", Object.str("l")),
        else => {},
    }
    try w.put(a, "MK", .{ .dict = mk });
    var look = p;
    if (look.border_color == null) look.border_color = .{ .rgb = default_border };
    if (look.border_width == null) look.border_width = 1;
    try applyLook(doc, &.{w}, look);
    return w;
}

fn setNm(doc: *Document, w: *Dict, ref: Ref, nm: ?[]const u8) !void {
    const a = doc.allocator();
    const s = nm orelse try std.fmt.allocPrint(a, "pdftools-w{d}", .{ref.num});
    try w.put(a, "NM", Object.str(s));
}

fn appendAnnot(doc: *Document, page: *Dict, ref: Ref) !usize {
    const a = doc.allocator();
    if (try doc.getArray(page, "Annots")) |arr| {
        try arr.append(a, .{ .ref = ref });
        return arr.items.len - 1;
    }
    try page.put(a, "Annots", try Object.newArray(a, &.{.{ .ref = ref }}));
    return 0;
}

/// The AcroForm, created when missing, with /Fields and /Helv and /ZaDb
/// in its default resources.
fn ensureAcroForm(doc: *Document) !*Dict {
    const a = doc.allocator();
    const cat = try doc.catalog();
    const af = (try doc.getDict(cat, "AcroForm")) orelse blk: {
        const d = try Dict.create(a);
        try cat.put(a, "AcroForm", .{ .ref = try doc.add(.{ .dict = d }) });
        break :blk d;
    };
    if ((try doc.getArray(af, "Fields")) == null) try af.put(a, "Fields", try Object.newArray(a, &.{}));
    if (!af.contains("DA")) try af.put(a, "DA", Object.str("/Helv 0 Tf 0 g"));
    const dr = (try doc.getDict(af, "DR")) orelse blk: {
        const d = try Dict.create(a);
        try af.put(a, "DR", .{ .dict = d });
        break :blk d;
    };
    const fonts = (try doc.getDict(dr, "Font")) orelse blk: {
        const d = try Dict.create(a);
        try dr.put(a, "Font", .{ .dict = d });
        break :blk d;
    };
    if (!fonts.contains("Helv")) try fonts.put(a, "Helv", .{ .ref = try stdFont(doc, "Helvetica") });
    if (!fonts.contains("ZaDb")) try fonts.put(a, "ZaDb", .{ .ref = try stdFont(doc, "ZapfDingbats") });
    return af;
}

fn stdFont(doc: *Document, base: []const u8) !Ref {
    const a = doc.allocator();
    const fd = try Dict.create(a);
    try fd.put(a, "Type", .{ .name = "Font" });
    try fd.put(a, "Subtype", .{ .name = "Type1" });
    try fd.put(a, "BaseFont", .{ .name = base });
    if (!std.mem.eql(u8, base, "ZapfDingbats")) try fd.put(a, "Encoding", .{ .name = "WinAnsiEncoding" });
    return doc.add(.{ .dict = fd });
}

// Names and lookup

const Node = struct {
    dict: *Dict,
    /// The entry in `container` (a reference, or the dictionary itself).
    entry: Object,
    container: *Array,
    full: []const u8,
    terminal: bool,
};

fn collectNodes(doc: *Document, a: Allocator) ![]Node {
    var out: std.ArrayList(Node) = .empty;
    const cat = try doc.catalog();
    const af = (try doc.getDict(cat, "AcroForm")) orelse return out.items;
    const fields = (try doc.getArray(af, "Fields")) orelse return out.items;
    var visited: std.AutoHashMapUnmanaged(usize, void) = .empty;
    try walk(doc, a, fields, "", &out, &visited, 0);
    return out.items;
}

fn walk(doc: *Document, a: Allocator, arr: *Array, prefix: []const u8, out: *std.ArrayList(Node), visited: *std.AutoHashMapUnmanaged(usize, void), depth: usize) !void {
    if (depth > 64) return;
    for (arr.items) |entry| {
        const d = (try doc.resolveDict(entry)) orelse continue;
        if ((try visited.getOrPut(a, @intFromPtr(d))).found_existing) continue;
        var name = prefix;
        const t = try doc.getString(d, "T");
        if (t) |raw| {
            const part = try forms.decodeText(a, raw);
            name = if (prefix.len > 0) try std.mem.concat(a, u8, &.{ prefix, ".", part }) else part;
        }
        var kids = try doc.getArray(d, "Kids");
        // A Kids array shared with an earlier node adds nothing new.
        if (kids) |ks| if ((try visited.getOrPut(a, @intFromPtr(ks))).found_existing) {
            kids = null;
        };
        var child_fields = false;
        if (kids) |ks| for (ks.items) |k| {
            if (try doc.resolveDict(k)) |kd| child_fields = child_fields or kd.contains("T");
        };
        if (t != null) try out.append(a, .{ .dict = d, .entry = entry, .container = arr, .full = name, .terminal = !child_fields });
        if (kids) |ks| if (child_fields or t == null) try walk(doc, a, ks, name, out, visited, depth + 1);
    }
}

fn findField(doc: *Document, a: Allocator, name: []const u8) !?Node {
    for (try collectNodes(doc, a)) |n| {
        if (n.terminal and std.mem.eql(u8, n.full, name)) return n;
    }
    return null;
}

/// Full names in the field tree plus those of widgets that are only on pages.
fn takenNames(doc: *Document, a: Allocator) !std.StringHashMapUnmanaged(void) {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    for (try collectNodes(doc, a)) |n| try set.put(a, n.full, {});
    const count = try doc.pageCount();
    for (0..count) |pi| {
        const page = try doc.pageDict(pi);
        const annots = (try doc.getArray(page, "Annots")) orelse continue;
        for (annots.items) |e| {
            const d = (try doc.resolveDict(e)) orelse continue;
            if (!isWidget(d)) continue;
            const full = try fullName(doc, a, d);
            if (full.len > 0) try set.put(a, full, {});
        }
    }
    return set;
}

fn uniqueName(a: Allocator, taken: *const std.StringHashMapUnmanaged(void), base: []const u8) ![]const u8 {
    var n: usize = 1;
    while (true) : (n += 1) {
        const cand = try std.fmt.allocPrint(a, "{s}{d}", .{ base, n });
        if (!taken.contains(cand)) return cand;
    }
}

/// Smallest unused "<base>N" (N >= 1) among the document's field names.
pub fn defaultName(doc: *Document, base: []const u8) ![]const u8 {
    const a = doc.allocator();
    var taken = try takenNames(doc, a);
    return uniqueName(a, &taken, base);
}

fn checkPartialName(n: []const u8) !void {
    if (n.len == 0 or n.len > 255) return error.InvalidFieldName;
    // 12.7.3.2: partial names may not contain a period.
    if (std.mem.indexOfScalar(u8, n, '.') != null) return error.InvalidFieldName;
    if (!std.unicode.utf8ValidateSlice(n)) return error.InvalidFieldName;
}

fn checkExportValue(v: []const u8) !void {
    if (v.len == 0 or v.len > 127 or std.mem.eql(u8, v, "Off")) return error.InvalidExportValue;
}

fn fullName(doc: *Document, a: Allocator, d: *const Dict) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var cur: ?*const Dict = d;
    var depth: usize = 0;
    while (cur) |c| : (depth += 1) {
        if (depth > 64) break;
        if (try doc.getString(c, "T")) |t| try parts.append(a, try forms.decodeText(a, t));
        cur = try doc.getDict(c, "Parent");
    }
    std.mem.reverse([]const u8, parts.items);
    return std.mem.join(a, ".", parts.items);
}

fn isWidget(d: *const Dict) bool {
    const st = d.getName("Subtype") orelse return false;
    return std.mem.eql(u8, st, "Widget");
}

fn inherited(doc: *Document, d: *const Dict, key: []const u8) !?Object {
    var cur: ?*const Dict = d;
    var depth: usize = 0;
    while (cur) |c| : (depth += 1) {
        if (depth > 64) break;
        if (try doc.getObj(c, key)) |v| return v;
        cur = try doc.getDict(c, "Parent");
    }
    return null;
}

fn fieldKind(doc: *Document, d: *const Dict) !?FieldType {
    const ft = ((try inherited(doc, d, "FT")) orelse return null).asName() orelse return null;
    const ff: i64 = if (try inherited(doc, d, "Ff")) |v| (v.asInt() orelse 0) else 0;
    if (std.mem.eql(u8, ft, "Tx")) return .text;
    if (std.mem.eql(u8, ft, "Sig")) return .signature;
    if (std.mem.eql(u8, ft, "Ch")) return if (ff & forms.ff_combo != 0) .combo else .list;
    if (std.mem.eql(u8, ft, "Btn")) {
        if (ff & forms.ff_pushbutton != 0) return null;
        return if (ff & forms.ff_radio != 0) .radio else .checkbox;
    }
    return null;
}

/// The widget dictionaries of a terminal field.
fn fieldWidgets(doc: *Document, a: Allocator, field: *Dict) ![]*Dict {
    var out: std.ArrayList(*Dict) = .empty;
    if (isWidget(field) or field.contains("Rect")) try out.append(a, field);
    if (try doc.getArray(field, "Kids")) |kids| for (kids.items) |k| {
        const kd = (try doc.resolveDict(k)) orelse continue;
        if (!kd.contains("T")) try out.append(a, kd);
    };
    return out.items;
}

fn isOurs(doc: *Document, w: *const Dict) !bool {
    const nm = (try doc.getString(w, "NM")) orelse return false;
    return std.mem.startsWith(u8, nm, "pdftools-");
}

fn onState(doc: *Document, w: *const Dict) !?[]const u8 {
    const ap = (try doc.getDict(w, "AP")) orelse return null;
    const n = (try doc.getDict(ap, "N")) orelse return null;
    for (n.entries.items) |e| if (!std.mem.eql(u8, e.key, "Off")) return e.key;
    return null;
}

// Properties

/// Change the properties of field `name`. `widget` picks the radio button
/// whose export value changes. Returns the field's (possibly new) full name.
pub fn updateField(doc: *Document, name: []const u8, p: Properties, widget: ?Location) ![]const u8 {
    const a = doc.allocator();
    const node = (try findField(doc, a, name)) orelse return error.FieldNotFound;
    const field = node.dict;
    const kind = (try fieldKind(doc, field)) orelse return error.FieldNotFound;
    const widgets = try fieldWidgets(doc, a, field);

    var full = node.full;
    if (p.name) |n| {
        try checkPartialName(n);
        const prefix = full[0 .. full.len - (try forms.decodeText(a, (try doc.getString(field, "T")).?)).len];
        const new_full = try std.mem.concat(a, u8, &.{ prefix, n });
        if (!std.mem.eql(u8, new_full, full)) {
            var taken = try takenNames(doc, a);
            if (taken.contains(new_full)) return error.DuplicateFieldName;
            try field.put(a, "T", Object.str(try textstr.fromUtf8(a, n)));
            full = new_full;
        }
    }
    try applyProps(doc, field, widgets, kind, p);

    if (p.export_value) |ev| {
        try checkExportValue(ev);
        switch (kind) {
            .checkbox => for (widgets) |w| try renameState(doc, field, w, ev),
            .radio => {
                const at = widget orelse return error.NotAWidget;
                const target = try widgetAt(doc, at);
                var member = false;
                for (widgets) |w| {
                    if (w == target) {
                        member = true;
                        continue;
                    }
                    if (try onState(doc, w)) |st| if (std.mem.eql(u8, st, ev)) return error.InvalidExportValue;
                }
                if (!member) return error.NotAWidget;
                try renameState(doc, field, target, ev);
            },
            else => {},
        }
    }

    if (p.value) |v| _ = try forms.setValues(doc, a, &.{.{ .name = full, .value = v }}, .{ .scripts = false });

    const restyle = p.border_color != null or p.background_color != null or p.border_width != null or p.text_color != null;
    switch (kind) {
        .text, .combo, .list => _ = try forms.refreshFieldAppearance(doc, full),
        .checkbox, .radio => if (restyle) for (widgets) |w| {
            if (try onState(doc, w)) |st| try buttonAppearance(doc, w, kind, st);
        },
        .signature => if (restyle) for (widgets) |w| try plainAppearance(doc, w),
    }
    return full;
}

fn setFlag(ff: *i64, bit: u32, v: ?bool) void {
    const b = v orelse return;
    if (b) ff.* |= bit else ff.* &= ~@as(i64, bit);
}

fn applyProps(doc: *Document, field: *Dict, widgets: []const *Dict, kind: FieldType, p: Properties) !void {
    const a = doc.allocator();
    if (p.tooltip) |t| {
        if (t.len == 0) _ = field.remove("TU") else try field.put(a, "TU", Object.str(try textstr.fromUtf8(a, t)));
    }

    var ff: i64 = (try doc.getInt(field, "Ff")) orelse 0;
    setFlag(&ff, forms.ff_required, p.required);
    setFlag(&ff, forms.ff_read_only, p.read_only);
    switch (kind) {
        .text => {
            setFlag(&ff, forms.ff_multiline, p.multiline);
            setFlag(&ff, forms.ff_password, p.password);
            setFlag(&ff, forms.ff_comb, p.comb);
            // 12.7.4.3: comb fields are single-line, plain text.
            if (p.comb orelse false) ff &= ~@as(i64, forms.ff_multiline | forms.ff_password);
        },
        .combo => setFlag(&ff, forms.ff_edit, p.editable),
        .list => setFlag(&ff, forms.ff_multi_select, p.multi_select),
        else => {},
    }
    if (kind != .signature) try field.put(a, "Ff", Object.int(ff));

    if (kind == .text) if (p.max_len) |n| {
        if (n == 0) _ = field.remove("MaxLen") else try field.put(a, "MaxLen", Object.int(n));
    };
    if (kind == .combo or kind == .list) if (p.options) |opts| {
        var items: std.ArrayList(Object) = .empty;
        for (opts) |o| {
            const ev = Object.str(try textstr.fromUtf8(a, o.export_value));
            if (std.mem.eql(u8, o.export_value, o.display)) {
                try items.append(a, ev);
            } else {
                try items.append(a, try Object.newArray(a, &.{ ev, Object.str(try textstr.fromUtf8(a, o.display)) }));
            }
        }
        try field.put(a, "Opt", try Object.newArray(a, items.items));
        _ = field.remove("I");
        _ = field.remove("TI");
    };
    if (p.default_value) |dv| switch (kind) {
        .checkbox, .radio => try field.put(a, "DV", .{ .name = if (dv.len == 0) "Off" else dv }),
        .signature => {},
        else => if (dv.len == 0) {
            _ = field.remove("DV");
        } else try field.put(a, "DV", Object.str(try textstr.fromUtf8(a, dv))),
    };
    if (p.alignment) |q| switch (kind) {
        .text, .combo, .list => try field.put(a, "Q", Object.int(@backingInt(q))),
        else => {},
    };
    if ((p.font_size != null or p.text_color != null) and kind != .signature) {
        const cur: []const u8 = if (try inherited(doc, field, "DA")) |v| (v.asString() orelse "") else blk: {
            const af = (try doc.getDict(try doc.catalog(), "AcroForm")) orelse break :blk "";
            break :blk (try doc.getString(af, "DA")) orelse "";
        };
        const info = forms.parseDa(a, cur);
        const font = if (info.has_font) info.font else if (kind == .checkbox or kind == .radio) "ZaDb" else "Helv";
        const size = std.math.clamp(p.font_size orelse info.size, 0, 1000);
        const color = if (p.text_color) |c| try rgbOp(a, c, "rg") else info.color;
        var aw: Writer.Allocating = .init(a);
        try obj.writeName(&aw.writer, font);
        try aw.writer.writeByte(' ');
        try obj.writeReal(&aw.writer, size);
        try aw.writer.print(" Tf {s}", .{color});
        const da = Object.str(aw.written());
        try field.put(a, "DA", da);
        for (widgets) |w| if (w != field and w.contains("DA")) try w.put(a, "DA", da);
    }
    try applyLook(doc, widgets, p);
}

fn applyLook(doc: *Document, widgets: []const *Dict, p: Properties) !void {
    const a = doc.allocator();
    if (p.border_color == null and p.background_color == null and p.border_width == null) return;
    for (widgets) |w| {
        const mk = (try doc.getDict(w, "MK")) orelse blk: {
            const d = try Dict.create(a);
            try w.put(a, "MK", .{ .dict = d });
            break :blk d;
        };
        if (p.border_color) |c| switch (c) {
            .none => _ = mk.remove("BC"),
            .rgb => |rgb| try mk.put(a, "BC", try colorArray(a, rgb)),
        };
        if (p.background_color) |c| switch (c) {
            .none => _ = mk.remove("BG"),
            .rgb => |rgb| try mk.put(a, "BG", try colorArray(a, rgb)),
        };
        if (p.border_width) |bw| {
            const bs = try Dict.create(a);
            try bs.put(a, "W", Object.num(std.math.clamp(bw, 0, 12)));
            try bs.put(a, "S", .{ .name = "S" });
            try w.put(a, "BS", .{ .dict = bs });
        }
    }
}

fn colorArray(a: Allocator, c: [3]f64) !Object {
    return Object.newArray(a, &.{ Object.num(clamp01(c[0])), Object.num(clamp01(c[1])), Object.num(clamp01(c[2])) });
}

fn clamp01(v: f64) f64 {
    return if (std.math.isFinite(v)) std.math.clamp(v, 0, 1) else 0;
}

fn rgbOp(a: Allocator, c: [3]f64, op: []const u8) ![]const u8 {
    var aw: Writer.Allocating = .init(a);
    for (c) |v| {
        try obj.writeReal(&aw.writer, clamp01(v));
        try aw.writer.writeByte(' ');
    }
    try aw.writer.writeAll(op);
    return aw.written();
}

/// Rename a button widget's on-state and follow it in /AS, /V and /DV.
fn renameState(doc: *Document, field: *Dict, w: *Dict, new: []const u8) !void {
    const a = doc.allocator();
    const old = (try onState(doc, w)) orelse return;
    if (std.mem.eql(u8, old, new)) return;
    const ap = (try doc.getDict(w, "AP")).?;
    for ([_][]const u8{ "N", "D" }) |key| {
        const states = (try doc.getDict(ap, key)) orelse continue;
        for (states.entries.items) |*e| if (std.mem.eql(u8, e.key, old)) {
            e.key = try a.dupe(u8, new);
        };
    }
    if (try doc.getName(w, "AS")) |as| if (std.mem.eql(u8, as, old)) try w.put(a, "AS", .{ .name = new });
    for ([_][]const u8{ "V", "DV" }) |key| {
        if (try doc.getName(field, key)) |v| if (std.mem.eql(u8, v, old)) try field.put(a, key, .{ .name = new });
    }
}

// Appearances

const Look = struct {
    border: ?[3]f64 = null,
    background: ?[3]f64 = null,
    width: f64 = 1,
    rotation: i64 = 0,
};

fn colorOf(doc: *Document, arr: ?*Array) !?[3]f64 {
    const items = (arr orelse return null).items;
    var c: [4]f64 = .{ 0, 0, 0, 0 };
    for (items[0..@min(items.len, 4)], 0..) |it, i| c[i] = clamp01((try doc.resolve(it)).asNumber() orelse 0);
    return switch (items.len) {
        1 => .{ c[0], c[0], c[0] },
        3 => .{ c[0], c[1], c[2] },
        4 => .{ (1 - c[0]) * (1 - c[3]), (1 - c[1]) * (1 - c[3]), (1 - c[2]) * (1 - c[3]) },
        else => null,
    };
}

fn widgetLook(doc: *Document, w: *const Dict) !Look {
    var look: Look = .{};
    if (try doc.getDict(w, "MK")) |mk| {
        look.border = try colorOf(doc, try doc.getArray(mk, "BC"));
        look.background = try colorOf(doc, try doc.getArray(mk, "BG"));
        if (try doc.getInt(mk, "R")) |r| look.rotation = @mod(@divTrunc(r, 90) * 90, 360);
    }
    if (try doc.getDict(w, "BS")) |bs| {
        if (try doc.getNumber(bs, "W")) |bw| look.width = bw;
    }
    return look;
}

/// A form XObject of `w` x `h` (as displayed) drawn upright in a widget
/// whose MK /R is `rotation`.
fn formXObject(doc: *Document, w: f64, h: f64, rotation: i64, content: []const u8) !Ref {
    const a = doc.allocator();
    const sd = try Dict.create(a);
    try sd.put(a, "Type", .{ .name = "XObject" });
    try sd.put(a, "Subtype", .{ .name = "Form" });
    try sd.put(a, "BBox", try Object.rect(a, .{ 0, 0, w, h }));
    const m: ?[6]f64 = switch (rotation) {
        90 => .{ 0, 1, -1, 0, h, 0 },
        180 => .{ -1, 0, 0, -1, w, h },
        270 => .{ 0, -1, 1, 0, 0, w },
        else => null,
    };
    if (m) |mm| try sd.put(a, "Matrix", try Object.newArray(a, &.{
        Object.num(mm[0]), Object.num(mm[1]), Object.num(mm[2]), Object.num(mm[3]), Object.num(mm[4]), Object.num(mm[5]),
    }));
    try sd.put(a, "Resources", try Object.newDict(a));
    return doc.addStream(sd, try a.dupe(u8, content));
}

const Ink = struct {
    aw: Writer.Allocating,

    fn n(k: *Ink, v: f64) !void {
        try obj.writeReal(&k.aw.writer, if (std.math.isFinite(v)) v else 0);
        try k.aw.writer.writeByte(' ');
    }
    fn nums(k: *Ink, vs: []const f64) !void {
        for (vs) |v| try k.n(v);
    }
    fn op(k: *Ink, s: []const u8) !void {
        try k.aw.writer.writeAll(s);
        try k.aw.writer.writeByte('\n');
    }
    fn color(k: *Ink, c: [3]f64, stroke: bool) !void {
        try k.nums(&.{ c[0], c[1], c[2] });
        try k.op(if (stroke) "RG" else "rg");
    }
    /// Circle as four Bézier arcs.
    fn circle(k: *Ink, cx: f64, cy: f64, r: f64) !void {
        const c = r * 0.5522847498;
        try k.nums(&.{ cx + r, cy });
        try k.op("m");
        try k.nums(&.{ cx + r, cy + c, cx + c, cy + r, cx, cy + r });
        try k.op("c");
        try k.nums(&.{ cx - c, cy + r, cx - r, cy + c, cx - r, cy });
        try k.op("c");
        try k.nums(&.{ cx - r, cy - c, cx - c, cy - r, cx, cy - r });
        try k.op("c");
        try k.nums(&.{ cx + c, cy - r, cx + r, cy - c, cx + r, cy });
        try k.op("c h");
    }
};

/// Background and border; a circle for radio buttons.
fn frame(k: *Ink, look: Look, w: f64, h: f64, round: bool) !void {
    const bw = if (look.border != null) @max(look.width, 0) else 0;
    const r = @min(w, h) / 2;
    try k.op("q");
    if (look.background) |bg| {
        try k.color(bg, false);
        if (round) {
            try k.circle(w / 2, h / 2, r);
        } else {
            try k.nums(&.{ 0, 0, w, h });
            try k.op("re");
        }
        try k.op("f");
    }
    if (look.border) |bc| if (bw > 0) {
        try k.color(bc, true);
        try k.n(bw);
        try k.op("w");
        if (round) {
            try k.circle(w / 2, h / 2, @max(r - bw / 2, 0.1));
        } else {
            try k.nums(&.{ bw / 2, bw / 2, @max(w - bw, 0), @max(h - bw, 0) });
            try k.op("re");
        }
        try k.op("S");
    };
    try k.op("Q");
}

fn displaySize(doc: *Document, w: *const Dict, look: Look) !?[2]f64 {
    const rect = (try doc.getRect(w, "Rect")) orelse return null;
    var dw = rect[2] - rect[0];
    var dh = rect[3] - rect[1];
    if (look.rotation == 90 or look.rotation == 270) std.mem.swap(f64, &dw, &dh);
    if (dw <= 0 or dh <= 0) return null;
    return .{ dw, dh };
}

/// /N appearances `on` and /Off for a check box or radio button, drawn
/// with paths (a tick or a dot) in the DA colour.
fn buttonAppearance(doc: *Document, w: *Dict, kind: FieldType, on: []const u8) !void {
    const a = doc.allocator();
    const look = try widgetLook(doc, w);
    const size = (try displaySize(doc, w, look)) orelse return;
    const bw_ = size[0];
    const bh = size[1];
    const da: []const u8 = if (try inherited(doc, w, "DA")) |v| (v.asString() orelse "") else "";
    const mark = forms.parseDa(a, da).rgb;
    const round = kind == .radio;

    var off: Ink = .{ .aw = .init(a) };
    try frame(&off, look, bw_, bh, round);
    var onk: Ink = .{ .aw = .init(a) };
    try frame(&onk, look, bw_, bh, round);
    const border = if (look.border != null) look.width else 0;
    const s = @max(@min(bw_, bh) - 2 * border, 1);
    const cx = bw_ / 2;
    const cy = bh / 2;
    try onk.op("q");
    if (round) {
        try onk.color(mark, false);
        try onk.circle(cx, cy, s * 0.25);
        try onk.op("f");
    } else {
        const t = s * 0.62;
        try onk.color(mark, true);
        try onk.n(@max(0.6, s * 0.11));
        try onk.op("w 1 J 1 j");
        try onk.nums(&.{ cx - t * 0.42, cy + t * 0.02 });
        try onk.op("m");
        try onk.nums(&.{ cx - t * 0.12, cy - t * 0.3 });
        try onk.op("l");
        try onk.nums(&.{ cx + t * 0.45, cy + t * 0.36 });
        try onk.op("l S");
    }
    try onk.op("Q");

    const on_ref = try formXObject(doc, bw_, bh, look.rotation, onk.aw.written());
    const off_ref = try formXObject(doc, bw_, bh, look.rotation, off.aw.written());
    const n = try Dict.create(a);
    try n.put(a, on, .{ .ref = on_ref });
    try n.put(a, "Off", .{ .ref = off_ref });
    const ap = try Dict.create(a);
    try ap.put(a, "N", .{ .dict = n });
    try w.put(a, "AP", .{ .dict = ap });
}

/// Border and background only (signature fields).
fn plainAppearance(doc: *Document, w: *Dict) !void {
    const a = doc.allocator();
    const look = try widgetLook(doc, w);
    const size = (try displaySize(doc, w, look)) orelse return;
    var k: Ink = .{ .aw = .init(a) };
    try frame(&k, look, size[0], size[1], false);
    const ref = try formXObject(doc, size[0], size[1], look.rotation, k.aw.written());
    const ap = try Dict.create(a);
    try ap.put(a, "N", .{ .ref = ref });
    try w.put(a, "AP", .{ .dict = ap });
}

// Widgets

fn widgetAt(doc: *Document, at: Location) !*Dict {
    if (at.page >= try doc.pageCount()) return error.PageOutOfRange;
    const page = try doc.pageDict(at.page);
    const annots = (try doc.getArray(page, "Annots")) orelse return error.AnnotationNotFound;
    if (at.index >= annots.items.len) return error.AnnotationNotFound;
    const d = (try doc.resolveDict(annots.items[at.index])) orelse return error.AnnotationNotFound;
    if (!isWidget(d)) return error.NotAWidget;
    return d;
}

/// The full name of the field a widget belongs to.
pub fn widgetFieldName(doc: *Document, at: Location) ![]const u8 {
    return fullName(doc, doc.allocator(), try widgetAt(doc, at));
}

/// Set a widget's /Rect, optionally moving it to page `to_page`, and
/// regenerate its appearance when the size changed. Returns its new place.
pub fn moveWidget(doc: *Document, at: Location, rect_in: [4]f64, to_page: ?usize) !Location {
    const a = doc.allocator();
    const w = try widgetAt(doc, at);
    const rect = normRect(rect_in);
    if (!validRect(rect) or rect[2] - rect[0] < 1 or rect[3] - rect[1] < 1) return error.InvalidRect;
    const old = (try doc.getRect(w, "Rect")) orelse rect;

    var loc = at;
    if (to_page) |tp| if (tp != at.page) {
        if (tp >= try doc.pageCount()) return error.PageOutOfRange;
        const page = try doc.pageDict(at.page);
        const annots = (try doc.getArray(page, "Annots")).?;
        const entry = annots.orderedRemove(at.index);
        if (annots.items.len == 0) _ = page.remove("Annots");
        const dest = try doc.pageDict(tp);
        loc = .{ .page = tp, .index = blk: {
            if (try doc.getArray(dest, "Annots")) |arr| {
                try arr.append(a, entry);
                break :blk arr.items.len - 1;
            }
            try dest.put(a, "Annots", try Object.newArray(a, &.{entry}));
            break :blk 0;
        } };
        try w.put(a, "P", .{ .ref = try doc.pageRef(tp) });
    };
    try w.put(a, "Rect", try Object.rect(a, rect));

    const resized = @abs((rect[2] - rect[0]) - (old[2] - old[0])) > 0.01 or @abs((rect[3] - rect[1]) - (old[3] - old[1])) > 0.01;
    if (resized) try refreshWidget(doc, w);
    return loc;
}

fn refreshWidget(doc: *Document, w: *Dict) !void {
    const kind = (try fieldKind(doc, w)) orelse return;
    switch (kind) {
        .text, .combo, .list => _ = try forms.refreshFieldAppearance(doc, try fullName(doc, doc.allocator(), w)),
        .checkbox, .radio => if (try isOurs(doc, w)) {
            if (try onState(doc, w)) |st| try buttonAppearance(doc, w, kind, st);
        },
        .signature => if (try isOurs(doc, w)) try plainAppearance(doc, w),
    }
}

/// Delete a widget, and its field when it was the field's last widget.
pub fn deleteWidget(doc: *Document, at: Location) !void {
    const w = try widgetAt(doc, at);
    const page = try doc.pageDict(at.page);
    const annots = (try doc.getArray(page, "Annots")).?;
    _ = annots.orderedRemove(at.index);
    if (annots.items.len == 0) _ = page.remove("Annots");
    if (w.contains("T")) return removeNode(doc, w, 0);
    const parent = (try doc.getDict(w, "Parent")) orelse return;
    const kids = (try doc.getArray(parent, "Kids")) orelse return;
    try removeFrom(doc, kids, w);
    if (try onState(doc, w)) |st| if (try doc.getName(parent, "V")) |v| if (std.mem.eql(u8, v, st)) {
        try parent.put(doc.allocator(), "V", .{ .name = "Off" });
    };
    if (kids.items.len == 0) try removeNode(doc, parent, 0);
}

/// Unlink a field from its parent's /Kids (or /Fields), and the parent
/// too once it has no kids left.
fn removeNode(doc: *Document, node: *Dict, depth: usize) !void {
    if (depth > 64) return;
    const cat = try doc.catalog();
    const af = try doc.getDict(cat, "AcroForm");
    if (af) |form| if (try doc.getArray(form, "CO")) |co| try removeFrom(doc, co, node);
    if (try doc.getDict(node, "Parent")) |parent| {
        const kids = (try doc.getArray(parent, "Kids")) orelse return;
        try removeFrom(doc, kids, node);
        if (kids.items.len == 0) try removeNode(doc, parent, depth + 1);
        return;
    }
    const form = af orelse return;
    const fields = (try doc.getArray(form, "Fields")) orelse return;
    try removeFrom(doc, fields, node);
}

fn removeFrom(doc: *Document, arr: *Array, d: *const Dict) !void {
    var i: usize = 0;
    while (i < arr.items.len) {
        if (try doc.resolveDict(arr.items[i])) |x| if (x == d) {
            _ = arr.orderedRemove(i);
            continue;
        };
        i += 1;
    }
}

fn normRect(r: [4]f64) [4]f64 {
    return .{ @min(r[0], r[2]), @min(r[1], r[3]), @max(r[0], r[2]), @max(r[1], r[3]) };
}

fn validRect(r: [4]f64) bool {
    for (r) |v| if (!std.math.isFinite(v) or @abs(v) > 1e6) return false;
    return true;
}

const testing = std.testing;
const writer = @import("writer.zig");

fn reopen(doc: *Document, gpa: Allocator) !struct { bytes: []u8, doc: *Document } {
    const bytes = try writer.saveToBytes(doc, gpa, .{});
    errdefer gpa.free(bytes);
    return .{ .bytes = bytes, .doc = try Document.open(gpa, bytes, .{ .borrow = true }) };
}

test "create every field type" {
    const gpa = testing.allocator;
    const src = try document.buildTestPdf(gpa, 2);
    defer gpa.free(src);
    const doc = try Document.open(gpa, src, .{ .borrow = true });
    defer doc.deinit();

    const t = try addField(doc, .{ .type = .text, .page = 0, .rect = .{ 72, 600, 300, 620 }, .props = .{ .value = "Ann", .tooltip = "Your name", .required = true } });
    try testing.expectEqualStrings("Text1", t.name);
    try testing.expectEqual(@as(usize, 0), t.index);
    const m = try addField(doc, .{ .type = .text, .page = 0, .rect = .{ 72, 500, 300, 580 }, .props = .{ .multiline = true, .font_size = 10 } });
    try testing.expectEqualStrings("Text2", m.name);
    _ = try addField(doc, .{ .type = .checkbox, .page = 0, .rect = .{ 72, 470, 86, 484 }, .props = .{ .name = "agree", .value = "Yes" } });
    const r1 = try addField(doc, .{ .type = .radio, .page = 0, .rect = .{ 72, 440, 86, 454 }, .props = .{ .name = "size" } });
    _ = try addField(doc, .{ .type = .radio, .page = 0, .rect = .{ 100, 440, 114, 454 }, .group = r1.name });
    _ = try addField(doc, .{ .type = .combo, .page = 1, .rect = .{ 72, 400, 200, 420 }, .props = .{ .options = &.{ .{ .export_value = "a", .display = "Apple" }, .{ .export_value = "b", .display = "b" } }, .value = "a" } });
    _ = try addField(doc, .{ .type = .list, .page = 1, .rect = .{ 72, 300, 200, 380 }, .props = .{ .options = &.{ .{ .export_value = "x", .display = "x" }, .{ .export_value = "y", .display = "y" } }, .multi_select = true } });
    _ = try addField(doc, .{ .type = .signature, .page = 1, .rect = .{ 72, 100, 272, 150 } });
    try testing.expectError(error.DuplicateFieldName, addField(doc, .{ .type = .text, .page = 0, .rect = .{ 0, 0, 50, 20 }, .props = .{ .name = "agree" } }));
    try testing.expectError(error.InvalidFieldName, addField(doc, .{ .type = .text, .page = 0, .rect = .{ 0, 0, 50, 20 }, .props = .{ .name = "a.b" } }));
    try testing.expectError(error.InvalidRect, addField(doc, .{ .type = .text, .page = 0, .rect = .{ 0, 0, 1, 20 } }));

    const re = try reopen(doc, gpa);
    defer gpa.free(re.bytes);
    defer re.doc.deinit();
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try forms.dumpDataFields(re.doc, gpa, &aw.writer, true);
    const dump = aw.written();
    try testing.expect(std.mem.indexOf(u8, dump, "FieldType: Text\nFieldName: Text1\nFieldNameAlt: Your name\nFieldFlags: 2\n") != null);
    try testing.expect(std.mem.indexOf(u8, dump, "FieldName: Text2\nFieldFlags: 4096\n") != null);
    try testing.expect(std.mem.indexOf(u8, dump, "FieldName: size\nFieldFlags: 49152\n") != null);
    try testing.expect(std.mem.indexOf(u8, dump, "FieldStateOption: Choice2") != null);
    try testing.expect(std.mem.indexOf(u8, dump, "FieldType: Signature\nFieldName: Signature1\n") != null);

    const fields = try forms.listFields(re.doc, gpa);
    try testing.expectEqual(@as(usize, 7), fields.len);
    try testing.expectEqualStrings("Ann", fields[0].value.?);
    try testing.expectEqual(forms.Kind.checkbox, fields[2].kind);
    try testing.expectEqualStrings("Yes", fields[2].value.?);
    try testing.expectEqual(@as(usize, 2), fields[3].widgets.len);
    try testing.expectEqual(forms.Kind.combo, fields[4].kind);
    try testing.expectEqualStrings("a", fields[4].value.?);
    try testing.expectEqual(forms.Kind.list, fields[5].kind);

    // Filling and flattening work on the new fields.
    _ = try forms.fillForm(re.doc, gpa, "{\"Text2\": \"two\\nlines\", \"size\": \"Choice2\", \"agree\": false}", .{});
    const f2 = try forms.listFields(re.doc, gpa);
    try testing.expectEqualStrings("Choice2", f2[3].value.?);
    try testing.expectEqualStrings("Choice2", f2[3].widgets[1].appearance_state.?);
    try forms.flatten(re.doc, gpa);
    const content = try re.doc.pageContents(try re.doc.pageDict(0));
    try testing.expect(std.mem.indexOf(u8, content, "Do") != null);
}

test "update, move and delete fields" {
    const gpa = testing.allocator;
    const src = try document.buildTestPdf(gpa, 2);
    defer gpa.free(src);
    const doc = try Document.open(gpa, src, .{ .borrow = true });
    defer doc.deinit();

    const t = try addField(doc, .{ .type = .text, .page = 0, .rect = .{ 72, 600, 300, 620 } });
    const new_name = try updateField(doc, t.name, .{ .name = "email", .max_len = 40, .alignment = .center, .font_size = 11, .value = "a@b.c" }, null);
    try testing.expectEqualStrings("email", new_name);
    try testing.expectError(error.FieldNotFound, updateField(doc, "Text1", .{}, null));

    const r = try addField(doc, .{ .type = .radio, .page = 0, .rect = .{ 72, 440, 86, 454 } });
    const r2 = try addField(doc, .{ .type = .radio, .page = 0, .rect = .{ 100, 440, 114, 454 }, .group = r.name });
    _ = try updateField(doc, r.name, .{ .export_value = "large", .value = "large" }, .{ .page = r2.page, .index = r2.index });
    try testing.expectError(error.InvalidExportValue, updateField(doc, r.name, .{ .export_value = "Choice1" }, .{ .page = r2.page, .index = r2.index }));

    const loc = try moveWidget(doc, .{ .page = 0, .index = t.index }, .{ 50, 50, 250, 90 }, 1);
    try testing.expectEqual(@as(usize, 1), loc.page);
    const fields = try forms.listFields(doc, gpa);
    try testing.expectEqualStrings("email", fields[0].name);
    try testing.expectEqual(@as(?usize, 1), fields[0].widgets[0].page);
    try testing.expectEqual(@as(u32, 40), fields[0].max_len.?);
    try testing.expectEqual(forms.Justification.center, fields[0].justification);
    try testing.expectEqualStrings("large", fields[1].value.?);
    // The regenerated appearance has the new size.
    const w = try widgetAt(doc, loc);
    const n = (try doc.getStream((try doc.getDict(w, "AP")).?, "N")).?;
    const bbox = (try doc.getRect(n.dict, "BBox")).?;
    try testing.expectEqual(@as(f64, 200), bbox[2]);
    try testing.expectEqual(@as(f64, 40), bbox[3]);

    // Removing both radio buttons removes the group.
    try deleteWidget(doc, .{ .page = 0, .index = 0 });
    try testing.expectEqual(@as(usize, 1), (try forms.listFields(doc, gpa))[1].widgets.len);
    try deleteWidget(doc, .{ .page = 0, .index = 0 });
    try deleteWidget(doc, loc);
    try testing.expectEqual(@as(usize, 0), (try forms.listFields(doc, gpa)).len);
    try testing.expectEqualStrings("Text1", try defaultName(doc, "Text"));
}
