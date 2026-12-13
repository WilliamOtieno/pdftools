//! Prototypes of an XFA template (XFA 3.3, "Prototypes"): an element with
//! `use` or `usehref` takes what it does not say itself from another
//! element of the same class, its prototype.
//!
//!   use="#id"                  the element with that id
//!   use="som"                  a SOM expression ($template.form1.#proto.x,
//!                              or a name found from the element's
//!                              ancestors)
//!   usehref="#id", ".#id"      the element with that id
//!   usehref="#som(expr)"       a SOM expression, as for use
//!   usehref=".#som(expr)"
//!
//! The element gets the prototype's attributes it lacks, and its
//! children: a property it lacks (font, border, caption ...) is copied, a
//! property it has inherits from the prototype's in turn, and repeating
//! children (fields, draws, subforms, events, edges, items ...) are added
//! after its own, as PDF.js does. A prototype may itself use another; a
//! cycle stops the chain. Fragments in other files (`usehref` with a file
//! name) cannot be read and are left out: the element keeps only what it
//! says itself.
//!
//! `expand` works on a copy of the template, which the form's packets
//! never see (they are saved as they were).

const std = @import("std");
const xml = @import("xml.zig");

const Allocator = std.mem.Allocator;
const Node = xml.Node;

pub const Error = error{TooComplex} || Allocator.Error;

/// Most elements copied from prototypes in one template, beyond its own.
pub const max_copied = 200_000;
const max_chain = 32;
const max_depth = 256;
/// Most nested applications of prototypes at once (each a prototype of an
/// element inside the last), and most attributes and children looked at.
const max_nesting = 512;
const max_work = 4_000_000;

/// `template` (the `<template>` element) with its prototypes applied: a
/// copy when it has any, else itself. Memory comes from `a`.
pub fn expand(a: Allocator, template: *const Node) Error!*const Node {
    if (!usesAny(template, 0)) return template;
    var x: Expander = .{ .a = a };
    const copy = try x.clone(template, null, 0);
    try x.index(copy, 0);
    try x.walk(copy, 0);
    return copy;
}

fn usesAny(n: *const Node, depth: usize) bool {
    if (depth > max_depth or n.kind != .element) return false;
    if (refOf(n) != null) return true;
    for (n.children.items) |c| if (usesAny(c, depth + 1)) return true;
    return false;
}

const Expander = struct {
    a: Allocator,
    ids: std.StringHashMapUnmanaged(*Node) = .empty,
    /// Elements whose prototypes are applied (or being applied).
    done: std.AutoHashMapUnmanaged(*const Node, void) = .empty,
    active: std.AutoHashMapUnmanaged(*const Node, void) = .empty,
    copied: usize = 0,
    nesting: usize = 0,
    work: usize = 0,
    root: ?*Node = null,

    fn clone(x: *Expander, n: *const Node, parent: ?*Node, depth: usize) Error!*Node {
        if (depth > max_depth) return error.TooComplex;
        const c = try x.a.create(Node);
        c.* = n.*;
        c.parent = parent;
        c.attrs = .empty;
        try c.attrs.appendSlice(x.a, n.attrs.items);
        c.children = .empty;
        try c.children.ensureTotalCapacity(x.a, n.children.items.len);
        for (n.children.items) |ch| c.children.appendAssumeCapacity(try x.clone(ch, c, depth + 1));
        return c;
    }

    /// Note the ids, and count the elements that use prototypes.
    fn index(x: *Expander, n: *Node, depth: usize) Error!void {
        if (depth > max_depth) return error.TooComplex;
        if (n.kind != .element) return;
        if (x.root == null) x.root = n;
        if (n.attr("id")) |id| if (id.len > 0) {
            const gop = try x.ids.getOrPut(x.a, id);
            if (!gop.found_existing) gop.value_ptr.* = n;
        };
        for (n.children.items) |c| try x.index(c, depth + 1);
    }

    fn walk(x: *Expander, n: *Node, depth: usize) Error!void {
        if (depth > max_depth) return error.TooComplex;
        if (n.kind != .element) return;
        try x.apply(n, 0);
        // Children copied in are walked too (their own `use`).
        var i: usize = 0;
        while (i < n.children.items.len) : (i += 1) try x.walk(n.children.items[i], depth + 1);
    }

    /// Apply the prototype chain of `n`. Its use and usehref are then
    /// dropped, so that copies of it do not apply them again.
    fn apply(x: *Expander, n: *Node, chain: usize) Error!void {
        if (x.done.contains(n)) return;
        const ref = refOf(n) orelse return;
        if (chain > max_chain or x.active.contains(n)) return;
        x.nesting += 1;
        defer x.nesting -= 1;
        if (x.nesting > max_nesting) return error.TooComplex;
        try x.active.put(x.a, n, {});
        defer _ = x.active.remove(n);
        defer dropRefs(n);
        try x.done.put(x.a, n, {});
        const proto = x.resolve(n, ref) orelse return;
        if (proto == n or !std.mem.eql(u8, proto.localName(), n.localName())) return;
        // The prototype first gets its own prototypes.
        try x.apply(proto, chain + 1);
        try x.inherit(n, proto, 0);
    }

    /// Give `n` what it lacks of `proto`.
    fn inherit(x: *Expander, n: *Node, proto: *const Node, depth: usize) Error!void {
        if (depth > max_depth) return error.TooComplex;
        x.work += proto.attrs.items.len * (n.attrs.items.len + 1) + proto.children.items.len * (n.children.items.len + 1);
        if (x.work > max_work) return error.TooComplex;
        n.raw = null;
        for (proto.attrs.items) |at| {
            const local = localPart(at.name);
            if (std.mem.eql(u8, local, "id") or std.mem.eql(u8, local, "use") or std.mem.eql(u8, local, "usehref")) continue;
            if (n.attr(at.name) == null) try n.attrs.append(x.a, .{ .name = at.name, .value = at.value });
        }
        // Text: an element that has none takes the prototype's.
        if (!hasContent(n) and hasContent(proto)) {
            for (proto.children.items) |c| if (c.kind == .text or c.kind == .cdata) {
                try n.children.append(x.a, try x.copy(c, n));
            };
        }
        const own_count = n.children.items.len;
        for (proto.children.items) |pc| {
            if (pc.kind != .element) continue;
            const local = pc.localName();
            if (repeats(local)) {
                try n.children.append(x.a, try x.copy(pc, n));
                continue;
            }
            // A property: inherited by the element's own, else copied,
            // unless the element has another of the same choice.
            var own: ?*Node = null;
            for (n.children.items[0..own_count]) |c| if (c.kind == .element and std.mem.eql(u8, c.localName(), local)) {
                own = c;
                break;
            };
            if (own) |o| {
                if (refOf(o) != null) try x.apply(o, 0);
                try x.inherit(o, pc, depth + 1);
            } else if (!hasChoice(n.children.items[0..own_count], n.localName(), local)) {
                try n.children.append(x.a, try x.copy(pc, n));
            }
        }
    }

    fn copy(x: *Expander, n: *const Node, parent: *Node) Error!*Node {
        x.copied += count(n, 0);
        if (x.copied > max_copied) return error.TooComplex;
        return x.clone(n, parent, 0);
    }

    fn resolve(x: *Expander, n: *const Node, ref: Ref) ?*Node {
        return switch (ref) {
            .id => |id| x.ids.get(id),
            .som => |expr| x.som(n, expr),
            .external => null,
        };
    }

    /// A template SOM expression: absolute ($template...., xfa.template....)
    /// or found from the ancestors of `n`.
    fn som(x: *Expander, n: *const Node, expr0: []const u8) ?*Node {
        var expr = std.mem.trim(u8, expr0, " \t\r\n");
        var start: ?*Node = null;
        for ([_][]const u8{ "$template", "xfa.template" }) |p| if (std.mem.startsWith(u8, expr, p)) {
            expr = expr[p.len..];
            if (expr.len > 0 and expr[0] == '.') expr = expr[1..];
            start = x.root;
        };
        if (start) |s| return path(s, expr);
        // From the nearest ancestor where the first step names a child.
        var up = n.parent;
        while (up) |u| : (up = u.parent) if (path(u, expr)) |hit| return hit;
        return null;
    }
};

/// Follow the steps of `expr` down from `from`.
fn path(from: *Node, expr: []const u8) ?*Node {
    var cur = from;
    var it = std.mem.splitScalar(u8, expr, '.');
    var steps: usize = 0;
    while (it.next()) |step0| {
        steps += 1;
        if (steps > max_depth) return null;
        var step = step0;
        var want: usize = 0;
        if (std.mem.indexOfScalar(u8, step, '[')) |b| {
            const e = std.mem.indexOfScalarPos(u8, step, b, ']') orelse return null;
            want = std.fmt.parseInt(usize, std.mem.trim(u8, step[b + 1 .. e], " "), 10) catch return null;
            step = step[0..b];
        }
        if (step.len == 0) return null;
        var seen: usize = 0;
        var next: ?*Node = null;
        for (cur.children.items) |c| {
            if (c.kind != .element) continue;
            const hit = if (step[0] == '#') std.mem.eql(u8, c.localName(), step[1..]) else std.mem.eql(u8, c.attr("name") orelse "", step);
            if (!hit) continue;
            if (seen == want) {
                next = c;
                break;
            }
            seen += 1;
        }
        cur = next orelse return null;
    }
    return if (cur == from) null else cur;
}

const Ref = union(enum) { id: []const u8, som: []const u8, external };

/// What `n` names as its prototype (usehref before use).
fn refOf(n: *const Node) ?Ref {
    if (n.attr("usehref")) |h0| {
        const h = std.mem.trim(u8, h0, " \t\r\n");
        if (h.len > 0) {
            const hash = std.mem.indexOfScalar(u8, h, '#') orelse return .external;
            const file = h[0..hash];
            if (!(file.len == 0 or std.mem.eql(u8, file, "."))) return .external;
            const frag = h[hash + 1 ..];
            if (std.mem.startsWith(u8, frag, "som(") and std.mem.endsWith(u8, frag, ")")) return .{ .som = frag[4 .. frag.len - 1] };
            if (frag.len == 0) return .external;
            return .{ .id = frag };
        }
    }
    if (n.attr("use")) |use0| {
        const u = std.mem.trim(u8, use0, " \t\r\n");
        if (u.len == 0) return null;
        if (u[0] == '#') return .{ .id = u[1..] };
        return .{ .som = u };
    }
    return null;
}

fn dropRefs(n: *Node) void {
    var i: usize = 0;
    while (i < n.attrs.items.len) {
        const local = localPart(n.attrs.items[i].name);
        if (std.mem.eql(u8, local, "use") or std.mem.eql(u8, local, "usehref")) {
            _ = n.attrs.orderedRemove(i);
        } else i += 1;
    }
}

fn localPart(name: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, name, ':')) |i| name[i + 1 ..] else name;
}

fn hasContent(n: *const Node) bool {
    for (n.children.items) |c| if ((c.kind == .text or c.kind == .cdata) and std.mem.trim(u8, c.text, " \t\r\n").len > 0) return true;
    return false;
}

fn count(n: *const Node, depth: usize) usize {
    if (depth > max_depth) return 1;
    var total: usize = 1;
    for (n.children.items) |c| total += count(c, depth + 1);
    return total;
}

/// Children an element may have many of: containers, content, events,
/// edges, corners, list items.
fn repeats(local: []const u8) bool {
    const names = [_][]const u8{
        "area",        "draw",  "exclGroup", "field",       "subform",     "subformSet", "pageArea", "pageSet",
        "contentArea", "event", "proto",     "setProperty", "breakBefore", "breakAfter", "connect",  "bindItems",
        "items",       "edge",  "corner",    "script",      "traverse",
    };
    for (names) |s| if (std.mem.eql(u8, local, s)) return true;
    return false;
}

/// Children of which an element has one of a kind: a value's content, a
/// ui's widget, a fill's pattern, an event's action.
fn hasChoice(own: []const *Node, parent: []const u8, local: []const u8) bool {
    const groups = [_]struct { []const u8, []const []const u8 }{
        .{ "value", &.{ "arc", "boolean", "date", "dateTime", "decimal", "exData", "float", "image", "integer", "line", "rectangle", "text", "time" } },
        .{ "ui", &.{ "barcode", "button", "checkButton", "choiceList", "dateTimeEdit", "defaultUi", "imageEdit", "numericEdit", "passwordEdit", "signature", "textEdit" } },
        .{ "fill", &.{ "linear", "pattern", "radial", "solid", "stipple" } },
        .{ "event", &.{ "execute", "script", "signData", "submit" } },
        .{ "items", &.{ "boolean", "date", "dateTime", "decimal", "exData", "float", "image", "integer", "text", "time" } },
    };
    for (groups) |g| {
        if (!std.mem.eql(u8, parent, g[0])) continue;
        var member = false;
        for (g[1]) |m| member = member or std.mem.eql(u8, m, local);
        if (!member) return false;
        for (own) |c| if (c.kind == .element) for (g[1]) |m| if (std.mem.eql(u8, c.localName(), m)) return true;
        return false;
    }
    return false;
}

test "prototypes: attributes, properties, children, chains and cycles" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try xml.parse(a,
        \\<template><subform name="form1">
        \\ <proto>
        \\  <field id="base" w="40mm" h="9mm"><font typeface="Arial" size="10pt"/><ui><textEdit/></ui>
        \\   <caption reserve="20mm"><value><text>Base</text></value></caption></field>
        \\  <field id="money" use="#base"><ui><numericEdit/></ui><value><decimal/></value></field>
        \\  <font id="big" size="14pt"/>
        \\  <subform id="row" layout="lr-tb"><field name="P"/><field name="Q"/></subform>
        \\  <field id="loopA" use="#loopB" x="1"/><field id="loopB" use="#loopA" y="2"/>
        \\ </proto>
        \\ <field name="Amount" usehref="#money" w="50mm"><caption><value><text>Amount</text></value></caption></field>
        \\ <field name="Named" use="$template.form1.#proto.#field[0]"/>
        \\ <field name="Big"><font use="#big" typeface="Courier"/></field>
        \\ <subform name="Line" usehref=".#som($template.form1.#proto.#subform[0])"><field name="R"/></subform>
        \\ <field name="Ext" usehref="lib.xdp#base"/>
        \\ <field name="L" use="#loopA"/>
        \\</subform></template>
    );
    const t: *Node = @constCast(try expand(a, doc.root().?));
    const form1 = t.child("subform").?;
    // The original is untouched.
    try testing.expect(doc.root().?.child("subform").?.children.items.len == form1.children.items.len);
    const find = struct {
        fn f(p: *Node, name: []const u8) *Node {
            for (p.children.items) |c| if (c.kind == .element and std.mem.eql(u8, c.attr("name") orelse "", name)) return c;
            unreachable;
        }
    }.f;
    const amount = find(form1, "Amount");
    try testing.expectEqualStrings("50mm", amount.attr("w").?);
    try testing.expectEqualStrings("9mm", amount.attr("h").?);
    try testing.expectEqualStrings("Arial", amount.child("font").?.attr("typeface").?);
    try testing.expect(amount.child("ui").?.child("numericEdit") != null);
    try testing.expect(amount.child("ui").?.child("textEdit") == null);
    try testing.expect(amount.child("value").?.child("decimal") != null);
    try testing.expectEqualStrings("20mm", amount.child("caption").?.attr("reserve").?);
    try testing.expectEqualStrings("Amount", try amount.child("caption").?.child("value").?.child("text").?.textContent(a));
    try testing.expectEqualStrings("40mm", find(form1, "Named").attr("w").?);
    const big = find(form1, "Big").child("font").?;
    try testing.expectEqualStrings("Courier", big.attr("typeface").?);
    try testing.expectEqualStrings("14pt", big.attr("size").?);
    const line = find(form1, "Line");
    try testing.expectEqualStrings("lr-tb", line.attr("layout").?);
    var names: std.ArrayList(u8) = .empty;
    for (line.children.items) |c| if (c.kind == .element) try names.appendSlice(a, c.attr("name") orelse "?");
    try testing.expectEqualStrings("RPQ", names.items);
    try testing.expect(find(form1, "Ext").attr("w") == null);
    const l = find(form1, "L");
    try testing.expectEqualStrings("1", l.attr("x").?);
    try testing.expectEqualStrings("2", l.attr("y").?);
}

test "prototypes that multiply stop" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "<template><subform name=\"form1\"><proto><subform id=\"p0\"><draw/></subform>");
    for (1..40) |i| try src.print(a, "<subform id=\"p{d}\"><subform use=\"#p{d}\"/><subform use=\"#p{d}\"/></subform>", .{ i, i - 1, i - 1 });
    try src.appendSlice(a, "</proto><subform use=\"#p39\"/></subform></template>");
    const doc = try xml.parse(a, src.items);
    try testing.expectError(error.TooComplex, expand(a, doc.root().?));
}
