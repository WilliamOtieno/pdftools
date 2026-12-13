//! XFA data descriptions (XFA 3.3 chapter 21): the `dd:dataDescription`
//! in the datasets packet, a picture of the data's structure with
//! `dd:` markup (namespace http://ns.adobe.com/data-description/).
//!
//! The one named as the template's root subform is the default (else the
//! first). Its root element describes the record. xfa.zig uses it:
//!   - in binding (consumeData), only when a form node has no match of
//!     any kind: the data node is created where the description puts a
//!     node of that name (in the scope, its parent or grandparent);
//!   - for new data elements: the description's namespace, its order
//!     among their siblings (`dd:model` ordered and choice; unordered
//!     keeps binding order), and the attributes `dd:reqAttrs` names,
//!     written empty;
//!   - for null (empty) values, by `dd:nullType` (inherited): `empty`
//!     writes an empty element, `exclude` writes nothing for a new one,
//!     `xsi` writes `xsi:nil="true"`.
//! On input only `xsi:nil` matters: `xsi:nil="true"` makes a value null
//! whatever the element holds, with or without a description.
//!
//! `dd:minOccur`, `dd:maxOccur`, `dd:association` and `dd:primaryKey`
//! (relational data, for static forms) do not change binding or output.

const std = @import("std");
const xml = @import("xml.zig");

pub const ns_dd = "http://ns.adobe.com/data-description/";
pub const ns_xsi = "http://www.w3.org/2001/XMLSchema-instance";
/// The namespace XFA 2.x used for xsi (the XFA spec gives both).
pub const ns_xsi_2000 = "http://www.w3.org/2000/10/XMLSchema-instance";

/// How deep dd:group elements may nest.
const max_group_depth = 32;

pub const NullType = enum { empty, exclude, xsi };

pub const Model = enum { ordered, unordered, choice };

/// The data description of a datasets packet: the one named `name` (the
/// root subform's name), else the first.
pub fn find(datasets: *const xml.Node, name: ?[]const u8) ?*const xml.Node {
    var first: ?*const xml.Node = null;
    for (datasets.children.items) |c| {
        if (!c.is(ns_dd, "dataDescription")) continue;
        if (name) |n| if (std.mem.eql(u8, c.attr("name") orelse "", n)) return c;
        if (first == null) first = c;
    }
    return first;
}

/// The described node called `name` under description node `d`, looking
/// inside dd:group elements.
pub fn child(d: *const xml.Node, name: []const u8) ?*const xml.Node {
    return childIn(d, name, 0);
}

fn childIn(d: *const xml.Node, name: []const u8, depth: usize) ?*const xml.Node {
    if (depth > max_group_depth) return null;
    for (d.children.items) |c| {
        if (c.kind != .element) continue;
        if (isGroupMarkup(c)) {
            if (childIn(c, name, depth + 1)) |x| return x;
        } else if (std.mem.eql(u8, c.localName(), name)) return c;
    }
    return null;
}

/// The place of `name` among the nodes `d` describes (groups looked
/// into); null when it describes none of that name.
pub fn rank(d: *const xml.Node, name: []const u8) ?usize {
    var k: usize = 0;
    return rankIn(d, name, &k, 0);
}

fn rankIn(d: *const xml.Node, name: []const u8, k: *usize, depth: usize) ?usize {
    if (depth > max_group_depth) return null;
    for (d.children.items) |c| {
        if (c.kind != .element) continue;
        if (isGroupMarkup(c)) {
            if (rankIn(c, name, k, depth + 1)) |x| return x;
            continue;
        }
        if (std.mem.eql(u8, c.localName(), name)) return k.*;
        k.* += 1;
    }
    return null;
}

/// A `dd:group`: groups described nodes without an element of its own.
fn isGroupMarkup(n: *const xml.Node) bool {
    return n.is(ns_dd, "group");
}

/// Does the description describe a data group (rather than a value)?
pub fn describesGroup(n: *const xml.Node) bool {
    if (n.attrLocal("dataNode")) |k| return std.mem.eql(u8, k, "dataGroup");
    return n.hasElementChildren();
}

/// A dd: attribute of `n`.
pub fn ddAttr(n: *const xml.Node, local: []const u8) ?[]const u8 {
    for (n.attrs.items) |at| {
        const i = std.mem.indexOfScalar(u8, at.name, ':') orelse continue;
        if (!std.mem.eql(u8, at.name[i + 1 ..], local)) continue;
        if (std.mem.eql(u8, n.lookupNamespace(at.name[0..i]) orelse "", ns_dd)) return at.value;
    }
    return null;
}

/// The null type of a described node: its own dd:nullType, else the
/// nearest ancestor's, else `empty`.
pub fn nullType(n: *const xml.Node) NullType {
    var cur: ?*const xml.Node = n;
    var steps: usize = 0;
    while (cur) |c| : (cur = c.parent) {
        steps += 1;
        if (c.kind != .element or steps > xml.max_depth) break;
        if (ddAttr(c, "nullType")) |v| return std.meta.stringToEnum(NullType, v) orelse .empty;
        if (c.is(ns_dd, "dataDescription")) break;
    }
    return .empty;
}

pub fn model(n: *const xml.Node) Model {
    const v = ddAttr(n, "model") orelse return .ordered;
    return std.meta.stringToEnum(Model, v) orelse .ordered;
}

/// The attribute names dd:reqAttrs lists ("" when none).
pub fn reqAttrs(n: *const xml.Node) []const u8 {
    return ddAttr(n, "reqAttrs") orelse "";
}

/// Is the element marked null (`xsi:nil="true"`)?
pub fn isNil(el: *const xml.Node) bool {
    return std.mem.eql(u8, nilAttr(el) orelse return false, "true");
}

/// The value of the element's xsi:nil attribute.
pub fn nilAttr(el: *const xml.Node) ?[]const u8 {
    for (el.attrs.items) |at| {
        const i = std.mem.indexOfScalar(u8, at.name, ':') orelse continue;
        if (!std.mem.eql(u8, at.name[i + 1 ..], "nil")) continue;
        const ns = el.lookupNamespace(at.name[0..i]) orelse continue;
        if (std.mem.eql(u8, ns, ns_xsi) or std.mem.eql(u8, ns, ns_xsi_2000)) return at.value;
    }
    return null;
}

/// The qualified name of the element's xsi:nil attribute, when it has one.
pub fn nilName(el: *const xml.Node) ?[]const u8 {
    for (el.attrs.items) |at| {
        const i = std.mem.indexOfScalar(u8, at.name, ':') orelse continue;
        if (!std.mem.eql(u8, at.name[i + 1 ..], "nil")) continue;
        const ns = el.lookupNamespace(at.name[0..i]) orelse continue;
        if (std.mem.eql(u8, ns, ns_xsi) or std.mem.eql(u8, ns, ns_xsi_2000)) return at.name;
    }
    return null;
}

/// Does the description (or anything in it) use dd:reqAttrs? Bounded by
/// `budget` elements.
pub fn usesReqAttrs(d: *const xml.Node, budget: *usize) bool {
    if (budget.* == 0) return false;
    budget.* -= 1;
    if (d.kind != .element) return false;
    if (ddAttr(d, "reqAttrs") != null) return true;
    for (d.children.items) |c| if (usesReqAttrs(c, budget)) return true;
    return false;
}

const testing = std.testing;

test "data description lookups" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const doc = try xml.parse(arena.allocator(),
        \\<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
        \\<dd:dataDescription xmlns:dd="http://ns.adobe.com/data-description/" name="other"><x/></dd:dataDescription>
        \\<dd:dataDescription xmlns:dd="http://ns.adobe.com/data-description/" name="order" dd:nullType="xsi">
        \\ <po:order xmlns:po="urn:po">
        \\  <po:orderid/>
        \\  <dd:group dd:model="choice"><po:phone/><po:fax/></dd:group>
        \\  <po:customer dd:reqAttrs="custid" dd:nullType="exclude"><po:lastname/></po:customer>
        \\  <po:item dd:maxOccur="-1" dd:model="unordered"><po:desc/></po:item>
        \\ </po:order>
        \\</dd:dataDescription>
        \\<xfa:data><order xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><a xsi:nil="true">v</a><b xsi:nil="false"/></order></xfa:data>
        \\</xfa:datasets>
    );
    const ds = doc.root().?;
    const dd = find(ds, "order").?;
    try testing.expectEqualStrings("order", dd.attr("name").?);
    try testing.expectEqualStrings("other", find(ds, "nothing").?.attr("name").?);
    const order = child(dd, "order").?;
    try testing.expectEqualStrings("urn:po", order.ns);
    try testing.expect(describesGroup(order));
    try testing.expectEqual(@as(?usize, 0), rank(order, "orderid"));
    try testing.expectEqual(@as(?usize, 2), rank(order, "fax"));
    try testing.expectEqual(@as(?usize, 3), rank(order, "customer"));
    try testing.expect(rank(order, "nothing") == null);
    try testing.expect(child(order, "fax") != null);
    const cust = child(order, "customer").?;
    try testing.expectEqualStrings("custid", reqAttrs(cust));
    try testing.expectEqual(NullType.exclude, nullType(child(cust, "lastname").?));
    try testing.expectEqual(NullType.xsi, nullType(child(order, "orderid").?));
    try testing.expectEqual(Model.unordered, model(child(order, "item").?));
    try testing.expectEqual(Model.ordered, model(order));
    try testing.expect(!describesGroup(child(order, "orderid").?));
    var budget: usize = 100;
    try testing.expect(usesReqAttrs(dd, &budget));
    const data = ds.child("data").?.child("order").?;
    try testing.expect(isNil(data.child("a").?));
    try testing.expect(!isNil(data.child("b").?));
    try testing.expectEqualStrings("xsi:nil", nilName(data.child("b").?).?);
}
