//! The saved state of an XFA form (XFA 3.3, the form packet): what scripts
//! changed in the form itself rather than in its data, kept when the
//! template's root subform has `restoreState="auto"`, as Acrobat saves a
//! dynamic form.
//!
//! The form packet mirrors the form DOM: an element per container and
//! field (subform, subformSet, area, pageSet, pageArea, exclGroup,
//! field) with its name, an `instanceManager` before the instances of a
//! repeating subform, and on each node what differs from the template:
//! presence and access, presentation properties set by scripts (caption
//! text, colours, fonts, sizes) as the template elements that hold them,
//! the items of a choice list, and the value of a field bound to no data.
//!
//! `restore` applies a form packet to a form DOM just merged, before any
//! script runs (as a viewer restores the state before calculations);
//! nodes are matched by class, name and position among their siblings of
//! that class and name. `write` makes the packet from a form DOM, in the
//! form schema of the template's XFA version.
//!
//! The `<form>` element carries a `checksum` of the template and datasets
//! packets (xfachecksum.zig), which xfa.zig sets each time it saves either
//! (`setChecksum`): a viewer restores the state only while the checksum
//! matches, so state saved for other data is not applied. A form packet
//! whose checksum does not match is ignored; one without a checksum, as
//! pdftools wrote them before, is read back. (`dropChecksum` takes it out
//! when, in a UTF-16 form, it would cover itself.)

const std = @import("std");
const xml = @import("xml.zig");
const xfa = @import("xfa.zig");
const xfascript = @import("xfascript.zig");

const Allocator = std.mem.Allocator;
const FNode = xfascript.FNode;
const TNode = xfa.TNode;

/// The form schema when the template's namespace gives no version.
pub const ns_form = "http://www.xfa.org/schema/xfa-form/2.8/";

/// Bounds on what a form packet may restore.
const max_depth = 64;
const max_prop_depth = 8;
const max_text = 64 * 1024;
const max_items = 10_000;

/// Whether the form keeps its state: its root subform has
/// restoreState="auto".
pub fn enabled(root: *const TNode) bool {
    const el = root.el orelse return false;
    return std.mem.eql(u8, el.attr("restoreState") orelse "", "auto");
}

// Restoring

/// Apply form packet `packet` (the `<form>` element) to the form DOM under
/// `root`. Memory comes from `a` (the form's arena).
pub fn restore(a: Allocator, root: *FNode, packet: *const xml.Node) !void {
    // The packet's root subform is the form's root.
    for (packet.children.items) |c| if (c.kind == .element and c.is(null, "subform")) {
        try applyNode(a, root, c, 0);
        return;
    };
}

fn applyNode(a: Allocator, n: *FNode, el: *const xml.Node, depth: usize) Allocator.Error!void {
    if (depth > max_depth) return;
    for (el.attrs.items) |at| {
        const name = at.name;
        if (std.mem.indexOfScalar(u8, name, ':') != null or eql(name, "name") or eql(name, "id") or eql(name, "use") or eql(name, "usehref") or eql(name, "checksum")) continue;
        const v = try a.dupe(u8, at.value[0..@min(at.value.len, 256)]);
        if (eql(name, "presence")) {
            n.presence = v;
        } else if (eql(name, "access")) {
            n.access = v;
        } else if (isScalar(name)) try putProp(a, n, name, v);
    }
    // Container and field children, matched by class, name and position.
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    defer seen.deinit(a);
    for (el.children.items) |c| {
        if (c.kind != .element) continue;
        const local = c.localName();
        if (classOf(local)) |_| {
            const key = try std.fmt.allocPrint(a, "{s}\x00{s}", .{ local, c.attr("name") orelse "" });
            const gop = try seen.getOrPut(a, key);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            const k = gop.value_ptr.*;
            gop.value_ptr.* += 1;
            if (nthChild(n, local, c.attr("name"), k)) |m| try applyNode(a, m, c, depth + 1);
        } else if (eql(local, "instanceManager")) {
            continue;
        } else if (eql(local, "value")) {
            // The value of a field bound to no data.
            if (n.t.holdsValue() and n.data == null and n.t.kind == .field) {
                const text = try c.textContent(a);
                n.value = text[0..@min(text.len, max_text)];
                n.original = n.value;
                n.loaded = true;
            }
        } else if (eql(local, "items")) {
            if (n.t.kind != .field or n.t.ui != .choice) continue;
            const it = n.items orelse blk: {
                const x = try a.create(xfascript.Items);
                x.* = .{};
                n.items = x;
                break :blk x;
            };
            const list = if (eql(c.attr("save") orelse "", "1")) &it.save else &it.display;
            list.clearRetainingCapacity();
            for (c.children.items) |t| {
                if (t.kind != .element or list.items.len >= max_items) continue;
                const text = try t.textContent(a);
                try list.append(a, std.mem.trim(u8, text[0..@min(text.len, max_text)], " \t\r\n"));
            }
        } else try propsFrom(a, n, c, local, 0);
    }
}

/// The child of `n` that is the `k`-th of class `local` named `name`.
fn nthChild(n: *FNode, local: []const u8, name: ?[]const u8, k: usize) ?*FNode {
    var i: usize = 0;
    for (n.children.items) |c| {
        if (c.detached or !eql(className(c.t), local)) continue;
        const cn = c.t.name orelse "";
        if (!eql(cn, name orelse "")) continue;
        if (i == k) return c;
        i += 1;
    }
    return null;
}

/// The properties held by element `el` (at `path` from the node).
fn propsFrom(a: Allocator, n: *FNode, el: *const xml.Node, path: []const u8, depth: usize) Allocator.Error!void {
    if (depth > max_prop_depth or n.props.count() >= xfascript.max_props) return;
    for (el.attrs.items) |at| {
        if (std.mem.indexOfScalar(u8, at.name, ':') != null or eql(at.name, "id") or eql(at.name, "use") or eql(at.name, "usehref") or eql(at.name, "name")) continue;
        try putProp(a, n, try std.fmt.allocPrint(a, "{s}.{s}", .{ path, at.name }), try a.dupe(u8, at.value[0..@min(at.value.len, 256)]));
    }
    if (isContent(el.localName())) {
        const text = try el.textContent(a);
        try putProp(a, n, try std.fmt.allocPrint(a, "{s}.value", .{path}), text[0..@min(text.len, max_text)]);
        return;
    }
    for (el.children.items) |c| {
        if (c.kind != .element) continue;
        try propsFrom(a, n, c, try std.fmt.allocPrint(a, "{s}.{s}", .{ path, c.localName() }), depth + 1);
    }
}

fn putProp(a: Allocator, n: *FNode, path: []const u8, v: []const u8) !void {
    if (n.props.count() >= xfascript.max_props or path.len > 512) return;
    try n.props.put(a, path, v);
}

// Writing

/// Whether the form DOM under `root` has any state to keep.
pub fn hasState(root: *const FNode) bool {
    return nodeHasState(root, 0);
}

fn nodeHasState(n: *const FNode, depth: usize) bool {
    if (n.detached or depth > max_depth) return false;
    if (n.presence != null or n.access != null or n.items != null or n.props.count() > 0) return true;
    if (unboundValue(n) != null) return true;
    for (n.children.items) |c| if (nodeHasState(c, depth + 1)) return true;
    return false;
}

/// The value of a field bound to no data, when it has one.
fn unboundValue(n: *const FNode) ?[]const u8 {
    if (n.t.kind != .field or !n.t.holdsValue() or n.data != null or !n.loaded) return null;
    if (n.parent) |p| if (p.t.kind == .excl_group) return null;
    if (n.value.len == 0) return null;
    if (n.t.default) |d| if (eql(d, n.value)) return null;
    return n.value;
}

/// The form packet for the form DOM under `root`, as a standalone XML
/// document (allocated from `a`), still without its checksum.
pub fn write(a: Allocator, root: *const FNode) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    w.print("<form xmlns=\"{s}\">", .{try namespace(a, root)}) catch return error.OutOfMemory;
    writeNode(a, w, root, 0) catch return error.OutOfMemory;
    w.writeAll("</form>\n") catch return error.OutOfMemory;
    return aw.toOwnedSlice() catch error.OutOfMemory;
}

/// Give form packet `el` checksum `sum` (copied): its first attribute, as
/// Acrobat and PDFium write it.
pub fn setChecksum(a: Allocator, el: *xml.Node, sum: []const u8) !void {
    const v = try a.dupe(u8, sum);
    if (el.attr("checksum") != null) return el.setAttr(a, "checksum", v);
    el.raw = null;
    try el.attrs.insert(a, 0, .{ .name = "checksum", .value = v });
}

/// Take the checksum out of form packet `el`.
pub fn dropChecksum(el: *xml.Node) void {
    for (el.attrs.items, 0..) |at, i| if (std.mem.eql(u8, at.name, "checksum")) {
        _ = el.attrs.orderedRemove(i);
        el.raw = null;
        return;
    };
}

/// The form packet's namespace: the form schema of the XFA version in the
/// template's namespace (`.../xfa-template/3.3/` makes `.../xfa-form/3.3/`).
fn namespace(a: Allocator, root: *const FNode) ![]const u8 {
    const prefix = "http://www.xfa.org/schema/xfa-template/";
    const template = if (root.t.el) |el| el.parent else null;
    const ns = if (template) |t| t.ns else "";
    if (!std.mem.startsWith(u8, ns, prefix)) return ns_form;
    const v = std.mem.trimEnd(u8, ns[prefix.len..], "/");
    const dot = std.mem.indexOfScalar(u8, v, '.') orelse return ns_form;
    if (dot == 0 or dot + 1 == v.len or v.len > 8) return ns_form;
    for (v, 0..) |c, i| if (i != dot and !std.ascii.isDigit(c)) return ns_form;
    return std.fmt.allocPrint(a, "http://www.xfa.org/schema/xfa-form/{s}/", .{v});
}

const WriteError = std.Io.Writer.Error || Allocator.Error;

fn writeNode(a: Allocator, w: *std.Io.Writer, n: *const FNode, depth: usize) WriteError!void {
    if (depth > max_depth) return;
    const cls = className(n.t);
    try w.print("<{s}", .{cls});
    if (n.t.name) |name| try attr(w, "name", name);
    if (n.presence) |v| try attr(w, "presence", v);
    if (n.access) |v| try attr(w, "access", v);
    var it = n.props.iterator();
    while (it.next()) |e| if (std.mem.indexOfScalar(u8, e.key_ptr.*, '.') == null and validName(e.key_ptr.*)) try attr(w, e.key_ptr.*, e.value_ptr.*);
    try w.writeAll(">");

    // Properties held by elements of the node.
    try writeProps(a, w, n);
    if (n.items) |items| {
        try writeItems(w, items.display.items, false);
        if (items.save.items.len > 0) try writeItems(w, items.save.items, true);
    }
    if (unboundValue(n)) |v| {
        try w.writeAll("<value><text>");
        try xml.escape(w, v, false);
        try w.writeAll("</text></value>");
    }
    // Members of an exclusion group are written as its fields.
    var last: ?*const TNode = null;
    for (n.children.items) |c| {
        if (c.detached) continue;
        if (c.t.kind == .subform and c.t != last and repeats(c.t)) {
            if (c.t.name) |name| {
                try w.writeAll("<instanceManager");
                const im = try std.fmt.allocPrint(a, "_{s}", .{name});
                try attr(w, "name", im);
                try w.writeAll("/>");
            }
        }
        last = c.t;
        try writeNode(a, w, c, depth + 1);
    }
    try w.print("</{s}>", .{cls});
}

fn writeItems(w: *std.Io.Writer, list: []const []const u8, save: bool) WriteError!void {
    try w.writeAll(if (save) "<items save=\"1\">" else "<items>");
    for (list) |t| {
        try w.writeAll("<text>");
        try xml.escape(w, t, false);
        try w.writeAll("</text>");
    }
    try w.writeAll("</items>");
}

/// A tree of property elements made from the node's property paths.
const PNode = struct {
    name: []const u8,
    attrs: std.ArrayList([2][]const u8) = .empty,
    text: ?[]const u8 = null,
    children: std.ArrayList(*PNode) = .empty,

    fn child(p: *PNode, a: Allocator, name: []const u8) !*PNode {
        for (p.children.items) |c| if (eql(c.name, name)) return c;
        const c = try a.create(PNode);
        c.* = .{ .name = name };
        try p.children.append(a, c);
        return c;
    }
};

fn writeProps(a: Allocator, w: *std.Io.Writer, n: *const FNode) WriteError!void {
    var top: PNode = .{ .name = "" };
    var it = n.props.iterator();
    while (it.next()) |e| {
        const path = e.key_ptr.*;
        const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse continue;
        const leaf = path[dot + 1 ..];
        var p = &top;
        var segs = std.mem.splitScalar(u8, path[0..dot], '.');
        while (segs.next()) |seg| {
            if (seg.len == 0) break;
            p = try p.child(a, seg);
        }
        if (p == &top) continue;
        if (eql(leaf, "value") and isContent(p.name)) {
            p.text = e.value_ptr.*;
        } else try p.attrs.append(a, .{ leaf, e.value_ptr.* });
    }
    for (top.children.items) |c| try writePNode(w, c, 0);
}

fn writePNode(w: *std.Io.Writer, p: *const PNode, depth: usize) WriteError!void {
    if (depth > max_prop_depth or !validName(p.name)) return;
    try w.print("<{s}", .{p.name});
    for (p.attrs.items) |at| if (validName(at[0])) try attr(w, at[0], at[1]);
    try w.writeAll(">");
    if (p.text) |t| try xml.escape(w, t, false);
    for (p.children.items) |c| try writePNode(w, c, depth + 1);
    try w.print("</{s}>", .{p.name});
}

fn attr(w: *std.Io.Writer, name: []const u8, value: []const u8) WriteError!void {
    try w.print(" {s}=\"", .{name});
    try xml.escape(w, value, true);
    try w.writeAll("\"");
}

/// An XML name made of letters (property paths come from scripts).
fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

// Helpers

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn className(t: *const TNode) []const u8 {
    return switch (t.kind) {
        .subform => "subform",
        .subform_set => "subformSet",
        .area => "area",
        .page_set => "pageSet",
        .page_area => "pageArea",
        .excl_group => "exclGroup",
        .field => "field",
    };
}

fn classOf(local: []const u8) ?xfa.Kind {
    const map = [_]struct { []const u8, xfa.Kind }{
        .{ "subform", .subform },  .{ "subformSet", .subform_set }, .{ "area", .area },
        .{ "pageSet", .page_set }, .{ "pageArea", .page_area },     .{ "exclGroup", .excl_group },
        .{ "field", .field },
    };
    for (map) |m| if (eql(local, m[0])) return m[1];
    return null;
}

/// A subform that may have more or fewer instances than one.
fn repeats(t: *const TNode) bool {
    return t.min != 1 or (t.max orelse 2) != 1;
}

/// Attributes of a container that scripts set as properties of the node.
fn isScalar(name: []const u8) bool {
    const names = [_][]const u8{ "x", "y", "w", "h", "minH", "minW", "maxH", "maxW", "layout", "locale", "anchorType", "colSpan", "relevant", "rotate", "columnWidths" };
    for (names) |s| if (eql(name, s)) return true;
    return false;
}

/// Elements whose text is their value.
fn isContent(local: []const u8) bool {
    const names = [_][]const u8{ "text", "toolTip", "speak", "exData", "decimal", "float", "integer", "date", "time", "dateTime", "boolean" };
    for (names) |s| if (eql(local, s)) return true;
    return false;
}

test "a form packet round trip" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t_root: TNode = .{ .kind = .subform, .name = "form1" };
    var t_row: TNode = .{ .kind = .subform, .name = "Row", .min = 0, .max = null };
    var t_f: TNode = .{ .kind = .field, .name = "F", .match = .none };
    var root: FNode = .{ .t = &t_root, .som = "form1[0]" };
    var rows: [2]FNode = .{ .{ .t = &t_row, .som = "form1[0].Row[0]", .parent = &root }, .{ .t = &t_row, .som = "form1[0].Row[1]", .parent = &root } };
    var fields: [2]FNode = .{ .{ .t = &t_f, .som = "form1[0].Row[0].F[0]", .parent = &rows[0] }, .{ .t = &t_f, .som = "form1[0].Row[1].F[0]", .parent = &rows[1] } };
    try root.children.appendSlice(a, &.{ &rows[0], &rows[1] });
    try rows[0].children.append(a, &fields[0]);
    try rows[1].children.append(a, &fields[1]);
    try testing.expect(!hasState(&root));
    fields[1].presence = "hidden";
    fields[1].loaded = true;
    fields[1].value = "a<b";
    try fields[1].props.put(a, "caption.value.text.value", "New");
    try fields[1].props.put(a, "border.fill.color.value", "255,0,0");
    try fields[1].props.put(a, "w", "20mm");
    try testing.expect(hasState(&root));
    const out = try write(a, &root);
    try testing.expectEqualStrings("<form xmlns=\"" ++ ns_form ++ "\"><subform name=\"form1\"><instanceManager name=\"_Row\"/>" ++
        "<subform name=\"Row\"><field name=\"F\"></field></subform>" ++
        "<subform name=\"Row\"><field name=\"F\" presence=\"hidden\" w=\"20mm\"><caption><value><text>New</text></value></caption>" ++
        "<border><fill><color value=\"255,0,0\"></color></fill></border><value><text>a&lt;b</text></value></field></subform></subform></form>\n", out);

    // Read back into a fresh form DOM.
    const doc = try xml.parse(a, out);
    var root2: FNode = .{ .t = &t_root, .som = "form1[0]" };
    var rows2: [2]FNode = .{ .{ .t = &t_row, .som = "", .parent = &root2 }, .{ .t = &t_row, .som = "", .parent = &root2 } };
    var fields2: [2]FNode = .{ .{ .t = &t_f, .som = "", .parent = &rows2[0] }, .{ .t = &t_f, .som = "", .parent = &rows2[1] } };
    try root2.children.appendSlice(a, &.{ &rows2[0], &rows2[1] });
    try rows2[0].children.append(a, &fields2[0]);
    try rows2[1].children.append(a, &fields2[1]);
    try restore(a, &root2, doc.root().?);
    try testing.expect(fields2[0].presence == null);
    try testing.expectEqualStrings("hidden", fields2[1].presence.?);
    try testing.expectEqualStrings("a<b", fields2[1].value);
    try testing.expectEqualStrings("New", fields2[1].props.get("caption.value.text.value").?);
    try testing.expectEqualStrings("255,0,0", fields2[1].props.get("border.fill.color.value").?);
    try testing.expectEqualStrings("20mm", fields2[1].props.get("w").?);

    // Names scripts made up are left out; the packet stays well formed.
    try fields[0].props.put(a, "a<b", "x");
    try fields[0].props.put(a, "caption.x y", "1");
    try fields[0].props.put(a, "bad>.value", "2");
    const out2 = try write(a, &root);
    try testing.expect(std.mem.indexOf(u8, out2, "a<b") == null and std.mem.indexOf(u8, out2, "bad>") == null and std.mem.indexOf(u8, out2, "x y") == null);
    _ = try xml.parse(a, out2);
}

// The checksum, as xfa.zig keeps it.

const testing = std.testing;
const xfachecksum = @import("xfachecksum.zig");
const Document = @import("document.zig").Document;
const obj = @import("object.zig");

fn openFixture(gpa: Allocator, name: []const u8) !*Document {
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/xfa", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    const bytes = dir.readFileAlloc(io, name, gpa, .unlimited) catch return error.SkipZigTest;
    defer gpa.free(bytes);
    return Document.open(gpa, bytes, .{});
}

/// A one-page document whose /XFA is these (name, stream) packets.
fn packetDoc(gpa: Allocator, packets: []const [2][]const u8) !*Document {
    const doc = try Document.create(gpa);
    errdefer doc.deinit();
    const a = doc.allocator();
    const page = try obj.Object.newDict(a);
    try page.dict.put(a, "MediaBox", try obj.Object.rect(a, .{ 0, 0, 200, 200 }));
    try doc.setPages(&.{try doc.add(page)});
    const af = try obj.Dict.create(a);
    try af.put(a, "Fields", try obj.Object.newArray(a, &.{}));
    var arr: std.ArrayList(obj.Object) = .empty;
    for (packets) |p| {
        try arr.append(a, obj.Object.str(p[0]));
        try arr.append(a, .{ .ref = try doc.addStream(null, p[1]) });
    }
    try af.put(a, "XFA", try obj.Object.newArray(a, arr.items));
    try (try doc.catalog()).put(a, "AcroForm", .{ .dict = af });
    return doc;
}

/// The stream of packet `name` of the /XFA array, or the one XDP stream
/// when `name` is null.
fn xfaStream(doc: *Document, name: ?[]const u8) !*obj.Stream {
    const af = (try doc.getDict(try doc.catalog(), "AcroForm")).?;
    switch ((try doc.getObj(af, "XFA")).?) {
        .stream => |s| return s,
        .array => |arr| {
            var i: usize = 0;
            while (i + 1 < arr.items.len) : (i += 2) {
                const n = switch (try doc.resolve(arr.items[i])) {
                    .string => |s| s.bytes,
                    else => continue,
                };
                if (eql(n, name.?)) return (try doc.resolve(arr.items[i + 1])).asStream().?;
            }
        },
        else => {},
    }
    return error.TestUnexpectedResult;
}

fn setStream(doc: *Document, name: ?[]const u8, bytes: []const u8) !void {
    const s = try xfaStream(doc, name);
    try s.setDecoded(doc.allocator(), try doc.allocator().dupe(u8, bytes));
}

/// Whether field `name` is hidden as the form opens.
fn isHidden(doc: *Document, name: []const u8) !bool {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const info = (try xfa.formInfo(doc, arena.allocator())).?;
    for (info.fields) |f| if (eql(f.name, name)) return f.hidden;
    return error.TestUnexpectedResult;
}

/// The checksum of the form packet in `xdp`, checked against the rest.
fn checksumOf(xdp: []const u8) ![]const u8 {
    const at = (std.mem.indexOf(u8, xdp, "<form checksum=\"") orelse return error.TestUnexpectedResult) + 16;
    if (at + xfachecksum.len >= xdp.len or xdp[at + xfachecksum.len] != '"') return error.TestUnexpectedResult;
    const sum = xdp[at..][0..xfachecksum.len];
    try testing.expect(try xfachecksum.matches(testing.allocator, sum, xdp));
    return sum;
}

test "the form packet's checksum: written, checked, and kept with the data" {
    const gpa = testing.allocator;
    const doc = try openFixture(gpa, "state.pdf");
    defer doc.deinit();
    _ = try xfa.fill(doc, gpa, &.{.{ .value = .{ .name = "form1[0].Name[0]", .value = "Ann" } }}, .{ .click = "form1.Change" });
    const bytes = try @import("writer.zig").saveToBytes(doc, gpa, .{});
    defer gpa.free(bytes);
    const saved = try Document.open(gpa, bytes, .{});
    defer saved.deinit();
    const xdp = try xfa.exportXml(saved, gpa, true);
    defer gpa.free(xdp);
    const sum = try checksumOf(xdp);
    try testing.expect(try isHidden(saved, "form1[0].Extra[0]"));

    // Filled again without scripts: the checksum follows the data, and the
    // state stays.
    _ = try xfa.fill(saved, gpa, &.{.{ .value = .{ .name = "form1[0].Name[0]", .value = "Bea" } }}, .{ .scripts = false });
    const xdp2 = try xfa.exportXml(saved, gpa, true);
    defer gpa.free(xdp2);
    try testing.expect(!eql(sum, try checksumOf(xdp2)));
    try testing.expect(try isHidden(saved, "form1[0].Extra[0]"));

    // The data changed by a program that leaves the form packet alone: the
    // state is not restored.
    const tampered = try std.mem.replaceOwned(u8, gpa, xdp2, "<Name>Bea</Name>", "<Name>Cid</Name>");
    defer gpa.free(tampered);
    try testing.expect(!eql(tampered, xdp2));
    try setStream(saved, null, tampered);
    try testing.expect(!try isHidden(saved, "form1[0].Extra[0]"));

    // A form packet without a checksum, as pdftools wrote them before, is
    // restored.
    const at = std.mem.indexOf(u8, tampered, " checksum=\"").?;
    const legacy = try std.mem.concat(gpa, u8, &.{ tampered[0..at], tampered[at + 12 + xfachecksum.len ..] });
    defer gpa.free(legacy);
    try setStream(saved, null, legacy);
    try testing.expect(try isHidden(saved, "form1[0].Extra[0]"));
}

test "the form packet's checksum in UTF-16" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // One XDP stream in UTF-16: saved so, with a checksum PDFium's way
    // (xfachecksum.zig) that holds when the form is opened again.
    const doc = try openFixture(gpa, "state.pdf");
    defer doc.deinit();
    const utf8 = try xfa.exportXml(doc, gpa, true);
    defer gpa.free(utf8);
    try setStream(doc, null, try xml.utf8ToUtf16(a, utf8, false));
    _ = try xfa.fill(doc, gpa, &.{.{ .value = .{ .name = "form1[0].Name[0]", .value = "Ann" } }}, .{ .click = "form1.Change" });
    const bytes = try @import("writer.zig").saveToBytes(doc, gpa, .{});
    defer gpa.free(bytes);
    const saved = try Document.open(gpa, bytes, .{});
    defer saved.deinit();
    const xdp = try xfa.exportXml(saved, gpa, true);
    defer gpa.free(xdp);
    try testing.expect(xfachecksum.isUtf16(xdp));
    const form = (try xml.parse(a, xdp)).root().?.child("form").?;
    const sum = form.attr("checksum") orelse return error.TestUnexpectedResult;
    try testing.expect(try xfachecksum.matches(gpa, sum, xdp));
    try testing.expect(try isHidden(saved, "form1[0].Extra[0]"));

    // An /XFA array of UTF-16 packets: the form and datasets packets
    // added are UTF-16 too.
    const pdoc = try packetDoc(gpa, &.{
        .{ "preamble", try xml.utf8ToUtf16(a, "<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\">", false) },
        .{
            "template",
            try xml.utf8ToUtf16(a,
                \\<template xmlns="http://www.xfa.org/schema/xfa-template/3.1/"><subform name="form1" restoreState="auto">
                \\ <field name="A"/><field name="B"><bind match="none"/></field>
                \\ <field name="Go"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">B.presence = "hidden";</script></event></field>
                \\</subform></template>
            , false),
        },
        .{ "postamble", try xml.utf8ToUtf16(a, "</xdp:xdp>", false) },
    });
    defer pdoc.deinit();
    _ = try xfa.click(pdoc, gpa, "form1.Go", .{});
    try testing.expect(std.mem.startsWith(u8, (try xfaStream(pdoc, "form")).data, "\xFF\xFE"));
    try testing.expect(std.mem.startsWith(u8, (try xfaStream(pdoc, "datasets")).data, "\xFF\xFE"));
    const pxdp = try xfa.exportXml(pdoc, gpa, true);
    defer gpa.free(pxdp);
    const pform = (try xml.parse(a, (try xfaStream(pdoc, "form")).data)).root().?;
    try testing.expect(try xfachecksum.matches(gpa, pform.attr("checksum") orelse return error.TestUnexpectedResult, pxdp));
    try testing.expect(try isHidden(pdoc, "form1[0].B[0]"));
}

test "the form packet's checksum in an /XFA array" {
    const gpa = testing.allocator;
    const doc = try packetDoc(gpa, &.{
        .{ "preamble", "<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\">" },
        .{
            "template",
            \\<template xmlns="http://www.xfa.org/schema/xfa-template/3.1/"><subform name="form1" restoreState="auto">
            \\ <field name="A"/><field name="B"><bind match="none"/></field>
            \\ <field name="Go"><ui><button/></ui><event activity="click"><script contentType="application/x-javascript">B.presence = "hidden";</script></event></field>
            \\</subform></template>
        },
        .{ "postamble", "</xdp:xdp>" },
    });
    defer doc.deinit();
    // No data: a datasets packet is added for the checksum to cover.
    _ = try xfa.click(doc, gpa, "form1.Go", .{});
    const form = (try xfaStream(doc, "form")).data;
    try testing.expect(std.mem.startsWith(u8, form, "<form checksum=\""));
    try testing.expect(std.mem.indexOf(u8, form, " xmlns=\"http://www.xfa.org/schema/xfa-form/3.1/\">") != null);
    const xdp = try xfa.exportXml(doc, gpa, true);
    defer gpa.free(xdp);
    _ = try checksumOf(xdp);
    try testing.expect(try isHidden(doc, "form1[0].B[0]"));

    // Other data in the datasets packet: the state is not restored.
    try setStream(doc, "datasets", "<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data><form1><A>x</A></form1></xfa:data></xfa:datasets>");
    try testing.expect(!try isHidden(doc, "form1[0].B[0]"));
}
