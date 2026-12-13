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
//! Once the values are written, the form's scripts run (xfascript.zig)
//! over a form DOM built while binding, when the template has any; the
//! values they change go into the data and the AcroForm fields. With
//! `restoreState="auto"` on the root subform, what they change in how the
//! form looks is saved in the form packet and read back when the form is
//! bound again (xfastate.zig), while the packet's checksum matches the
//! template and datasets as stored (xfachecksum.zig): each save of the
//! form packet or the datasets sets it again.
//!
//! Prototypes (`use`, `usehref`) are applied first (xfaproto.zig), with
//! template fragments in other files read through doc.xfa_fragments
//! (`inlineFragments` puts them into the template packet of a copy meant
//! for viewers that read only the PDF, such as PDF.js). XML
//! attributes of data elements are data values too, as XFA loads them
//! (`contains="metaData"`): normal binding passes them over, data
//! references and global fields reach them.
//!
//! The root subform's `mergeMode` picks the merge (XFA 3.3 p.200):
//!   - consumeData (the default): a data node binds by name to one form
//!     node only, and a field may match data one or two levels up (a
//!     scope match); a subform's `[*]` data reference skips the groups
//!     bound already;
//!   - matchTemplate: only direct matches, and data already bound by name
//!     under another parent subform binds again (the fields share it);
//!     under the same parent subform each node still takes its own.
//! With either, a data reference may bind data bound already.
//!
//! A data description in the datasets packet (xfadd.zig) places data
//! nodes the merge creates, and decides the namespace, order, required
//! attributes and null form of new data. `xsi:nil="true"` makes a value
//! null.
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
const xfascript = @import("xfascript.zig");
const xfastate = @import("xfastate.zig");
const xfachecksum = @import("xfachecksum.zig");
const xfaproto = @import("xfaproto.zig");
const xfadd = @import("xfadd.zig");
const Document = document.Document;
const Object = obj.Object;
const Array = obj.Array;
const Stream = obj.Stream;
const FieldValue = forms.FieldValue;

pub const ns_datasets = "http://www.xfa.org/schema/xfa-data/1.0/";

/// NoXfa: the document has no XFA form. InvalidXfa: a packet is not XML,
/// or a needed one is missing. TooComplex: the XFA nests deeper than
/// xml.max_depth, or merging it would take more than the limits below.
pub const Error = error{ NoXfa, InvalidXfa, TooComplex } || document.Error || xml.Error;

/// Why an XFA form could not be used, for messages.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.NoXfa => "there is no XFA form",
        error.TooComplex, error.TooDeep => "the XFA form is nested too deeply or too large",
        error.OutOfMemory => "out of memory",
        else => "the XFA form is damaged",
    };
}

// Limits, so that hostile forms fail quickly instead of exhausting time
// or memory. Real forms stay far below them.

/// Deepest template nesting followed (the XML nesting limit keeps
/// templates within it).
const max_depth = xml.max_depth;
/// Deepest data node created: room within xml.max_depth for the xdp,
/// datasets and data elements above it and `<value>` elements below.
const max_data_depth = xml.max_depth - 4;
/// Work one merge may do, counted in nodes created (a field instance also
/// counts its items and the length of its name): room for a few hundred
/// thousand fields, and a stop (at a few hundred MB) for templates whose
/// `occur` counts multiply.
const max_work = 1 << 20;
/// Of that, the work one merge may spend on subform instances that
/// neither the data nor the template holds: those `occur` min and initial
/// ask for past the data's groups (and the first), and those scripts add,
/// with what they hold.
/// Such instances cost memory (about 20 KB for a row of four fields with
/// scripts, when laid out) without the input growing, so `<occur
/// min="36000"/>` alone is refused rather than taking most of a GB; this
/// leaves room for about 3,000 rows of four fields (some 70 MB laid out).
const max_made = 1 << 16;
/// Memory a form may take: its merge, form DOM and data, what its scripts
/// keep, its layout (xfalayout.zig) and the list of its fields, counted as
/// their allocators hand it out (Meter). The work limits count nodes, but
/// a node costs from tens of bytes to a few KB, and the rows of a large
/// data packet (some 10 KB each for a row of four fields, laid out with
/// its scripts) are bounded by nothing else: 40,000 empty groups took
/// some 900 MB. Past it the form is refused, as for the other limits.
/// Room for some 20,000 such rows, and pdftools stays near 350 MB.
pub const max_bytes = 256 << 20;
/// Data nodes the `..` searches of one merge may look at.
const max_search = 1 << 24;
/// Most data nodes an index (`Item[n]`) may create past the existing ones.
const max_gap = 1 << 16;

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

/// Put the parts of the template that come from fragment files into the
/// document's template packet (with its prototypes applied, and `use`
/// and `usehref` taken out, also those to files that could not be read),
/// for viewers that read only the PDF, such as PDF.js's XFA layer, which
/// fails on a usehref to another file. A field or draw whose prototype
/// could not be read gets a size (xfaproto.expandForView). Done on a copy
/// of the document meant for viewing. false when the template names no
/// fragment files (the document is left as it was).
pub fn inlineFragments(doc: *Document, gpa: Allocator) Error!bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const da = doc.allocator();
    const src = (try source(doc)) orelse return false;
    switch (src) {
        .single => |s| {
            const bytes = try doc.decodeStream(s);
            const d = xml.parse(a, bytes) catch |err| return mapXml(err);
            const root = d.root() orelse return false;
            const t = root.child("template") orelse return false;
            const res = try xfaproto.expandForView(a, t, doc.xfa_fragments);
            if (res.read == 0 and res.missing.len == 0) return false;
            const copy: *xml.Node = @constCast(res.template);
            try dropUses(copy, 0);
            const i = root.indexOf(t) orelse return false;
            root.children.items[i] = copy;
            copy.parent = root;
            try fitsView(a, d.node, bytes.len);
            try s.setDecoded(da, try da.dupe(u8, try d.toBytes(a)));
        },
        .packets => |arr| {
            const s = (try packetStream(doc, arr, "template")) orelse return false;
            const bytes = try doc.decodeStream(s);
            const d = xml.parse(a, bytes) catch |err| return mapXml(err);
            const t = d.root() orelse return false;
            const res = try xfaproto.expandForView(a, t, doc.xfa_fragments);
            if (res.read == 0 and res.missing.len == 0) return false;
            const copy: *xml.Node = @constCast(res.template);
            try dropUses(copy, 0);
            try fitsView(a, copy, bytes.len);
            var out: Writer.Allocating = .init(a);
            xml.writeNode(a, &out.writer, copy) catch return error.OutOfMemory;
            try s.setDecoded(da, try da.dupe(u8, out.written()));
        },
    }
    return true;
}

/// Whether `n` written out (the template with its prototypes applied)
/// stays within what was stored (`stored` bytes) and twice
/// xfaproto.max_copied_bytes, which the copies' text and attributes
/// already keep to: escaped characters (`&` as `&amp;`) and tags make
/// them longer written out. Measured without keeping what is written;
/// error.TooComplex past it.
fn fitsView(a: Allocator, n: *const xml.Node, stored: usize) Error!void {
    var buf: [4096]u8 = undefined;
    var count: Writer.Discarding = .init(&buf);
    xml.writeNode(a, &count.writer, n) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.TooComplex,
    };
    if (count.fullCount() > stored +| 2 * xfaproto.max_copied_bytes) return error.TooComplex;
}

/// Reads the image an href names, for inlineImages (null: nothing, or
/// more than `limit` bytes). The same image read again should be the
/// same bytes, not read (or decoded) again.
pub const ImageReader = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, a: Allocator, href: []const u8, limit: usize) Error!?[]const u8,
};

/// Most base64 text inlineImages puts in, in all.
pub const max_inlined_images: usize = 64 << 20;

/// Put the images the form names by href into a copy of the document
/// meant for viewing, as the base64 content of their elements, for
/// viewers that read nothing but the PDF, such as PDF.js's XFA layer:
/// those of the template (draws, fields' default values, prototypes),
/// whose href is then dropped and contentType set, and those of image
/// fields bound to data (dataImageHref: the data element's href, or
/// content that names a file; data held as raw bytes is put in as
/// base64 too). Image fields get imageEdit data="embed", without which
/// PDF.js draws no image in them. Hrefs `reader` cannot read, and files
/// that are not PNG, JPEG, GIF, BMP or TIFF images, stay as they are;
/// content PDF.js cannot decode as base64 (where an image was not read)
/// is left out, as PDF.js fails on the whole form for it. false when
/// nothing changed.
pub fn inlineImages(doc: *Document, gpa: Allocator, reader: ImageReader) Error!bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const da = doc.allocator();
    var budget: usize = max_inlined_images;
    var changed = false;
    // The template.
    const src = (try source(doc)) orelse return false;
    const s, const t = switch (src) {
        .single => |s| blk: {
            const d = xml.parse(a, try doc.decodeStream(s)) catch |err| return mapXml(err);
            const root = d.root() orelse return false;
            break :blk .{ s, .{ d, root.child("template") orelse return false } };
        },
        .packets => |arr| blk: {
            const s = (try packetStream(doc, arr, "template")) orelse return false;
            const d = xml.parse(a, try doc.decodeStream(s)) catch |err| return mapXml(err);
            const root = d.root() orelse return false;
            if (!root.is(null, "template")) return false;
            break :blk .{ s, .{ d, root } };
        },
    };
    if (try inlineTemplateImages(a, t[1], reader, &budget)) {
        try s.setDecoded(da, try da.dupe(u8, try t[0].toBytes(a)));
        changed = true;
    }
    // Image fields bound to data, as the form merges them.
    const f = (try Form.load(doc, a)) orelse return changed;
    if (f.template == null) return changed;
    f.dom = true;
    try f.bind();
    const root = f.root_node orelse return changed;
    var stack: std.ArrayList(*xfascript.FNode) = .empty;
    try stack.append(a, root);
    var data_changed = false;
    var visited: usize = 0;
    while (stack.pop()) |n| {
        visited += 1;
        if (visited > 1_000_000) break;
        for (n.children.items) |c| try stack.append(a, c);
        if (n.t.ui != .image) continue;
        const inst = n.inst orelse continue;
        const el = (inst.data orelse continue).el orelse continue;
        if (try dataImageHref(a, el)) |href| {
            if (try inlineImage(a, el, href, reader, &budget, .data)) {
                data_changed = true;
                continue;
            }
        } else if (rawEncoding(el)) {
            if (try putImage(a, el, try el.textContent(a), &budget, .data)) {
                data_changed = true;
                continue;
            }
        }
        if (!atobDecodes(try el.textContent(a))) {
            try el.setText(a, "");
            data_changed = true;
        }
    }
    if (data_changed) {
        try f.writeData();
        changed = true;
    }
    return changed;
}

/// What an image field's data element names its image by (XFA 3.3,
/// "Images" in the data): its href (`href=""`: none), else content that
/// cannot be base64, such as "logo.png" or "file:pic.jpg". Null when it
/// holds the image itself, or nothing.
pub fn dataImageHref(a: Allocator, el: *const xml.Node) Allocator.Error!?[]const u8 {
    if (el.attr("href")) |h| {
        const t = std.mem.trim(u8, h, " \t\r\n");
        if (t.len > 0) return t;
    }
    const enc = el.attrLocal("transferEncoding") orelse "base64";
    if (std.mem.eql(u8, enc, "none") or std.mem.eql(u8, enc, "cdata")) return null;
    const t = std.mem.trim(u8, try el.textContent(a), " \t\r\n");
    if (t.len == 0 or t.len > 4096) return null;
    for (t) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '+', '/', '=', ' ', '\t', '\r', '\n' => {},
        else => return t,
    };
    return null;
}

/// inlineImages for the template element `t`.
fn inlineTemplateImages(a: Allocator, t: *xml.Node, reader: ImageReader, budget: *usize) Error!bool {
    var changed = false;
    var stack: std.ArrayList(*xml.Node) = .empty;
    try stack.append(a, t);
    var visited: usize = 0;
    while (stack.pop()) |n| {
        visited += 1;
        if (visited > 1_000_000) break;
        var i = n.children.items.len;
        while (i > 0) {
            i -= 1;
            if (n.children.items[i].isElement()) try stack.append(a, n.children.items[i]);
        }
        if (n.is(null, "imageEdit") and !std.mem.eql(u8, n.attr("data") orelse "", "embed")) {
            try n.setAttr(a, "data", "embed");
            changed = true;
        } else if (n.is(null, "image")) {
            const href = std.mem.trim(u8, n.attr("href") orelse "", " \t\r\n");
            if (href.len > 0 and try inlineImage(a, n, href, reader, budget, .template)) {
                changed = true;
            } else if (std.mem.eql(u8, n.attr("transferEncoding") orelse "base64", "base64") and !atobDecodes(try n.textContent(a))) {
                try n.setText(a, "");
                changed = true;
            }
        }
    }
    return changed;
}

/// Put the image `href` names into element `el` (a template image, or an
/// image field's data element) as base64.
fn inlineImage(a: Allocator, el: *xml.Node, href: []const u8, reader: ImageReader, budget: *usize, in: Held) Error!bool {
    // Nothing is read that the budget has no room for as base64.
    const room = budget.* / 4 * 3;
    if (room == 0) return false;
    const bytes = (try reader.readFn(reader.ctx, a, href, room)) orelse return false;
    return putImage(a, el, bytes, budget, in);
}

const Held = enum { template, data };

/// Put `bytes`, an image file, into element `el` as base64, without its
/// href and its encoding; false when it is not an image or past the
/// budget.
fn putImage(a: Allocator, el: *xml.Node, bytes: []const u8, budget: *usize, in: Held) Error!bool {
    const kind = imageType(bytes) orelse return false;
    const enc = std.base64.standard.Encoder;
    const size = enc.calcSize(bytes.len);
    if (size > budget.*) return false;
    budget.* -= size;
    const text = try a.alloc(u8, size);
    _ = enc.encode(text, bytes);
    var i: usize = 0;
    while (i < el.attrs.items.len) {
        const name = el.attrs.items[i].name;
        const local = if (std.mem.indexOfScalar(u8, name, ':')) |c| name[c + 1 ..] else name;
        // The href, and an encoding other than base64.
        if (std.mem.eql(u8, name, "href") or std.mem.eql(u8, local, "transferEncoding")) {
            _ = el.attrs.orderedRemove(i);
        } else i += 1;
    }
    el.raw = null;
    if (in == .template and el.attr("contentType") == null) try el.setAttr(a, "contentType", kind);
    try el.setText(a, text);
    return true;
}

/// A data element holding its image as raw bytes (xfa:transferEncoding
/// none or cdata).
fn rawEncoding(el: *const xml.Node) bool {
    const enc = el.attrLocal("transferEncoding") orelse return false;
    return std.mem.eql(u8, enc, "none") or std.mem.eql(u8, enc, "cdata");
}

/// Whether a browser's atob takes `text` (forgiving base64: ASCII white
/// space ignored, padding optional, a length of 4n + 1 refused).
fn atobDecodes(text: []const u8) bool {
    var n: usize = 0;
    var pad: usize = 0;
    for (text) |c| switch (c) {
        ' ', '\t', '\n', '\r', 0x0c => {},
        '=' => pad += 1,
        'A'...'Z', 'a'...'z', '0'...'9', '+', '/' => {
            if (pad > 0) return false;
            n += 1;
        },
        else => return false,
    };
    if (pad > 2 or (pad > 0 and (n + pad) % 4 != 0)) return false;
    return n % 4 != 1;
}

/// The content type of an image file PDF.js's XFA layer draws (by its
/// signature); null for others.
pub fn imageType(b: []const u8) ?[]const u8 {
    const sigs = [_]struct { []const u8, []const u8 }{
        .{ "\x89PNG\r\n\x1a\n", "image/png" }, .{ "\xff\xd8\xff", "image/jpeg" },
        .{ "GIF87a", "image/gif" },            .{ "GIF89a", "image/gif" },
        .{ "BM", "image/bmp" },                .{ "II*\x00", "image/tiff" },
        .{ "MM\x00*", "image/tiff" },
    };
    for (sigs) |sg| if (std.mem.startsWith(u8, b, sg[0])) return sg[1];
    return null;
}

/// Whether the copy for viewing has images to put in or image fields to
/// embed (inlineImages): the template has an image named by href or an
/// image field.
fn viewImages(template: *const xml.Node) bool {
    var stack: [256]*const xml.Node = undefined;
    var len: usize = 1;
    stack[0] = template;
    var visited: usize = 0;
    while (len > 0) {
        len -= 1;
        const n = stack[len];
        visited += 1;
        if (visited > 1_000_000) return false;
        if (n.is(null, "imageEdit")) return true;
        if (n.is(null, "image") and std.mem.trim(u8, n.attr("href") orelse "", " \t\r\n").len > 0) return true;
        for (n.children.items) |c| if (c.isElement() and len < stack.len) {
            stack[len] = c;
            len += 1;
        };
    }
    return false;
}

/// Take `use` and `usehref` out of a template whose prototypes have been
/// applied (bounded by xml.max_depth).
fn dropUses(n: *xml.Node, depth: usize) Error!void {
    if (depth > xml.max_depth) return error.TooComplex;
    if (n.kind != .element) return;
    var i: usize = 0;
    while (i < n.attrs.items.len) {
        const name = n.attrs.items[i].name;
        if (std.mem.eql(u8, name, "use") or std.mem.eql(u8, name, "usehref")) {
            _ = n.attrs.orderedRemove(i);
            n.raw = null;
        } else i += 1;
    }
    for (n.children.items) |c| try dropUses(c, depth + 1);
}

/// Does the document have an XFA form?
pub fn hasXfa(doc: *Document) !bool {
    return (try source(doc)) != null;
}

/// Whether the document's XFA form has scripts or validations that
/// filling runs (false when it cannot be read).
pub fn hasScripts(doc: *Document, gpa: Allocator) bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const f = (Form.load(doc, arena.allocator()) catch return false) orelse return false;
    return xfascript.hasScripts(f.template orelse return false);
}

/// Does the XFA field behind a hybrid form's AcroForm field `name` have
/// a script for `activity`? Then that event is the XFA field's, and the
/// widget's own action for it does not run (ISO 32000-1 12.7.8 gives the
/// form's events to the XFA form; PDFium runs a widget's action only for
/// events its XFA field has no script for). false when the form cannot
/// be read or has no such field.
pub fn fieldHasScript(doc: *Document, gpa: Allocator, name: []const u8, activity: Activity) bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const f = (Form.load(doc, arena.allocator()) catch return false) orelse return false;
    f.bind() catch return false;
    const inst = (f.lookup(name) catch return false) orelse return false;
    if (activity == .validate) {
        const p = inst.t.props orelse return false;
        return p.validate != null or xfascript.hasEvent(inst.t, .validate);
    }
    return xfascript.hasEvent(inst.t, activity);
}

pub const Activity = xfascript.Activity;

/// The fields of a hybrid form whose XFA validations stand for their
/// widgets' validate actions (see fieldHasScript), by SOM path.
pub fn validatedFields(doc: *Document, gpa: Allocator, a: Allocator) ![]const []const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const f = (Form.load(doc, arena.allocator()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    }) orelse return &.{};
    f.bind() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var out: std.ArrayList([]const u8) = .empty;
    for (f.insts.items) |inst| {
        const p = inst.t.props orelse continue;
        if (p.validate != null or xfascript.hasEvent(inst.t, .validate)) try out.append(a, try a.dupe(u8, inst.som));
    }
    return out.items;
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
/// Where a new form packet goes: before the postamble.
fn formSlot(doc: *Document, arr: *const Array) !usize {
    var i: usize = 0;
    while (i + 1 < arr.items.len) : (i += 2) {
        const n = (try packetName(doc, arr.items[i])) orelse continue;
        if (std.mem.eql(u8, n, "postamble")) return i;
    }
    return if (arr.items.len >= 2) arr.items.len - 2 else arr.items.len;
}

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

pub const Kind = enum { subform, subform_set, area, page_set, page_area, excl_group, field };
const Match = enum { once, none, global, data_ref };
pub const Ui = enum { text, check, choice, date, numeric, password, signature, button, image, barcode };

pub const TNode = struct {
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
    /// Scripts, validations, value type and display picture (xfascript).
    props: ?*xfascript.Props = null,
    /// Exclusion group: its radio buttons, for the scripts of the form
    /// (their on values are `items`).
    members: []const *TNode = &.{},
    /// The caption text.
    caption: ?[]const u8 = null,
    /// The template element (for drawing the form).
    el: ?*const xml.Node = null,

    fn onValue(t: *const TNode) []const u8 {
        return if (t.items.len > 0) t.items[0] else "1";
    }

    fn offValue(t: *const TNode) []const u8 {
        return if (t.items.len > 1) t.items[1] else "0";
    }

    pub fn holdsValue(t: *const TNode) bool {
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
    t.* = .{ .kind = kind, .name = nonEmpty(el.attr("name")), .el = el };
    try xfascript.nodeAttrs(a, t, el);
    var occur: ?*const xml.Node = null;
    var members: Members = .{};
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
        } else if (std.mem.eql(u8, local, "caption")) {
            if (c.child("value")) |v| if (v.firstElement()) |tx| {
                t.caption = nonEmpty(std.mem.trim(u8, try tx.textContent(a), " \t\r\n"));
            };
        } else if (try xfascript.property(a, t, c)) {
            // A script, validation or display picture.
        } else if (kind == .field) {
            try fieldProperty(a, t, c);
        } else if (kind == .excl_group) {
            if (std.mem.eql(u8, local, "field")) try exclMember(a, t, &members, c, depth);
        } else if (containerKind(local)) |k| {
            if (depth < max_depth) try t.children.append(a, try buildNode(a, c, k, depth + 1));
        }
    }
    if (kind == .excl_group) {
        t.items = try members.on.toOwnedSlice(a);
        t.save = try members.captions.toOwnedSlice(a);
        t.members = try members.nodes.toOwnedSlice(a);
    }
    readOccur(t, occur);
    return t;
}

/// The members of an exclusion group, collected while building it.
const Members = struct {
    on: std.ArrayList([]const u8) = .empty,
    captions: std.ArrayList([]const u8) = .empty,
    nodes: std.ArrayList(*TNode) = .empty,
};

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
        try xfascript.valueElement(a, t, v);
        if (!std.mem.eql(u8, v.localName(), "exData")) t.default = nonEmpty(try v.textContent(a));
        if (parseCount(v.attr("maxChars"))) |n| if (n > 0) {
            t.max_chars = @intCast(@min(n, std.math.maxInt(u32)));
        };
    }
}

/// A radio button of an exclusion group: its on value, and its caption
/// (also the group's default when its value is the on value).
fn exclMember(a: Allocator, t: *TNode, m: *Members, f: *const xml.Node, depth: usize) !void {
    var on: []const u8 = "";
    var caption: []const u8 = "";
    var value: ?[]const u8 = null;
    // The radio button as a field of its own, for scripts: its name,
    // events and presence.
    const node = try a.create(TNode);
    node.* = .{ .kind = .field, .name = nonEmpty(f.attr("name")), .ui = .check, .match = .none, .el = f };
    try xfascript.nodeAttrs(a, node, f);
    for (f.children.items) |c| {
        if (c.kind != .element) continue;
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
        } else if (c.is(null, "assist")) {
            if (c.child("toolTip")) |tt| node.tooltip = nonEmpty(try tt.textContent(a));
        } else if (depth < max_depth) {
            _ = try xfascript.property(a, node, c);
        }
    }
    if (value) |v| if (on.len > 0 and std.mem.eql(u8, v, on)) {
        t.default = on;
    };
    node.items = try a.dupe([]const u8, &.{on});
    node.caption = nonEmpty(caption);
    try m.on.append(a, on);
    try m.captions.append(a, caption);
    try m.nodes.append(a, node);
}

// Data binding

/// A node of the data DOM: an existing element, or one to be created
/// when a value is written.
pub const DNode = struct {
    name: []const u8,
    el: ?*xml.Node = null,
    parent: ?*DNode = null,
    /// In document order: attribute values first, then elements.
    children: std.ArrayList(*DNode) = .empty,
    /// Distance from the xfa:data node.
    depth: usize = 0,
    /// Index among the parent's children of the same name (once the
    /// parent is indexed).
    rank: usize = 0,
    /// Bound to a form node already.
    consumed: bool = false,
    /// The xfa:data node.
    is_data: bool = false,
    /// Created for a subform: marked as a data group if it stays empty.
    group: bool = false,
    /// The children are in Form.names.
    indexed: bool = false,
    /// Elements were added to the element's children (Form.order).
    grown: bool = false,
    /// Default namespace in scope at the element, once looked up.
    default_ns: ?[]const u8 = null,
    /// Prefix of the datasets namespace in scope at the element, once
    /// looked up (`ds_known`).
    ds_prefix: ?[]const u8 = null,
    ds_known: bool = false,
    /// Taken out of the data (with its subform instance).
    removed: bool = false,
    /// A data value that is attribute `attr_name` of element `attr_owner`
    /// (`el` is null).
    attr_owner: ?*xml.Node = null,
    attr_name: []const u8 = "",
    /// Its node in the data description (`desc_known` once looked up).
    desc: ?*const xml.Node = null,
    desc_known: bool = false,
};

/// matchTemplate binding: where the binding by name under one parent
/// subform has got to in each list of same-named data nodes (data bound
/// under other parent subforms may bind again).
const Taken = struct {
    values: NameMap(usize) = .empty,
    groups: NameMap(usize) = .empty,

    fn map(t: *Taken, value: bool) *NameMap(usize) {
        return if (value) &t.values else &t.groups;
    }
};

/// The children of one data node that share a name, in order, with
/// cursors that keep repeated searches linear overall.
const Named = struct {
    nodes: std.ArrayList(*DNode) = .empty,
    /// The nodes before these are bound, or not a data value (group).
    next_value: usize = 0,
    next_group: usize = 0,
    /// The nodes before this have elements.
    made: usize = 0,

    /// The first unbound node that can be a data value (or group).
    fn first(l: *Named, value: bool) usize {
        const next = if (value) &l.next_value else &l.next_group;
        while (next.* < l.nodes.items.len) : (next.* += 1) {
            const d = l.nodes.items[next.*];
            if (!d.consumed and kindFits(d, value)) break;
        }
        return next.*;
    }
};

const NameKey = struct { parent: *const DNode, name: []const u8 };

const NameContext = struct {
    pub fn hash(_: NameContext, k: NameKey) u64 {
        var h: std.hash.Wyhash = .init(@intFromPtr(k.parent));
        h.update(k.name);
        return h.final();
    }
    pub fn eql(_: NameContext, x: NameKey, y: NameKey) bool {
        return x.parent == y.parent and std.mem.eql(u8, x.name, y.name);
    }
};

fn NameMap(comptime V: type) type {
    return std.HashMapUnmanaged(NameKey, V, NameContext, std.hash_map.default_max_load_percentage);
}

/// A field (or exclusion group) of the merged form.
pub const Inst = struct {
    som: []const u8,
    t: *const TNode,
    /// null: not bound to data.
    data: ?*DNode,
    /// Its node in the form DOM scripts see (when built).
    node: ?*xfascript.FNode = null,
};

/// A container of the merged form and the data scope of its children.
pub const Container = struct { t: *const TNode, scope: *DNode };

/// Most subform instances one fill may add to the data (scripts and
/// repeated records together).
pub const max_added = 10_000;

/// What an allocator has handed out (to a form, from an arena: memory
/// freed is not given back, so nothing is taken off). The forms loaded
/// from one meter's allocator share it (xfa.form.remerge).
const Meter = struct {
    child: Allocator,
    bytes: usize = 0,

    fn of(a: Allocator) !*Meter {
        if (a.vtable == &vtable) return @ptrCast(@alignCast(a.ptr));
        const m = try a.create(Meter);
        m.* = .{ .child = a };
        return m;
    }

    fn allocator(m: *Meter) Allocator {
        return .{ .ptr = m, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const m: *Meter = @ptrCast(@alignCast(ctx));
        const p = m.child.rawAlloc(len, alignment, ret) orelse return null;
        m.bytes +|= len;
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const m: *Meter = @ptrCast(@alignCast(ctx));
        if (!m.child.rawResize(memory, alignment, new_len, ret)) return false;
        m.bytes +|= new_len -| memory.len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const m: *Meter = @ptrCast(@alignCast(ctx));
        const p = m.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        m.bytes +|= new_len -| memory.len;
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const m: *Meter = @ptrCast(@alignCast(ctx));
        m.child.rawFree(memory, alignment, ret);
    }
};

/// A loaded XFA form: packets, template model and merged data.
pub const Form = struct {
    /// Counted by `meter` (max_bytes).
    a: Allocator,
    meter: *Meter,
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
    /// Children of indexed data nodes, by parent and name.
    names: NameMap(*Named) = .empty,
    /// Results of `..` searches, by start node and name.
    found: NameMap(?*DNode) = .empty,
    /// Elements created, and the data nodes they were added under.
    fresh: std.AutoHashMapUnmanaged(*const xml.Node, void) = .empty,
    grown: std.ArrayList(*DNode) = .empty,
    /// Spent against max_work and max_search.
    work: usize = 0,
    /// Of `work`, that spent on instances the data does not hold
    /// (max_made), and whether one is being bound.
    made: usize = 0,
    making: usize = 0,
    searched: usize = 0,
    /// Build the form DOM for scripts while binding (`root_node`).
    dom: bool = false,
    root_node: ?*xfascript.FNode = null,
    /// An XFA-only (dynamic) form: its subform instances follow the data.
    /// In a hybrid (static) form they are fixed by the AcroForm fields.
    dynamic: bool = false,
    /// The data had nothing in it: subforms get their `initial` count.
    empty_merge: bool = true,
    /// Data groups of subform instances that only the data keeps (more
    /// instances than `min`): written when the data is saved.
    persist: std.ArrayList(*DNode) = .empty,
    /// The containers (subform instances, areas ...) by SOM path, with
    /// the data scope of their children.
    containers: std.StringHashMapUnmanaged(Container) = .empty,
    /// Instances added to the data by this fill.
    added: usize = 0,
    /// The form packet (the saved state of the form), and its stream.
    form_el: ?*xml.Node = null,
    form_stream: ?*Stream = null,
    /// The root subform has mergeMode="matchTemplate".
    match_template: bool = false,
    /// The data description (xfadd.zig), and whether it requires
    /// attributes anywhere.
    desc_root: ?*const xml.Node = null,
    req_attrs: bool = false,
    /// New data values whose description says to leave them out when
    /// null (dd:nullType="exclude").
    excludable: std.ArrayList(*DNode) = .empty,
    /// Fragment files of the template that could not be read (as written
    /// in usehref).
    missing_fragments: []const []const u8 = &.{},
    /// Fragment files read.
    fragments_read: usize = 0,
    /// The form keeps its state and the form packet is to be restored:
    /// its checksum matches, or it has none.
    form_ok: bool = false,

    fn load(doc: *Document, a0: Allocator) Error!?*Form {
        const src = (try source(doc)) orelse return null;
        const meter = try Meter.of(a0);
        const a = meter.allocator();
        const f = try a.create(Form);
        const data = try a.create(DNode);
        data.* = .{ .name = "data", .is_data = true };
        f.* = .{ .a = a, .meter = meter, .doc = doc, .src = src, .data = data };
        var template: ?*const xml.Node = null;
        switch (src) {
            .single => |s| {
                const d = xml.parse(a, try doc.decodeStream(s)) catch |err| return mapXml(err);
                f.xdp = d;
                const root = d.root() orelse return error.InvalidXfa;
                template = root.child("template");
                f.datasets = root.child("datasets");
                f.form_el = root.child("form");
            },
            .packets => |arr| {
                if (try packetStream(doc, arr, "template")) |s| {
                    // A broken template only loses the binding information.
                    if (xml.parse(a, try doc.decodeStream(s))) |d| {
                        template = if (d.root()) |r| (if (r.is(null, "template")) r else null) else null;
                    } else |err| switch (err) {
                        error.InvalidXml => {},
                        else => return mapXml(err),
                    }
                }
                if (try packetStream(doc, arr, "form")) |s| {
                    // A broken form packet only loses the saved state.
                    f.form_stream = s;
                    if (xml.parse(a, try doc.decodeStream(s))) |d| {
                        if (d.root()) |r| if (r.is(null, "form")) {
                            f.form_el = r;
                        };
                    } else |err| switch (err) {
                        error.InvalidXml, error.TooDeep => {},
                        else => return mapXml(err),
                    }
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
        // Prototypes (use, usehref) are applied to a copy of the template,
        // with fragment files from where the document says.
        if (template) |t| {
            const expanded = try xfaproto.expandWith(a, t, doc.xfa_fragments, .{ .used = &meter.bytes, .max = max_bytes });
            f.missing_fragments = expanded.missing;
            f.fragments_read = expanded.read;
            f.template = try buildTemplate(a, expanded.template);
        }
        // The saved state, unless its checksum says it was saved with
        // another template or other data.
        if (f.form_el) |el| if (f.template) |t| if (xfastate.enabled(t)) {
            f.form_ok = if (el.attr("checksum")) |sum| (if (try f.stored()) |x| try xfachecksum.matches(a, sum, x) else false) else true;
        };
        if (f.datasets) |ds| for (ds.children.items) |c| if (c.is(null, "data")) {
            data.el = c;
            try wrapChildren(a, data, c, 0);
            break;
        };
        f.empty_merge = data.children.items.len == 0;
        f.dynamic = try isXfaOnly(doc);
        if (f.template) |t| if (t.el) |el| {
            f.match_template = std.mem.eql(u8, el.attr("mergeMode") orelse "", "matchTemplate");
        };
        if (f.datasets) |ds| if (xfadd.find(ds, if (f.template) |t| t.name else null)) |dd| {
            f.desc_root = dd;
            var budget: usize = max_work / 8;
            f.req_attrs = xfadd.usesReqAttrs(dd, &budget);
        };
        return f;
    }

    /// The node of the data description that describes `d` (null when
    /// there is none, or it describes no such node).
    fn describe(f: *Form, d: *DNode) Error!?*const xml.Node {
        const root = f.desc_root orelse return null;
        var chain: std.ArrayList(*DNode) = .empty;
        var cur = d;
        var desc: ?*const xml.Node = while (true) {
            if (cur.desc_known) break cur.desc;
            if (cur.is_data) break root;
            if (cur.attr_owner != null) break null;
            try chain.append(f.a, cur);
            cur = cur.parent orelse break null;
        };
        var i = chain.items.len;
        while (i > 0) {
            i -= 1;
            const n = chain.items[i];
            try f.spend(1);
            desc = if (desc) |p| xfadd.child(p, n.name) else null;
            n.desc = desc;
            n.desc_known = true;
        }
        return desc;
    }

    /// Wrap the elements under `el` (recursion bounded by xml.max_depth).
    fn wrapChildren(a: Allocator, d: *DNode, el: *xml.Node, depth: usize) Allocator.Error!void {
        if (depth > max_depth) return;
        for (el.children.items) |c| {
            if (c.kind != .element) continue;
            const n = try a.create(DNode);
            n.* = .{ .name = c.localName(), .el = c, .parent = d, .depth = d.depth + 1 };
            try d.children.append(a, n);
            // Its attributes (without a prefix) come first.
            for (c.attrs.items) |at| {
                if (std.mem.indexOfScalar(u8, at.name, ':') != null or std.mem.eql(u8, at.name, "xmlns")) continue;
                const v = try a.create(DNode);
                v.* = .{ .name = at.name, .parent = n, .depth = n.depth + 1, .attr_owner = c, .attr_name = at.name };
                try n.children.append(a, v);
            }
            try wrapChildren(a, n, c, depth + 1);
        }
    }

    fn spend(f: *Form, n: usize) Error!void {
        f.work += n;
        if (f.work > max_work or f.tooLarge()) return error.TooComplex;
        if (f.making > 0) {
            f.made += n;
            if (f.made > max_made) return error.TooComplex;
        }
    }

    /// Whether the form has taken more than max_bytes (the scripts stop
    /// then, and the form is refused).
    pub fn tooLarge(f: *const Form) bool {
        return f.meter.bytes > max_bytes;
    }

    /// The children of `parent` called `name`; null when there are none.
    fn named(f: *Form, parent: *DNode, name: []const u8) !?*Named {
        if (!parent.indexed) {
            parent.indexed = true;
            for (parent.children.items) |c| try f.addNamed(parent, c);
        }
        return f.names.get(.{ .parent = parent, .name = name });
    }

    fn addNamed(f: *Form, parent: *DNode, c: *DNode) !void {
        const gop = try f.names.getOrPut(f.a, .{ .parent = parent, .name = c.name });
        if (!gop.found_existing) {
            gop.value_ptr.* = try f.a.create(Named);
            gop.value_ptr.*.* = .{};
        }
        c.rank = gop.value_ptr.*.nodes.items.len;
        try gop.value_ptr.*.nodes.append(f.a, c);
    }

    /// Merge the template with the data, recording every field.
    fn bind(f: *Form) Error!void {
        const t = f.template orelse return;
        // The root subform binds to the first record, whatever its name.
        const rec = if (f.data.children.items.len > 0) f.data.children.items[0] else (try f.virtualChild(f.data, t.name orelse "form1")).?;
        rec.consumed = true;
        f.record = rec;
        var counts: std.StringHashMapUnmanaged(usize) = .empty;
        const som = try f.segment("", t, &counts);
        if (f.dom) f.root_node = try xfascript.addNode(f.a, null, t, som, null, rec, rec);
        try f.containers.put(f.a, som, .{ .t = t, .scope = rec });
        try f.bindChildren(t, rec, som, 0, f.root_node, f.empty_merge, null);
        // The state the form was saved in, before any script runs.
        if (f.root_node) |root| if (f.form_el) |el| if (f.form_ok) try xfastate.restore(f.a, root, el);
    }

    /// Save the state of the form (its form packet) when it keeps one, with
    /// its checksum. A form without datasets gets an empty datasets packet
    /// (written by `save`) for the checksum to cover: PDFium accepts no
    /// checksum without both packets.
    fn saveState(f: *Form) Error!void {
        const t = f.template orelse return;
        const root = f.root_node orelse return;
        if (!xfastate.enabled(t)) return;
        _ = try f.ensureDatasets();
        const da = f.doc.allocator();
        const bytes = try xfastate.write(f.a, root);
        const d = xml.parse(f.a, bytes) catch |err| return mapXml(err);
        const fresh = d.root().?;
        switch (f.src) {
            .single => |s| {
                const xroot = f.xdp.?.root() orelse return error.InvalidXfa;
                if (f.form_el) |old| if (xroot.indexOf(old)) |i| {
                    xroot.children.items[i] = fresh;
                    fresh.parent = xroot;
                } else try xroot.insertChild(f.a, insertionIndex(xroot), fresh) else try xroot.insertChild(f.a, insertionIndex(xroot), fresh);
                try s.setDecoded(da, try da.dupe(u8, try f.xdp.?.toBytes(f.a)));
            },
            .packets => |arr| {
                const kept = try da.dupe(u8, if (try f.arrayUtf16()) |be| try xml.utf8ToUtf16(f.a, bytes, be) else bytes);
                if (f.form_stream) |s| {
                    try s.setDecoded(da, kept);
                } else {
                    const ref = try f.doc.addStream(null, kept);
                    const at = try formSlot(f.doc, arr);
                    try arr.insertSlice(da, at, &.{ Object.str("form"), .{ .ref = ref } });
                    f.form_stream = try packetStream(f.doc, arr, "form");
                }
            },
        }
        f.form_el = fresh;
        f.form_ok = true;
        try f.stamp();
    }

    /// Set the form packet's checksum to that of the template and datasets
    /// as now stored, when the form keeps its state there.
    fn stamp(f: *Form) Error!void {
        if (!f.form_ok) return;
        const el = f.form_el orelse return;
        const before = (try f.stored()) orelse return;
        const sum = (try xfachecksum.ofXdp(f.a, before)) orelse return;
        if (std.mem.eql(u8, el.attr("checksum") orelse "", &sum)) return;
        try xfastate.setChecksum(f.a, el, &sum);
        try f.writeForm(el);
        // A UTF-16 form's checksum covers bytes at offsets that drift with
        // its text (xfachecksum.zig): where they reach the form packet, the
        // checksum changes what it covers, and is left out instead (a form
        // packet without one is still restored).
        if (xfachecksum.isUtf16(before)) {
            const now = (try f.stored()) orelse return;
            if (!try xfachecksum.matches(f.a, &sum, now)) {
                xfastate.dropChecksum(el);
                try f.writeForm(el);
            }
        }
    }

    /// Store the form packet `el` as it now is.
    fn writeForm(f: *Form, el: *xml.Node) Error!void {
        const da = f.doc.allocator();
        switch (f.src) {
            .single => |s| try s.setDecoded(da, try da.dupe(u8, try f.xdp.?.toBytes(f.a))),
            .packets => {
                const s = f.form_stream orelse return;
                var aw: Writer.Allocating = .init(f.a);
                xml.writeNode(f.a, &aw.writer, el.parent orelse el) catch return error.OutOfMemory;
                const out = if (try f.arrayUtf16()) |be| try xml.utf8ToUtf16(f.a, aw.written(), be) else aw.written();
                try s.setDecoded(da, try da.dupe(u8, out));
            },
        }
    }

    /// Whether the packets of an /XFA array are read as UTF-16 (their
    /// streams joined start with a UTF-16 byte order mark, as PDFium
    /// tells it), and big-endian: the packets pdftools adds are written
    /// so too.
    fn arrayUtf16(f: *Form) Error!?bool {
        if (f.src != .packets) return null;
        const x = (try f.stored()) orelse return null;
        if (!xfachecksum.isUtf16(x)) return null;
        return x[0] == 0xFE;
    }

    /// The XDP as a viewer reads it (see exportXml); null when a packet
    /// cannot be decoded.
    fn stored(f: *Form) Error!?[]const u8 {
        return exportXml(f.doc, f.a, true) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }

    /// Bind the children of `t` (recursion bounded by max_depth), adding
    /// their nodes under `fp` when building the form DOM. `empty`: no data
    /// to merge (an empty merge, or the inside of a new instance), so
    /// subforms get their `initial` count.
    /// `taken`: that of the parent subform when `t` is not a subform
    /// (matchTemplate).
    fn bindChildren(f: *Form, t: *const TNode, scope: *DNode, prefix: []const u8, depth: usize, fp: ?*xfascript.FNode, empty: bool, taken: ?*Taken) Error!void {
        if (depth > max_depth) return;
        var own: Taken = .{};
        const tk = taken orelse &own;
        var counts: std.StringHashMapUnmanaged(usize) = .empty;
        for (t.children.items) |c| switch (c.kind) {
            .page_set, .page_area, .area, .subform_set => {
                try f.spend(1);
                const som = try f.segment(prefix, c, &counts);
                const node = if (fp) |p| try xfascript.addNode(f.a, p, c, som, null, null, scope) else null;
                try f.containers.put(f.a, som, .{ .t = c, .scope = scope });
                try f.bindChildren(c, scope, som, depth + 1, node, empty, tk);
            },
            .subform => {
                const count = try f.instanceCount(c, scope, empty, tk);
                const n = count.n;
                // Instances beyond the minimum stay only if the data has
                // a group for each (an XFA-only form is merged again from
                // its data when opened).
                const keep = f.dynamic and n > c.min;
                for (0..n) |k| {
                    const som = try f.segment(prefix, c, &counts);
                    // Past the data's groups (and the template's own
                    // instance): counted against max_made.
                    const made = k >= @max(count.data, 1);
                    if (made) f.making += 1;
                    defer if (made) {
                        f.making -= 1;
                    };
                    _ = try f.bindSubform(c, scope, som, k, depth, fp, empty, keep, tk);
                }
            },
            .field, .excl_group => {
                const som = try f.segment(prefix, c, &counts);
                _ = try f.bindField(c, scope, som, fp, tk);
            },
        };
    }

    /// Bind instance `k` of subform `c` in `scope`, with its subtree.
    fn bindSubform(f: *Form, c: *const TNode, scope: *DNode, som: []const u8, k: usize, depth: usize, fp: ?*xfascript.FNode, empty: bool, keep: bool, taken: *Taken) Error!?*xfascript.FNode {
        try f.spend(1);
        const transparent = c.name == null or c.match == .none;
        const ds = if (transparent) scope else (try f.bindData(c, scope, k, false, taken)) orelse scope;
        if (keep and ds != scope) try f.persist.append(f.a, ds);
        const node = if (fp) |p| try xfascript.addNode(f.a, p, c, som, null, if (transparent) null else ds, ds) else null;
        try f.containers.put(f.a, som, .{ .t = c, .scope = ds });
        try f.bindChildren(c, ds, som, depth + 1, node, empty, null);
        return node;
    }

    fn bindField(f: *Form, c: *const TNode, scope: *DNode, som: []const u8, fp: ?*xfascript.FNode, taken: *Taken) Error!void {
        // Listing the field repeats its items for each instance.
        try f.spend(1 + som.len / 16 + c.items.len + c.save.len);
        const bound = c.name != null and c.match != .none and c.holdsValue();
        const inst = try f.a.create(Inst);
        inst.* = .{ .som = som, .t = c, .data = if (bound) try f.bindData(c, scope, 0, true, taken) else null };
        if (fp) |p| {
            const node = try xfascript.addNode(f.a, p, c, som, inst, inst.data, null);
            inst.node = node;
            // The radio buttons of an exclusion group, for its scripts.
            var counts: std.StringHashMapUnmanaged(usize) = .empty;
            for (c.members) |m| {
                try f.spend(1);
                _ = try xfascript.addNode(f.a, node, m, try f.segment(som, m, &counts), null, null, null);
            }
        }
        try f.insts.append(f.a, inst);
        try f.by_som.put(f.a, som, inst);
    }

    /// Add an instance of subform `c` to the form DOM under `parent`
    /// (which holds the instances of `c`; `scope` is the data scope of
    /// its children), bound to the next unbound data group when `merge`,
    /// else to a new one. `k` is its index among the instances. The node
    /// is not yet linked into `parent` (its SOM path is set when it is).
    pub fn newInstance(f: *Form, parent: *xfascript.FNode, c: *const TNode, scope: *DNode, k: usize, merge: bool) Error!*xfascript.FNode {
        if (f.added >= max_added) return error.TooComplex;
        f.added += 1;
        f.making += 1;
        defer f.making -= 1;
        try f.spend(1);
        var depth: usize = 0;
        var up: ?*xfascript.FNode = parent;
        while (up) |u| : (up = u.parent) depth += 1;
        if (depth > max_depth) return error.TooComplex;
        const transparent = c.name == null or c.match == .none;
        const mark = f.persist.items.len;
        errdefer f.persist.shrinkRetainingCapacity(mark);
        var ds = scope;
        var fresh = false;
        if (!transparent) {
            const name = c.name.?;
            const found: ?*DNode = switch (c.match) {
                .once => if (merge) try f.findOnce(name, scope, false, null) else null,
                .data_ref => try f.resolveRef(c.ref orelse "", scope, k, !f.match_template),
                else => null,
            };
            ds = found orelse blk: {
                fresh = true;
                break :blk (try f.virtualChild(scope, name)) orelse return error.TooComplex;
            };
            if (ds.el == null) ds.group = true;
            ds.consumed = true;
        }
        errdefer if (fresh) f.removeData(ds) catch {};
        const som = try std.fmt.allocPrint(f.a, "{s}.{s}[{d}]", .{ parent.som, c.name orelse "#subform", k });
        const node = try xfascript.addNode(f.a, null, c, som, null, if (transparent) null else ds, ds);
        try f.bindChildren(c, ds, som, depth, node, true, null);
        if (!transparent) try f.persist.append(f.a, ds);
        f.changed = true;
        return node;
    }

    /// Take a data node (a subform instance's group) out of the data.
    /// The form merged again with its data as it is now (xfa.form.remerge):
    /// the data is saved and a new form, with its form DOM, made from it.
    pub fn remerge(f: *Form) Error!*Form {
        f.changed = true;
        try f.save();
        const g = (try Form.load(f.doc, f.a)) orelse return error.InvalidXfa;
        g.dom = true;
        try g.bind();
        if (g.root_node == null) return error.InvalidXfa;
        return g;
    }

    pub fn removeData(f: *Form, d: *DNode) Error!void {
        if (d.removed or d.is_data) return;
        const parent = d.parent orelse return;
        d.removed = true;
        for (parent.children.items, 0..) |c, i| if (c == d) {
            _ = parent.children.orderedRemove(i);
            break;
        };
        if (parent.indexed) if (f.names.get(.{ .parent = parent, .name = d.name })) |list| {
            for (list.nodes.items, 0..) |c, i| if (c == d) {
                _ = list.nodes.orderedRemove(i);
                for (list.nodes.items[i..]) |x| x.rank -= 1;
                if (list.next_value > i) list.next_value -= 1;
                if (list.next_group > i) list.next_group -= 1;
                if (list.made > i) list.made -= 1;
                break;
            };
        };
        if (d.el) |el| if (parent.el) |pel| {
            pel.removeChild(el);
            f.changed = true;
        };
    }

    /// Put the data groups of a subform's instances in the order of the
    /// instances, keeping the places among their siblings that the groups
    /// take (data groups decide the order of instances when the form is
    /// merged again). Groups are created first where missing.
    pub fn orderGroups(f: *Form, groups: []const *DNode) Error!void {
        if (groups.len < 2) return;
        const parent = groups[0].parent orelse return;
        for (groups) |g| if (g.parent != parent or g.removed) return;
        for (groups) |g| _ = try f.materialize(g);
        try f.order();
        const pel = parent.el orelse return;
        // The places the groups take, in order, in each list.
        var set: std.AutoHashMapUnmanaged(*const DNode, void) = .empty;
        for (groups) |g| try set.put(f.a, g, {});
        var j: usize = 0;
        for (parent.children.items) |*c| if (j < groups.len and set.contains(c.*)) {
            c.* = groups[j];
            j += 1;
        };
        var els: std.AutoHashMapUnmanaged(*const xml.Node, void) = .empty;
        for (groups) |g| try els.put(f.a, g.el.?, {});
        j = 0;
        for (pel.children.items) |*c| if (j < groups.len and els.contains(c.*)) {
            c.* = groups[j].el.?;
            j += 1;
        };
        if (parent.indexed) if (f.names.get(.{ .parent = parent, .name = groups[0].name })) |list| {
            j = 0;
            for (list.nodes.items, 0..) |*c, i| if (j < groups.len and set.contains(c.*)) {
                c.* = groups[j];
                c.*.rank = i;
                j += 1;
            };
        };
        f.changed = true;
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

    /// Instances of a subform: as many as the data has groups for (within
    /// its occurrence limits), and at least `min`. Without data (an empty
    /// merge) there are `initial`, as XFA and PDF.js have it; a hybrid
    /// (static) form keeps at least `initial`, the instances its AcroForm
    /// fields were laid out for.
    /// `data`: how many of them the data's groups account for.
    fn instanceCount(f: *Form, c: *const TNode, scope: *DNode, empty: bool, taken: *Taken) !struct { n: usize, data: usize } {
        var n: usize = 0;
        var counted = false;
        if (c.name) |name| switch (c.match) {
            .once => {
                counted = true;
                if (try f.named(scope, name)) |list| {
                    var i = if (f.match_template) taken.groups.get(.{ .parent = scope, .name = name }) orelse 0 else list.first(false);
                    while (i < list.nodes.items.len) : (i += 1) {
                        if (c.max) |m| if (n >= m) break;
                        const d = list.nodes.items[i];
                        if ((f.match_template or !d.consumed) and kindFits(d, false)) n += 1;
                    }
                }
            },
            .data_ref => if (f.dynamic and !empty) if (c.ref) |ref| if (try f.refMatches(ref, scope)) |m| {
                counted = true;
                n = if (c.max) |mx| @min(m, mx) else m;
            },
            else => {},
        };
        if (f.dynamic and !empty and counted) return .{ .n = @max(n, c.min), .data = n };
        return .{ .n = @max(n, @max(c.initial, c.min)), .data = n };
    }

    /// How many data nodes the `[*]` step of a `bind ref` matches from
    /// `scope` (null when it has none, or is not supported). Nothing is
    /// created.
    fn refMatches(f: *Form, ref: []const u8, scope: *DNode) Error!?usize {
        var r = std.mem.trim(u8, ref, " \t\r\n");
        if (std.mem.indexOf(u8, r, "[*]") == null) return null;
        var cur: *DNode = scope;
        if (std.mem.startsWith(u8, r, "$record")) {
            cur = f.record orelse scope;
            r = r["$record".len..];
        } else if (std.mem.startsWith(u8, r, "$data")) {
            cur = f.data;
            r = r["$data".len..];
        } else if (std.mem.startsWith(u8, r, "$")) {
            r = r[1..];
        } else return null;
        var i: usize = 0;
        var steps: usize = 0;
        while (i < r.len) {
            if (r[i] != '.') return null;
            i += 1;
            steps += 1;
            if (steps > max_depth or (i < r.len and r[i] == '.')) return null;
            const start = i;
            while (i < r.len and r[i] != '.' and r[i] != '[') i += 1;
            const name = r[start..i];
            if (name.len == 0 or name[0] == '#' or name[0] == '$') return null;
            var index: usize = 0;
            if (i < r.len and r[i] == '[') {
                const end = std.mem.indexOfScalarPos(u8, r, i, ']') orelse return null;
                const inner = std.mem.trim(u8, r[i + 1 .. end], " ");
                i = end + 1;
                if (std.mem.eql(u8, inner, "*")) {
                    const list = (try f.named(cur, name)) orelse return 0;
                    // consumeData: a last `[*]` skips the groups bound already.
                    if (f.match_template or i < r.len) return list.nodes.items.len;
                    var n: usize = 0;
                    for (list.nodes.items) |d| if (!d.consumed and kindFits(d, false)) {
                        n += 1;
                    };
                    return n;
                }
                index = std.fmt.parseInt(usize, inner, 10) catch return null;
            }
            const list = (try f.named(cur, name)) orelse return 0;
            if (index >= list.nodes.items.len) return 0;
            cur = list.nodes.items[index];
        }
        return null;
    }

    fn bindData(f: *Form, c: *const TNode, scope: *DNode, k: usize, value: bool, taken: *Taken) Error!?*DNode {
        const name = c.name orelse return null;
        const d = switch (c.match) {
            .none => return null,
            .data_ref => (try f.resolveRef(c.ref orelse return null, scope, k, !value and !f.match_template)) orelse return null,
            .global => (try f.bindGlobal(name, scope)) orelse return null,
            .once => (try f.findOnce(name, scope, value, taken)) orelse blk: {
                const made = (try f.describedPlace(scope, name, value)) orelse
                    (try f.virtualChild(scope, name)) orelse return null;
                // matchTemplate: the next namesake under this parent
                // subform takes the node after it.
                if (f.match_template and made.parent == scope) {
                    try taken.map(value).put(f.a, .{ .parent = scope, .name = name }, made.rank + 1);
                }
                break :blk made;
            },
        };
        // A subform does not bind to an attribute.
        if (!value and d.attr_owner != null) return null;
        if (!value and d.el == null) d.group = true;
        return d;
    }

    /// consumeData: the first unbound node `name` of the right kind in
    /// the scope, or failing that in its parent and grandparent.
    /// matchTemplate: the next one in the scope for this parent subform
    /// (`taken`), bound or not.
    fn findOnce(f: *Form, name: []const u8, scope: *DNode, value: bool, taken: ?*Taken) !?*DNode {
        if (f.match_template) if (taken) |tk| {
            const list = (try f.named(scope, name)) orelse return null;
            const gop = try tk.map(value).getOrPut(f.a, .{ .parent = scope, .name = name });
            if (!gop.found_existing) gop.value_ptr.* = 0;
            var i = gop.value_ptr.*;
            while (i < list.nodes.items.len and !kindFits(list.nodes.items[i], value)) i += 1;
            gop.value_ptr.* = @min(i + 1, list.nodes.items.len);
            if (i >= list.nodes.items.len) return null;
            const d = list.nodes.items[i];
            d.consumed = true;
            return d;
        };
        const levels: usize = if (f.match_template) 1 else 3;
        var s: ?*DNode = scope;
        var level: usize = 0;
        while (s) |sn| : (level += 1) {
            if (level == levels) break;
            if (try f.named(sn, name)) |list| {
                const i = list.first(value);
                if (i < list.nodes.items.len) {
                    const d = list.nodes.items[i];
                    d.consumed = true;
                    return d;
                }
            }
            if (sn.is_data) break;
            s = sn.parent;
        }
        return null;
    }

    /// consumeData with a data description, when nothing matched: a new
    /// data node where the description has one called `name` (of the
    /// right kind) in the scope's parent or grandparent. null: in the
    /// scope, as without a description.
    fn describedPlace(f: *Form, scope: *DNode, name: []const u8, value: bool) Error!?*DNode {
        if (f.match_template or f.desc_root == null) return null;
        var s: *DNode = scope;
        for (0..3) |level| {
            if (try f.describe(s)) |dn| if (xfadd.child(dn, name)) |c| if (xfadd.describesGroup(c) != value) {
                return if (level == 0) null else try f.virtualChild(s, name);
            };
            if (s.is_data) break;
            s = s.parent orelse break;
        }
        return null;
    }

    fn bindGlobal(f: *Form, name: []const u8, scope: *DNode) Error!?*DNode {
        if (f.globals.get(name)) |g| return g;
        var found: ?*DNode = null;
        // A data value of that name, else an attribute (as PDF.js does).
        for ([_]bool{ false, true }) |attrs| {
            var s: ?*DNode = scope;
            search: while (s) |sn| : (s = sn.parent) {
                try f.spend(1);
                if (try f.named(sn, name)) |list| for (list.nodes.items) |d| if (if (attrs) d.attr_owner != null else kindFits(d, true)) {
                    found = d;
                    break :search;
                };
                if (sn.is_data) break;
            }
            if (found != null) break;
        }
        const g = found orelse (try f.virtualChild(scope, name)) orelse return null;
        g.consumed = true;
        try f.globals.put(f.a, name, g);
        return g;
    }

    /// Resolve a `bind ref` data reference from `scope`; `k` stands for
    /// `[*]` (the instance number), or with `consume` a last `[*]` is the
    /// first node not bound yet (a subform's, in consumeData). null for
    /// unsupported references.
    fn resolveRef(f: *Form, ref: []const u8, scope: *DNode, k: usize, consume: bool) Error!?*DNode {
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
        var steps: usize = 0;
        if (!rooted) r = try std.mem.concat(f.a, u8, &.{ ".", r });
        while (i < r.len) {
            if (r[i] != '.') return null;
            steps += 1;
            if (steps > max_depth) return null;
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
                const star = std.mem.eql(u8, inner, "*");
                index = if (star) k else std.fmt.parseInt(usize, inner, 10) catch return null;
                i = end + 1;
                if (star and consume and i == r.len and !descendant) {
                    const have: []const *DNode = if (try f.named(cur, name)) |list| list.nodes.items else &.{};
                    index = have.len;
                    for (have, 0..) |x, j| if (!x.consumed and kindFits(x, false)) {
                        index = j;
                        break;
                    };
                }
            }
            if (descendant) {
                cur = (try f.findDescendant(cur, name)) orelse blk: {
                    const d = (try f.virtualChild(cur, name)) orelse return null;
                    try f.found.put(f.a, .{ .parent = cur, .name = name }, d);
                    break :blk d;
                };
            } else cur = (try f.nthChild(cur, name, index)) orelse return null;
        }
        cur.consumed = true;
        return cur;
    }

    /// `..name` from `d`: the first descendant called `name`, a node's
    /// children before their descendants. Results are cached (also when a
    /// later node would now match, as PDF.js caches them), and the search
    /// work of one merge is bounded.
    fn findDescendant(f: *Form, d: *DNode, name: []const u8) Error!?*DNode {
        const key: NameKey = .{ .parent = d, .name = name };
        if (f.found.get(key)) |hit| return hit;
        const hit = blk: {
            if (try f.childNamed(d, name)) |x| break :blk x;
            const Frame = struct { node: *DNode, next: usize = 0 };
            var stack: std.ArrayList(Frame) = .empty;
            defer stack.deinit(f.a);
            try stack.append(f.a, .{ .node = d });
            while (stack.items.len > 0) {
                const top = &stack.items[stack.items.len - 1];
                if (top.next == top.node.children.items.len) {
                    _ = stack.pop();
                    continue;
                }
                const c = top.node.children.items[top.next];
                top.next += 1;
                if (try f.childNamed(c, name)) |x| break :blk x;
                try stack.append(f.a, .{ .node = c });
            }
            break :blk null;
        };
        try f.found.put(f.a, key, hit);
        return hit;
    }

    fn childNamed(f: *Form, d: *DNode, name: []const u8) Error!?*DNode {
        f.searched += d.children.items.len + 1;
        if (f.searched > max_search) return error.TooComplex;
        for (d.children.items) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    /// The `n`-th child called `name`, created (with any missing
    /// predecessors) when the data has fewer. null when that takes more
    /// than max_gap new nodes or nests too deeply.
    fn nthChild(f: *Form, parent: *DNode, name: []const u8, n: usize) Error!?*DNode {
        const have: []const *DNode = if (try f.named(parent, name)) |list| list.nodes.items else &.{};
        if (n < have.len) return have[n];
        if (n - have.len >= max_gap) return null;
        var last: ?*DNode = null;
        for (have.len..n + 1) |_| last = (try f.virtualChild(parent, name)) orelse return null;
        return last;
    }

    /// A data node whose element is created when a value is written to it
    /// (or below it); null where it would nest too deeply.
    fn virtualChild(f: *Form, parent: *DNode, name: []const u8) Error!?*DNode {
        // Nothing goes below an attribute.
        if (parent.depth >= max_data_depth or parent.attr_owner != null) return null;
        try f.spend(1);
        const d = try f.a.create(DNode);
        d.* = .{ .name = name, .parent = parent, .consumed = true, .depth = parent.depth + 1 };
        try parent.children.append(f.a, d);
        if (parent.indexed) try f.addNamed(parent, d);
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
            break :blk (try f.virtualChild(f.data, first.base)).?;
        };
        f.record = cur;
        var any = false;
        var steps: usize = 0;
        while (it.next()) |raw| {
            steps += 1;
            if (steps > max_depth) return null;
            const step = stepName(raw);
            if (step.base.len == 0) return null;
            if (step.base[0] == '#') continue;
            cur = (try f.nthChild(cur, step.base, step.index)) orelse return null;
            any = true;
        }
        return if (any) cur else null;
    }

    /// Give a dynamic form the subform instances field path `name` names
    /// (`form1.Item[3].Qty` when there are fewer Items): the data gets a
    /// group for each instance up to the one named, so that the form,
    /// merged again, binds the field. Returns how many instances that
    /// adds (0 when the template has no such field).
    fn extendFor(f: *Form, name: []const u8) Error!usize {
        var steps: std.ArrayList(Step) = .empty;
        var it = std.mem.splitScalar(u8, name, '.');
        while (it.next()) |raw| {
            if (steps.items.len > max_depth) return 0;
            const st = stepName(raw);
            if (st.base.len == 0) return 0;
            try steps.append(f.a, st);
        }
        if (steps.items.len < 2) return 0;
        const last = steps.items[steps.items.len - 1];
        const path = steps.items[0 .. steps.items.len - 1];
        // The deepest container of the form the path reaches.
        var som: std.ArrayList(u8) = .empty;
        var start: ?Container = null;
        var k: usize = 0;
        for (path, 0..) |st, i| {
            if (i > 0) try som.append(f.a, '.');
            try som.print(f.a, "{s}[{d}]", .{ st.base, st.index });
            start = f.containers.get(som.items) orelse break;
            k = i + 1;
        }
        const from = start orelse return 0;
        if (k == 0 or k == path.len) return 0;
        // The subforms of the rest of the path, then the field.
        var chain: std.ArrayList(*const TNode) = .empty;
        var t = from.t;
        for (path[k..]) |st| {
            const c = namedChild(t, st.base) orelse return 0;
            if (c.kind != .subform or c.match != .once) return 0;
            if (c.max) |m| if (st.index >= m) return 0;
            if (st.index >= max_gap) return 0;
            try chain.append(f.a, c);
            t = c;
        }
        const field = namedChild(t, last.base) orelse return 0;
        if (!field.holdsValue()) return 0;
        var scope = from.scope;
        var added: usize = 0;
        for (path[k..]) |st| {
            const have = if (try f.named(scope, st.base)) |list| list.nodes.items.len else 0;
            const more = (st.index + 1) -| have;
            if (f.added + more > max_added) return error.TooComplex;
            const g = (try f.nthChild(scope, st.base, st.index)) orelse return added;
            const list = (try f.named(scope, st.base)).?;
            for (list.nodes.items[0 .. st.index + 1]) |x| {
                if (x.el == null) x.group = true;
                try f.persist.append(f.a, x);
            }
            f.added += more;
            added += more;
            scope = g;
        }
        if (added > 0) f.changed = true;
        return added;
    }

    /// The element of a data node, creating it (and its ancestors, and any
    /// earlier same-named siblings, which keep their binding order). New
    /// elements go in binding order among their siblings.
    pub fn materialize(f: *Form, d: *DNode) Error!*xml.Node {
        if (d.el) |e| return e;
        // The ancestors still without elements, nearest first.
        var chain: std.ArrayList(*DNode) = .empty;
        var cur = d;
        while (cur.el == null) {
            if (cur.removed or cur.attr_owner != null) return error.InvalidXfa;
            try chain.append(f.a, cur);
            if (cur.is_data) break;
            cur = cur.parent orelse return error.InvalidXfa;
        }
        // Nothing is written below a group taken out of the data.
        var up: ?*DNode = cur;
        while (up) |u| : (up = u.parent) if (u.removed) return error.InvalidXfa;
        var i = chain.items.len;
        while (i > 0) {
            i -= 1;
            const n = chain.items[i];
            if (n.el == null) try f.make(n);
        }
        return d.el.?;
    }

    /// Create the element of `d`, whose parent has one, and first those of
    /// its earlier namesakes still without one.
    fn make(f: *Form, d: *DNode) Error!void {
        if (d.is_data) {
            const ds = try f.ensureDatasets();
            const pfx = ds.prefix();
            const el = try xml.createElement(f.a, if (pfx.len > 0) try std.mem.concat(f.a, u8, &.{ pfx, ":data" }) else "data");
            try ds.insertChild(f.a, 0, el);
            d.el = el;
            f.changed = true;
            return;
        }
        const list = (try f.named(d.parent.?, d.name)).?;
        while (list.made < d.rank) : (list.made += 1) {
            const sib = list.nodes.items[list.made];
            if (sib.el == null) try f.makeOne(sib);
        }
        try f.makeOne(d);
        if (list.made == d.rank) list.made += 1;
    }

    /// Append the element of `d` to its parent's; `order` moves it into
    /// place before saving.
    fn makeOne(f: *Form, d: *DNode) Error!void {
        const parent = d.parent.?;
        const el = try xml.createElement(f.a, d.name);
        const ns = try f.defaultNs(parent);
        const desc = try f.describe(d);
        // In the namespace the data description gives it.
        if (desc) |dn| if (!std.mem.eql(u8, dn.ns, ns)) {
            try el.setAttr(f.a, "xmlns", dn.ns);
            d.default_ns = dn.ns;
        };
        try parent.el.?.appendChildNs(f.a, el, d.default_ns orelse ns);
        if (desc) |dn| {
            try f.requireAttrs(el, dn);
            if (xfadd.nullType(dn) == .exclude) try f.excludable.append(f.a, d);
        }
        try f.fresh.put(f.a, el, {});
        if (!parent.grown) {
            parent.grown = true;
            try f.grown.append(f.a, parent);
        }
        d.el = el;
        if (d.group) try f.new_groups.append(f.a, d);
        f.changed = true;
    }

    /// Put the elements created in binding order among their siblings:
    /// before the first later sibling that already had one. (Inserting
    /// each in place as it is created would take quadratic time.)
    fn order(f: *Form) Error!void {
        for (f.grown.items) |p| {
            p.grown = false;
            const pel = p.el.?;
            var present: std.AutoHashMapUnmanaged(*const xml.Node, void) = .empty;
            for (pel.children.items) |c| if (f.fresh.contains(c)) try present.put(f.a, c, {});
            if (present.count() == 0) continue;
            var out: std.ArrayList(*xml.Node) = .empty;
            try out.ensureTotalCapacity(f.a, pel.children.items.len);
            const dn = p.children.items;
            var di: usize = 0;
            for (pel.children.items) |c| {
                if (present.contains(c)) continue;
                if (c.kind == .element) {
                    // The new elements of the data nodes before this one.
                    while (di < dn.len and dn[di].el != c) : (di += 1) {
                        if (dn[di].el) |e| if (present.contains(e)) out.appendAssumeCapacity(e);
                    }
                    if (di < dn.len) di += 1;
                }
                out.appendAssumeCapacity(c);
            }
            for (dn[di..]) |d| if (d.el) |e| if (present.contains(e)) out.appendAssumeCapacity(e);
            pel.children = out;
            if (try f.describe(p)) |desc| if (xfadd.model(desc) != .unordered) try f.orderDescribed(pel, desc, &present);
        }
        f.grown.clearRetainingCapacity();
    }

    /// Move the new elements under `pel` (`fresh`) to their places in the
    /// order of the data description: before the first older element the
    /// description puts after them. Elements it does not describe stay
    /// where binding put them.
    fn orderDescribed(f: *Form, pel: *xml.Node, desc: *const xml.Node, fresh: *const std.AutoHashMapUnmanaged(*const xml.Node, void)) Error!void {
        const Placed = struct { el: *xml.Node, rank: usize };
        var news: std.ArrayList(Placed) = .empty;
        for (pel.children.items) |c| if (fresh.contains(c)) {
            try f.spend(1);
            const r = xfadd.rank(desc, c.localName()) orelse continue;
            try news.append(f.a, .{ .el = c, .rank = r });
        };
        if (news.items.len == 0) return;
        std.sort.insertion(Placed, news.items, {}, struct {
            fn lt(_: void, x: Placed, y: Placed) bool {
                return x.rank < y.rank;
            }
        }.lt);
        var moving: std.AutoHashMapUnmanaged(*const xml.Node, void) = .empty;
        for (news.items) |x| try moving.put(f.a, x.el, {});
        var out: std.ArrayList(*xml.Node) = .empty;
        try out.ensureTotalCapacity(f.a, pel.children.items.len);
        var next: usize = 0;
        for (pel.children.items) |c| {
            if (moving.contains(c)) continue;
            if (c.kind == .element) if (xfadd.rank(desc, c.localName())) |r| {
                while (next < news.items.len and news.items[next].rank < r) : (next += 1) out.appendAssumeCapacity(news.items[next].el);
            };
            out.appendAssumeCapacity(c);
        }
        for (news.items[next..]) |x| out.appendAssumeCapacity(x.el);
        pel.children = out;
    }

    /// Give `el` the attributes description node `desc` requires
    /// (dd:reqAttrs), empty, where it lacks them.
    fn requireAttrs(f: *Form, el: *xml.Node, desc: *const xml.Node) Error!void {
        var it = std.mem.tokenizeAny(u8, xfadd.reqAttrs(desc), " \t\r\n");
        while (it.next()) |name| {
            try f.spend(1);
            if (el.attr(name) != null) continue;
            if (std.mem.indexOfScalar(u8, name, ':')) |i| {
                // A prefixed name: declare the prefix as the description does.
                const pfx = name[0..i];
                const ns = desc.lookupNamespace(pfx) orelse continue;
                if (!std.mem.eql(u8, el.lookupNamespace(pfx) orelse "", ns)) {
                    try el.setAttr(f.a, try std.mem.concat(f.a, u8, &.{ "xmlns:", pfx }), ns);
                }
            }
            try el.setAttr(f.a, name, "");
            f.changed = true;
        }
    }

    /// Before saving: the attributes the data description requires on
    /// data elements that lack them, and no element for new null values
    /// it excludes.
    fn applyDescription(f: *Form) Error!void {
        for (f.excludable.items) |d| {
            const el = d.el orelse continue;
            if (d.removed or d.group or el.attrs.items.len > 0) continue;
            if (el.children.items.len > 0) continue;
            const pel = el.parent orelse continue;
            pel.removeChild(el);
            d.el = null;
            f.changed = true;
        }
        f.excludable.clearRetainingCapacity();
        if (!f.req_attrs) return;
        var stack: std.ArrayList(*DNode) = .empty;
        try stack.append(f.a, f.data);
        while (stack.pop()) |d| {
            try f.spend(1);
            if (d.el) |el| if (!d.is_data) if (try f.describe(d)) |desc| try f.requireAttrs(el, desc);
            for (d.children.items) |c| if (c.el != null and !c.removed) try stack.append(f.a, c);
        }
    }

    /// The default namespace in scope at the element of `d`, which new
    /// unprefixed children get.
    fn defaultNs(f: *Form, d: *DNode) Error![]const u8 {
        var chain: std.ArrayList(*DNode) = .empty;
        var cur = d;
        const ns = while (true) {
            if (cur.default_ns) |ns| break ns;
            const el = cur.el.?;
            if (el.attr("xmlns")) |v| break v;
            const p = cur.parent orelse break (el.lookupNamespace("") orelse "");
            try chain.append(f.a, cur);
            cur = p;
        };
        cur.default_ns = ns;
        for (chain.items) |c| c.default_ns = ns;
        return ns;
    }

    /// A prefix bound to the datasets namespace at the element of `d`.
    fn dsPrefix(f: *Form, d: *DNode) Error!?[]const u8 {
        var chain: std.ArrayList(*DNode) = .empty;
        var cur = d;
        const pfx: ?[]const u8 = while (true) {
            if (cur.ds_known) break cur.ds_prefix;
            const el = cur.el.?;
            if (datasetsPrefix(el)) |p| break p;
            // At the data node, look through the packet above it.
            const p = cur.parent orelse break ancestorsDatasetsPrefix(el);
            try chain.append(f.a, cur);
            cur = p;
        };
        try chain.append(f.a, cur);
        for (chain.items) |c| {
            c.ds_known = true;
            c.ds_prefix = pfx;
        }
        return pfx;
    }

    /// Mark new data groups that stayed empty as groups, as Acrobat does:
    /// an empty element would otherwise read as a data value.
    fn markGroups(f: *Form) Error!void {
        for (f.new_groups.items) |d| {
            const el = d.el.?;
            if (el.hasElementChildren()) continue;
            const pfx = (try f.dsPrefix(d)) orelse blk: {
                try el.setAttr(f.a, "xmlns:xfa", ns_datasets);
                break :blk "xfa";
            };
            try el.setAttr(f.a, try std.mem.concat(f.a, u8, &.{ pfx, ":dataNode" }), "dataGroup");
        }
        f.new_groups.clearRetainingCapacity();
    }

    /// Create the data groups of the instances only the data keeps (see
    /// `persist`), so that the form has them when it is opened again.
    fn keepInstances(f: *Form) Error!void {
        for (f.persist.items) |d| {
            if (d.el != null) continue;
            _ = f.materialize(d) catch |e| switch (e) {
                // Taken out of the data since.
                error.InvalidXfa => continue,
                else => return e,
            };
        }
        f.persist.clearRetainingCapacity();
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
            if (try f.arrayUtf16()) |be| d.encoding = if (be) .utf16be else .utf16le;
            f.ds_doc = d;
            f.datasets = d.root().?;
        }
        f.changed = true;
        return f.datasets.?;
    }

    pub fn setValue(f: *Form, d: *DNode, v: XValue) Error!void {
        if (d.attr_owner) |owner| {
            const s = switch (v) {
                .one => |x| x,
                .many => |list| try std.mem.join(f.a, "\n", list),
            };
            if (std.mem.eql(u8, owner.attr(d.attr_name) orelse "", s)) return;
            try owner.setAttr(f.a, d.attr_name, try f.a.dupe(u8, s));
            f.changed = true;
            return;
        }
        const existed = d.el != null;
        const null_type: xfadd.NullType = if (try f.describe(d)) |dn| xfadd.nullType(dn) else .empty;
        // A null value that the data description leaves out is not
        // written into new data.
        if (!existed and null_type == .exclude and v == .one and v.one.len == 0) return;
        const el = try f.materialize(d);
        switch (v) {
            .one => |s| {
                const was_nil = xfadd.isNil(el);
                if (existed and !was_nil and !el.hasElementChildren() and std.mem.eql(u8, try el.textContent(f.a), s)) return;
                try el.setText(f.a, s);
                try f.setNil(el, s.len == 0 and null_type == .xsi);
            },
            .many => |list| {
                el.children.clearRetainingCapacity();
                const pfx = el.prefix();
                const vname = if (pfx.len > 0) try std.mem.concat(f.a, u8, &.{ pfx, ":value" }) else "value";
                for (list) |s| {
                    // Same prefix as `el`, so the same namespace.
                    const c = try xml.createElement(f.a, vname);
                    try el.appendChildNs(f.a, c, el.ns);
                    try c.setText(f.a, s);
                }
            },
        }
        f.changed = true;
    }

    /// Mark `el` null with xsi:nil="true", or take that mark away (a
    /// value makes a node non-null).
    fn setNil(f: *Form, el: *xml.Node, nil: bool) Error!void {
        if (!nil) {
            const name = xfadd.nilName(el) orelse return;
            if (!xfadd.isNil(el)) return;
            for (el.attrs.items, 0..) |at, i| if (std.mem.eql(u8, at.name, name)) {
                _ = el.attrs.orderedRemove(i);
                el.raw = null;
                break;
            };
            f.changed = true;
            return;
        }
        if (xfadd.isNil(el)) return;
        if (xfadd.nilName(el)) |name| return el.setAttr(f.a, name, "true");
        var pfx: []const u8 = "xsi";
        if (el.lookupNamespace(pfx)) |ns| {
            if (!std.mem.eql(u8, ns, xfadd.ns_xsi)) pfx = "xsi1";
        }
        if (!std.mem.eql(u8, el.lookupNamespace(pfx) orelse "", xfadd.ns_xsi)) {
            try el.setAttr(f.a, try std.mem.concat(f.a, u8, &.{ "xmlns:", pfx }), xfadd.ns_xsi);
        }
        try el.setAttr(f.a, try std.mem.concat(f.a, u8, &.{ pfx, ":nil" }), "true");
        f.changed = true;
    }

    // The data DOM as scripts change it (xfa.datasets.createNode,
    // nodes.append, insert and remove, loadXML).

    /// A new data group or data value, in no parent yet (see moveData).
    pub fn createData(f: *Form, group: bool, name: []const u8, ns: []const u8) Error!*DNode {
        if (!validName(name)) return error.InvalidXfa;
        const el = try xml.createElement(f.a, try f.a.dupe(u8, name));
        if (ns.len > 0) {
            el.ns = try f.a.dupe(u8, ns);
            try el.setAttr(f.a, "xmlns", el.ns);
        }
        const d = try f.a.create(DNode);
        d.* = .{ .name = el.localName(), .el = el, .removed = true, .group = group };
        if (group) try f.new_groups.append(f.a, d);
        return d;
    }

    /// Put `d` under data group `parent`, before its child `before` (at
    /// the end when null), taking it from where it was.
    pub fn moveData(f: *Form, d: *DNode, parent: *DNode, before: ?*DNode) Error!void {
        if (d.is_data or d.attr_owner != null or parent.attr_owner != null) return error.InvalidXfa;
        if (before) |b| if (b == d or b.parent != parent) return error.InvalidXfa;
        // Not into itself.
        var up: ?*DNode = parent;
        var steps: usize = 0;
        while (up) |u| : (up = u.parent) {
            if (u == d) return error.InvalidXfa;
            steps += 1;
            if (steps > max_depth * 4) return error.TooComplex;
        }
        if (d.parent != null) try f.detachData(d);
        const pel = try f.materialize(parent);
        const el = d.el orelse blk: {
            const e = try xml.createElement(f.a, d.name);
            d.el = e;
            break :blk e;
        };
        var ci = parent.children.items.len;
        var xi = pel.children.items.len;
        if (before) |b| {
            ci = indexOfData(parent.children.items, b) orelse ci;
            if (b.attr_owner != null) {
                xi = 0;
            } else {
                const bel = try f.materialize(b);
                xi = pel.indexOf(bel) orelse xi;
            }
        }
        try pel.insertChild(f.a, xi, el);
        try parent.children.insert(f.a, ci, d);
        d.parent = parent;
        d.removed = false;
        try f.rescope(d, parent.depth + 1);
        try f.reindex(parent, d.name);
        f.found.clearRetainingCapacity();
        f.changed = true;
    }

    /// Take `d` out of the data DOM; moveData can put it back. An
    /// attribute value is removed from its element.
    pub fn detachData(f: *Form, d: *DNode) Error!void {
        if (d.is_data) return error.InvalidXfa;
        const parent = d.parent orelse return;
        if (indexOfData(parent.children.items, d)) |i| _ = parent.children.orderedRemove(i);
        if (d.attr_owner) |owner| {
            for (owner.attrs.items, 0..) |at, i| if (std.mem.eql(u8, at.name, d.attr_name)) {
                _ = owner.attrs.orderedRemove(i);
                owner.raw = null;
                break;
            };
        } else if (d.el) |el| if (parent.el) |pel| pel.removeChild(el);
        d.parent = null;
        d.removed = true;
        try f.reindex(parent, d.name);
        f.found.clearRetainingCapacity();
        f.changed = true;
    }

    /// Rename data node `d` (its element keeps its prefix).
    pub fn renameData(f: *Form, d: *DNode, name: []const u8) Error!void {
        if (d.is_data or d.attr_owner != null or !validName(name)) return error.InvalidXfa;
        if (std.mem.eql(u8, d.name, name)) return;
        const old = d.name;
        const el = try f.materialize(d);
        const pfx = el.prefix();
        el.name = if (pfx.len > 0) try std.mem.concat(f.a, u8, &.{ pfx, ":", name }) else try f.a.dupe(u8, name);
        el.raw = null;
        d.name = el.localName();
        if (d.parent) |p| {
            try f.reindex(p, old);
            try f.reindex(p, d.name);
        }
        f.found.clearRetainingCapacity();
        f.changed = true;
    }

    /// Add the XML in `bytes` under data group `d` (loadXML): its root
    /// element, or with `ignore_root` the root's children; `overwrite`
    /// first takes out what `d` holds. Returns the nodes added.
    pub fn loadXml(f: *Form, d: *DNode, bytes: []const u8, ignore_root: bool, overwrite: bool) Error!usize {
        if (d.attr_owner != null or d.removed) return error.InvalidXfa;
        if (bytes.len > max_load_xml) return error.TooComplex;
        // The nodes keep slices of the text, which a script may have made
        // in memory its run gives back.
        const parsed = xml.parse(f.a, try f.a.dupe(u8, bytes)) catch |err| return mapXml(err);
        const root = parsed.root() orelse return error.InvalidXfa;
        const pel = try f.materialize(d);
        if (overwrite) {
            const old = try f.a.dupe(*DNode, d.children.items);
            for (old) |c| if (c.attr_owner == null) try f.detachData(c);
            var i = pel.children.items.len;
            while (i > 0) {
                i -= 1;
                const c = pel.children.items[i];
                if (c.kind != .element and c.kind != .pi) _ = pel.children.orderedRemove(i);
            }
        }
        var tops: std.ArrayList(*xml.Node) = .empty;
        if (ignore_root) {
            for (root.children.items) |c| if (c.kind == .element) try tops.append(f.a, c);
            // Text under the root is the group's value.
            if (tops.items.len == 0) {
                const text = try root.textContent(f.a);
                if (text.len > 0) try pel.appendChild(f.a, try xml.createText(f.a, text));
            }
        } else try tops.append(f.a, root);
        var names: std.ArrayList([]const u8) = .empty;
        for (tops.items) |c| {
            try f.spend(1);
            c.parent = null;
            try pel.appendChild(f.a, c);
            const n = try f.a.create(DNode);
            n.* = .{ .name = c.localName(), .el = c, .parent = d, .depth = d.depth + 1 };
            try d.children.append(f.a, n);
            for (c.attrs.items) |at| {
                if (std.mem.indexOfScalar(u8, at.name, ':') != null or std.mem.eql(u8, at.name, "xmlns")) continue;
                const v = try f.a.create(DNode);
                v.* = .{ .name = at.name, .parent = n, .depth = n.depth + 1, .attr_owner = c, .attr_name = at.name };
                try n.children.append(f.a, v);
            }
            try wrapChildren(f.a, n, c, n.depth);
            try names.append(f.a, n.name);
        }
        for (names.items) |nm| try f.reindex(d, nm);
        f.found.clearRetainingCapacity();
        f.changed = true;
        return tops.items.len;
    }

    /// A copy of `d` in no parent (with its descendants when `deep`).
    pub fn cloneData(f: *Form, d: *DNode, deep: bool) Error!*DNode {
        if (d.is_data or d.attr_owner != null) return error.InvalidXfa;
        const src = d.el orelse return f.createData(d.group, d.name, "");
        var budget: usize = 0;
        const el = try cloneXml(f.a, src, deep, 0, &budget);
        const n = try f.a.create(DNode);
        n.* = .{ .name = el.localName(), .el = el, .removed = true, .group = d.group };
        for (el.attrs.items) |at| {
            if (std.mem.indexOfScalar(u8, at.name, ':') != null or std.mem.eql(u8, at.name, "xmlns")) continue;
            const v = try f.a.create(DNode);
            v.* = .{ .name = at.name, .parent = n, .depth = 1, .attr_owner = el, .attr_name = at.name };
            try n.children.append(f.a, v);
        }
        if (deep) try wrapChildren(f.a, n, el, 0);
        try f.spend(budget);
        return n;
    }

    /// Set attribute `name` of data group or value `d` (setAttribute),
    /// which data references can then reach.
    pub fn setDataAttr(f: *Form, d: *DNode, name: []const u8, value: []const u8) Error!void {
        if (d.attr_owner != null or !validName(name)) return error.InvalidXfa;
        const el = try f.materialize(d);
        const nm = try f.a.dupe(u8, name);
        try el.setAttr(f.a, nm, try f.a.dupe(u8, value));
        f.changed = true;
        if (std.mem.indexOfScalar(u8, nm, ':') != null or std.mem.eql(u8, nm, "xmlns")) return;
        // Its data value, after the other attributes' (once).
        var at: usize = 0;
        for (d.children.items) |c| {
            if (c.attr_owner == null) break;
            if (std.mem.eql(u8, c.attr_name, nm)) return;
            at += 1;
        }
        const v = try f.a.create(DNode);
        v.* = .{ .name = nm, .parent = d, .depth = d.depth + 1, .attr_owner = el, .attr_name = nm };
        try d.children.insert(f.a, at, v);
        try f.reindex(d, nm);
    }

    /// The XML of data node `d` (saveXML), indented with `pretty`.
    pub fn saveXml(f: *Form, gpa: Allocator, d: *DNode, pretty: bool) Error![]u8 {
        var aw: Writer.Allocating = .init(gpa);
        errdefer aw.deinit();
        const w = &aw.writer;
        if (d.attr_owner) |owner| {
            xml.escape(w, owner.attr(d.attr_name) orelse "", false) catch return error.OutOfMemory;
            return aw.toOwnedSlice();
        }
        w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n") catch return error.OutOfMemory;
        if (d.el) |el| {
            if (pretty) writePretty(f.a, w, el, 0) catch return error.OutOfMemory else xml.writeNode(f.a, w, el) catch return error.OutOfMemory;
        } else w.print("<{s}/>", .{d.name}) catch return error.OutOfMemory;
        w.writeByte('\n') catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }

    /// Set depths and forget namespace scopes below a moved node.
    fn rescope(f: *Form, d: *DNode, depth: usize) Error!void {
        var stack: std.ArrayList(struct { *DNode, usize }) = .empty;
        try stack.append(f.a, .{ d, depth });
        while (stack.pop()) |e| {
            try f.spend(1);
            const n, const dep = e;
            n.depth = dep;
            n.default_ns = null;
            n.ds_known = false;
            n.ds_prefix = null;
            for (n.children.items) |c| try stack.append(f.a, .{ c, dep + 1 });
        }
    }

    /// Index again the children of `parent` called `name`, after the data
    /// DOM changed.
    fn reindex(f: *Form, parent: *DNode, name: []const u8) Error!void {
        if (!parent.indexed) return;
        const gop = try f.names.getOrPut(f.a, .{ .parent = parent, .name = name });
        if (!gop.found_existing) {
            gop.value_ptr.* = try f.a.create(Named);
            gop.value_ptr.*.* = .{};
        }
        const list = gop.value_ptr.*;
        list.nodes.clearRetainingCapacity();
        list.next_value = 0;
        list.next_group = 0;
        for (parent.children.items) |c| if (std.mem.eql(u8, c.name, name)) {
            c.rank = list.nodes.items.len;
            try list.nodes.append(f.a, c);
        };
        list.made = 0;
        while (list.made < list.nodes.items.len and list.nodes.items[list.made].el != null) list.made += 1;
    }

    /// Write the data back as it is (bound and changed elements only, not
    /// instances or order as `save` does): for a copy meant for viewing.
    fn writeData(f: *Form) Error!void {
        const da = f.doc.allocator();
        switch (f.src) {
            .single => |s| try s.setDecoded(da, try da.dupe(u8, try f.xdp.?.toBytes(f.a))),
            .packets => {
                const s = f.ds_stream orelse return;
                try s.setDecoded(da, try da.dupe(u8, try f.ds_doc.?.toBytes(f.a)));
            },
        }
    }

    /// Write the datasets packet back into the document.
    fn save(f: *Form) Error!void {
        if (!f.changed) return;
        try f.keepInstances();
        try f.order();
        try f.applyDescription();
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
        // The saved state goes with the data now stored.
        try f.stamp();
    }

    /// The current value of a field: its data, or the template default.
    pub fn current(f: *Form, inst: *const Inst) ![]const []const u8 {
        if (inst.data) |d| if (d.attr_owner) |owner| return f.a.dupe([]const u8, &.{owner.attr(d.attr_name) orelse ""});
        if (inst.data) |d| if (d.el) |el| {
            if (xfadd.isNil(el)) return f.a.dupe([]const u8, &.{""});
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

/// Largest XML text loadXML takes.
pub const max_load_xml = 4 * 1024 * 1024;

fn indexOfData(list: []const *DNode, d: *const DNode) ?usize {
    for (list, 0..) |x, i| if (x == d) return i;
    return null;
}

/// An XML name for a data node: no spaces or markup, at most 256 bytes.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 256) return false;
    if (std.ascii.isDigit(name[0]) or name[0] == '-' or name[0] == '.') return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', ':' => {},
        else => if (c < 0x80) return false,
    };
    return true;
}

/// A copy of element `n` (its descendants too when `deep`), bounded by
/// xml.max_depth; `budget` counts the nodes copied.
fn cloneXml(a: Allocator, n: *const xml.Node, deep: bool, depth: usize, budget: *usize) Error!*xml.Node {
    if (depth > xml.max_depth) return error.TooComplex;
    budget.* += 1;
    if (budget.* > max_work) return error.TooComplex;
    const c = try a.create(xml.Node);
    c.* = .{ .kind = n.kind, .name = n.name, .ns = n.ns, .text = n.text, .empty_tag = n.empty_tag };
    try c.attrs.appendSlice(a, n.attrs.items);
    // Without `deep`, an element keeps its text but not its elements.
    for (n.children.items) |k| {
        if (!deep and k.kind == .element) continue;
        const kc = try cloneXml(a, k, deep, depth + 1, budget);
        kc.parent = c;
        try c.children.append(a, kc);
    }
    return c;
}

/// Write element `n` with each element child on a line of its own,
/// indented; elements with text are written as they are.
fn writePretty(a: Allocator, w: *Writer, n: *const xml.Node, depth: usize) !void {
    var has_text = false;
    var has_el = false;
    for (n.children.items) |c| switch (c.kind) {
        .element => has_el = true,
        .text, .cdata => if (std.mem.trim(u8, c.text, " \t\r\n").len > 0) {
            has_text = true;
        },
        else => {},
    };
    if (has_text or !has_el or depth > xml.max_depth) return xml.writeNode(a, w, n);
    try w.writeByte('<');
    try w.writeAll(n.name);
    for (n.attrs.items) |at| {
        try w.print(" {s}=\"", .{at.name});
        try xml.escape(w, at.value, true);
        try w.writeByte('"');
    }
    try w.writeAll(">\n");
    for (n.children.items) |c| if (c.kind == .element) {
        try w.splatByteAll(' ', (depth + 1) * 2);
        try writePretty(a, w, c, depth + 1);
        try w.writeByte('\n');
    };
    try w.splatByteAll(' ', depth * 2);
    try w.print("</{s}>", .{n.name});
}

fn mapXml(err: xml.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidXml => error.InvalidXfa,
        error.TooDeep => error.TooComplex,
    };
}

/// The prefix an element declares for the datasets namespace.
fn datasetsPrefix(el: *const xml.Node) ?[]const u8 {
    for (el.attrs.items) |at| if (std.mem.startsWith(u8, at.name, "xmlns:") and std.mem.eql(u8, at.value, ns_datasets)) return at.name[6..];
    return null;
}

fn ancestorsDatasetsPrefix(el: *const xml.Node) ?[]const u8 {
    var up = el.parent;
    while (up) |u| : (up = u.parent) if (datasetsPrefix(u)) |p| return p;
    return null;
}

/// A data value or (with element children other than `<value>` or XHTML)
/// a data group; nodes still to be created fit either.
fn kindFits(d: *const DNode, value: bool) bool {
    // Attributes are left to data references and global fields.
    if (d.attr_owner != null) return false;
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

/// The child of template node `t` called `name`.
fn namedChild(t: *const TNode, name: []const u8) ?*const TNode {
    for (t.children.items) |c| if (c.name) |cn| if (std.mem.eql(u8, cn, name)) return c;
    return null;
}

fn stepName(step: []const u8) Step {
    const open = std.mem.indexOfScalar(u8, step, '[') orelse return .{ .base = step, .index = 0 };
    const close = std.mem.indexOfScalarPos(u8, step, open, ']') orelse return .{ .base = step[0..open], .index = 0 };
    return .{ .base = step[0..open], .index = std.fmt.parseInt(usize, step[open + 1 .. close], 10) catch 0 };
}

// Values

pub const XValue = union(enum) {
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
            // A save value stays; a display text becomes its save value.
            if (wanted.len > 8 and t.items.len > 8) {
                // Many selections from a long list: look them up.
                var map: std.StringHashMapUnmanaged([]const u8) = .empty;
                for (t.items, 0..) |display, i| {
                    const gop = try map.getOrPut(a, display);
                    if (!gop.found_existing) gop.value_ptr.* = if (i < t.save.len) t.save[i] else display;
                }
                for (t.save) |s| try map.put(a, s, s);
                for (wanted, out) |w, *o| o.* = map.get(w) orelse w;
            } else for (wanted, out) |w, *o| {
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

/// How a fill or import runs the form's scripts.
pub const ScriptOptions = struct {
    /// Run the scripts (events, calculations, validations).
    scripts: bool = true,
    /// The time scripts see, in milliseconds since 1970 (UTC).
    now: i64 = 0,
    /// A field (a button) to click once the values are entered, by SOM
    /// path: its click event runs, as when it is clicked in the editor.
    click: ?[]const u8 = null,
    /// An event of the form as a whole to run then (see FormEvent).
    event: ?FormEvent = null,
    /// Only open the form (see `openForm`).
    opening: bool = false,
};

/// Events of the form as a whole that a viewer runs around what it does:
/// printing (prePrint, postPrint), signing (preSign, postSign) and
/// closing the document (docClose).
pub const FormEvent = enum {
    pre_print,
    post_print,
    pre_sign,
    post_sign,
    doc_close,

    /// By its XFA name (prePrint ...).
    pub fn parse(name: []const u8) ?FormEvent {
        inline for (@typeInfo(FormEvent).@"enum".field_names) |n| {
            const e = @field(FormEvent, n);
            if (std.mem.eql(u8, e.activity().name(), name)) return e;
        }
        return null;
    }

    pub fn activity(e: FormEvent) xfascript.Activity {
        return switch (e) {
            .pre_print => .pre_print,
            .post_print => .post_print,
            .pre_sign => .pre_sign,
            .post_sign => .post_sign,
            .doc_close => .doc_close,
        };
    }
};

pub const Request = xfascript.Request;

pub const Note = xfascript.Note;

pub const FillResult = struct {
    /// Values written into the data.
    written: usize = 0,
    /// Entries that matched an XFA field but no AcroForm field.
    xfa_only: usize = 0,
    /// Entries that matched no field at all (AcroForm entries never do).
    unknown: []const []const u8 = &.{},
    /// XFA fields that hold no value (buttons, signatures).
    skipped: []const []const u8 = &.{},
    /// Fields the form's scripts changed.
    calculated: usize = 0,
    /// Subform instances added for the values given (more records than
    /// the form had instances), and added and removed by scripts.
    added: usize = 0,
    script_added: usize = 0,
    script_removed: usize = 0,
    /// The field to click was found (and its events run).
    clicked: bool = false,
    /// A script of the form event (ScriptOptions.event) cancelled what
    /// the viewer was about to do (xfa.event.cancelAction).
    cancelled: bool = false,
    /// What the scripts asked the viewer to do: import or export the
    /// data, print.
    requests: []const Request = &.{},
    /// What the scripts reported: errors, failed validations, messages.
    notes: []const Note = &.{},
    /// `openForm`: the scripts changed the form (its data or saved state).
    modified: bool = false,
};

/// Write values into the XFA data, then run the form's scripts (unless
/// `opts.scripts` is false). Entries that matched an AcroForm field are
/// written even when the template does not know them (by name path).
/// AcroForm fields of a hybrid form whose values the scripts changed are
/// set too. Name lists and notes in the result are allocated from the
/// document arena.
pub fn fill(doc: *Document, gpa: Allocator, entries: []const Entry, opts: ScriptOptions) Error!FillResult {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const da = doc.allocator();
    var res: FillResult = .{};
    var unknown: std.ArrayList([]const u8) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    var f = (try Form.load(doc, a)) orelse {
        for (entries) |e| if (!e.acroform) try unknown.append(da, e.value.name);
        res.unknown = try unknown.toOwnedSlice(da);
        return res;
    };
    const dom = opts.scripts and f.template != null and xfascript.hasScripts(f.template.?);
    f.dom = dom;
    try f.bind();
    if (f.dynamic) {
        // Values for more instances of a subform than the form has: the
        // data gets their groups, and the form is merged again.
        for (entries) |e| {
            if (e.acroform or (try f.lookup(e.value.name)) != null) continue;
            res.added += try f.extendFor(e.value.name);
        }
        if (res.added > 0) {
            try f.save();
            f = (try Form.load(doc, a)) orelse return error.InvalidXfa;
            f.dom = dom;
            try f.bind();
        }
    }
    for (entries) |e| {
        const name = e.value.name;
        if (try f.lookup(name)) |inst| {
            if (!inst.t.holdsValue()) {
                if (!e.acroform) try skipped.append(da, name);
                continue;
            }
            if (!e.acroform) res.xfa_only += 1;
            const xv = try xfaValue(a, inst.t, e.value);
            if (inst.node) |n| try xfascript.userValue(a, n, switch (xv) {
                .one => |v| v,
                .many => |list| try std.mem.join(a, "\n", list),
            }, try std.mem.join(a, "\n", try f.current(inst)));
            // Fields bound to no data (match="none") keep their value in
            // the form only.
            const d = inst.data orelse continue;
            try f.setValue(d, xv);
            res.written += 1;
        } else if (e.acroform) {
            const d = (try f.pathNode(name)) orelse continue;
            const v = e.value;
            try f.setValue(d, .{ .one = if (v.values.len > 0) try std.mem.join(a, "\n", v.values) else v.value });
            res.written += 1;
        } else try unknown.append(da, name);
    }
    var changed: std.ArrayList([]const u8) = .empty;
    var notes: std.ArrayList(Note) = .empty;
    if (res.added > 0) try notes.append(da, .{ .level = .info, .text = try std.fmt.allocPrint(da, "added {d} subform instance(s) for the values given", .{res.added}) });
    if (f.root_node) |root| {
        const run = try runScripts(f, gpa, a, root, opts);
        try notes.appendSlice(da, run.notes);
        res.calculated = run.changed.len;
        res.script_added = run.added;
        res.script_removed = run.removed;
        res.clicked = run.clicked;
        res.cancelled = run.cancelled;
        res.requests = run.requests;
        for (run.changed) |n| if (n.data != null) try changed.append(a, n.som);
        // Merged again by a script: the data is that form's.
        if (run.form) |g| f = g;
        if (run.state_changed and opts.event != .doc_close) try f.saveState();
    }
    res.notes = try notes.toOwnedSlice(da);
    res.unknown = try unknown.toOwnedSlice(da);
    res.skipped = try skipped.toOwnedSlice(da);
    // A closed form is not saved.
    if (opts.event == .doc_close) return res;
    try f.save();
    if (changed.items.len > 0) _ = try syncAcroForm(doc, gpa, changed.items);
    return res;
}

/// Run an event of the form as a whole (see FormEvent), as a viewer does
/// around printing, signing and closing; the values its scripts set are
/// saved (except after docClose, which changes nothing).
pub fn formEvent(doc: *Document, gpa: Allocator, event: FormEvent, opts: ScriptOptions) Error!FillResult {
    var o = opts;
    o.event = event;
    return fill(doc, gpa, &.{}, o);
}

/// Open the form as a viewer does when it opens the document: the
/// initialize, indexChange, calculate, ready and docReady scripts run,
/// and what they change (values, instances, the form state) is saved;
/// nothing is validated and preSave and postSave do not run.
/// `modified` says whether the form changed.
pub fn openForm(doc: *Document, gpa: Allocator, opts: ScriptOptions) Error!FillResult {
    const before = try exportXml(doc, gpa, true);
    defer gpa.free(before);
    var o = opts;
    o.opening = true;
    o.click = null;
    o.event = null;
    var res = try fill(doc, gpa, &.{}, o);
    const after = try exportXml(doc, gpa, true);
    defer gpa.free(after);
    res.modified = !std.mem.eql(u8, before, after);
    return res;
}

/// Click field `name` of the XFA form (by SOM path), as the editor does:
/// the form opens, the field's click events (and the mouse, enter and
/// exit events around them) run, then calculations, validations,
/// preSave and postSave, and the data is saved (see fill).
pub fn click(doc: *Document, gpa: Allocator, name: []const u8, opts: ScriptOptions) Error!FillResult {
    var o = opts;
    o.click = name;
    return fill(doc, gpa, &.{}, o);
}

const ScriptRun = struct {
    notes: []const Note,
    changed: []const *xfascript.FNode,
    added: usize = 0,
    removed: usize = 0,
    clicked: bool = false,
    cancelled: bool = false,
    requests: []const Request = &.{},
    form: ?*Form = null,
    state_changed: bool = false,
};

/// Run the scripts of a form bound with its DOM; notes go to the
/// document arena.
fn runScripts(f: *Form, gpa: Allocator, a: Allocator, root: *xfascript.FNode, opts: ScriptOptions) Error!ScriptRun {
    _ = a;
    const r = xfascript.run(f, gpa, f.a, root, .{ .now = opts.now, .click = opts.click, .event = if (opts.event) |e| e.activity() else null, .opening = opts.opening }) catch |e| return switch (e) {
        error.OutOfMemory => if (f.tooLarge()) error.TooComplex else error.OutOfMemory,
        else => error.TooComplex,
    };
    const da = f.doc.allocator();
    const notes = try da.alloc(Note, r.notes.len);
    for (r.notes, notes) |n, *o| o.* = .{ .level = n.level, .text = try da.dupe(u8, n.text) };
    const requests = try da.alloc(Request, r.requests.len);
    for (r.requests, requests) |q, *o| o.* = .{ .kind = q.kind, .file = try da.dupe(u8, q.file), .xdp = q.xdp };
    return .{ .notes = notes, .changed = r.changed, .added = r.added, .removed = r.removed, .clicked = r.clicked, .cancelled = r.cancelled, .requests = requests, .form = r.form, .state_changed = r.state_changed };
}

// Listing

/// The fields of the XFA form, named by SOM path, with their current
/// values. Memory belongs to the document arena. Empty without XFA.
pub fn listFields(doc: *Document, gpa: Allocator) Error![]forms.Field {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // The list counts against the form's memory limit too.
    var listed: Meter = .{ .child = doc.allocator() };
    const da = listed.allocator();
    const f = (try Form.load(doc, a)) orelse return &.{};
    // The form DOM, for the state the form was saved in.
    f.dom = f.template != null;
    try f.bind();
    // Sized once: grown in the document arena, the list would leave each
    // smaller copy behind.
    var out: std.ArrayList(forms.Field) = try .initCapacity(da, f.insts.items.len);
    // States and options, shared by the instances of a template field.
    const Shared = struct { states: []const []const u8 = &.{}, options: []const forms.Option = &.{} };
    var shared: std.AutoHashMapUnmanaged(*const TNode, Shared) = .empty;
    for (f.insts.items) |inst| {
        const t = inst.t;
        const gop = try shared.getOrPut(a, t);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
            if (t.kind == .excl_group) {
                gop.value_ptr.states = try dupeAll(da, t.items);
            } else if (t.ui == .check) {
                gop.value_ptr.states = try dupeAll(da, &.{t.onValue()});
            } else if (t.ui == .choice) {
                const opts = try da.alloc(forms.Option, t.items.len);
                for (t.items, opts, 0..) |display, *o, i| o.* = .{
                    .export_value = try da.dupe(u8, if (i < t.save.len) t.save[i] else display),
                    .display = try da.dupe(u8, display),
                };
                gop.value_ptr.options = opts;
            }
        }
        var fld: forms.Field = .{ .name = try da.dupe(u8, inst.som), .states = gop.value_ptr.states, .options = gop.value_ptr.options };
        if (t.tooltip) |s| fld.alt_name = try da.dupe(u8, s);
        if (t.kind == .excl_group) {
            fld.kind = .radio;
            fld.flags = forms.ff_radio | forms.ff_no_toggle_to_off;
        } else switch (t.ui) {
            .check => fld.kind = .checkbox,
            .choice => {
                fld.kind = if (t.list_box) .list else .combo;
                if (t.multi_select) fld.flags |= forms.ff_multi_select;
                if (!t.list_box) fld.flags |= forms.ff_combo;
                if (t.editable) fld.flags |= forms.ff_edit;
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
        if (inst.node) |n| {
            if (n.loaded and n.data == null and t.holdsValue()) fld.values = try dupeAll(da, &.{n.value});
            if (n.items) |items| if (t.ui == .choice) {
                const opts = try da.alloc(forms.Option, items.display.items.len);
                for (items.display.items, opts, 0..) |display, *o, i| o.* = .{
                    .export_value = try da.dupe(u8, if (i < items.save.items.len) items.save.items[i] else display),
                    .display = try da.dupe(u8, display),
                };
                fld.options = opts;
            };
        }
        if (fld.values.len > 0) fld.value = fld.values[0];
        if (stateOf(inst, .access) != null) fld.flags |= forms.ff_read_only;
        if (t.default) |d| fld.default_value = try da.dupe(u8, d);
        try out.append(da, fld);
        if (f.meter.bytes +| listed.bytes > max_bytes) return error.TooComplex;
    }
    return out.toOwnedSlice(da);
}

/// A field of an XFA form, as the editor shows it.
pub const FormField = struct {
    /// Its SOM path, which `fill` takes.
    name: []const u8,
    /// text, numeric, date, password, checkbox, radio, combo, list,
    /// button, signature, image or barcode.
    kind: []const u8,
    /// Its caption, else its tooltip.
    label: []const u8 = "",
    value: []const u8 = "",
    values: []const []const u8 = &.{},
    /// Choice lists: save values and display texts.
    options: []const forms.Option = &.{},
    /// Check box: its on value. Exclusion group: the on value of each
    /// radio button, and their captions.
    states: []const []const u8 = &.{},
    captions: []const []const u8 = &.{},
    multiline: bool = false,
    multi_select: bool = false,
    max_len: ?u32 = null,
    /// Its access (or its subform's) is readOnly, protected or
    /// nonInteractive.
    read_only: bool = false,
    /// Not shown: its presence (or its subform's) is hidden, invisible or
    /// inactive.
    hidden: bool = false,
    /// visible, hidden, invisible or inactive, as the form shows it now.
    presence: []const u8 = "visible",
    /// The events it has scripts for (click, change, exit ...): what
    /// filling or clicking it runs.
    events: []const []const u8 = &.{},
    /// The SOM path of the subform (instance) it is in.
    parent: []const u8 = "",
    /// Its value is not listed (value and values are empty): the values
    /// listed came to max_info_values. Filling it still sets it.
    value_omitted: bool = false,
};

pub const FormInfo = struct {
    /// XFA-only: the AcroForm has no fields, and subform instances follow
    /// the data.
    dynamic: bool,
    /// The form has scripts: filling a field or clicking a button runs
    /// its events.
    scripts: bool,
    fields: []const FormField,
    /// Fields left out (past max_info_fields).
    more: usize = 0,
    /// Images the template names by href that cannot be read, as
    /// xfapages.missingImages lists them (set by the editor, which knows
    /// where they are looked for; empty here).
    missing_images: []const []const u8 = &.{},
    /// The template has images named by href or image fields: a copy for
    /// PDF.js's XFA layer has them put in (inlineImages).
    view_images: bool = false,
    /// The events of the form as a whole it has scripts for, of those a
    /// viewer runs around printing, signing and closing (FormEvent).
    form_events: []const []const u8 = &.{},
    /// Fragment files of the template (`usehref="lib.xdp#..."`) that
    /// could not be read, as written in usehref: what the form takes from
    /// them is left out.
    missing_fragments: []const []const u8 = &.{},
    /// How many fragment files the template took parts from (see
    /// inlineFragments).
    fragments_read: usize = 0,
};

/// Most fields formInfo lists.
pub const max_info_fields = 2000;
/// Most bytes of values formInfo lists, in all: a value bound to many
/// fields (match="global") is listed for each, so 2,000 fields showing
/// one 1 MB value would make a reply of GBs. Those of image fields
/// (base64 images, which the editor does not show as text) are listed
/// after all others, with what is left.
pub const max_info_values: usize = 16 << 20;

/// The fields and buttons of the XFA form with their values, events and
/// subform instances; null without XFA. Memory belongs to `a`.
pub fn formInfo(doc: *Document, a: Allocator) Error!?FormInfo {
    if (!try hasXfa(doc)) return null;
    const f = (try Form.load(doc, a)) orelse return null;
    // The form DOM, for the state the form was saved in.
    f.dom = f.template != null;
    try f.bind();
    var out: std.ArrayList(FormField) = .empty;
    var more: usize = 0;
    for (f.insts.items) |inst| {
        if (out.items.len >= max_info_fields) {
            more += 1;
            continue;
        }
        const t = inst.t;
        var fld: FormField = .{ .name = inst.som, .kind = "text" };
        if (std.mem.lastIndexOfScalar(u8, inst.som, '.')) |i| fld.parent = inst.som[0..i];
        fld.label = t.caption orelse t.tooltip orelse "";
        if (t.kind == .excl_group) {
            fld.kind = "radio";
            fld.states = t.items;
            fld.captions = t.save;
        } else switch (t.ui) {
            .check => {
                fld.kind = "checkbox";
                fld.states = t.items[0..@min(t.items.len, 1)];
                if (fld.states.len == 0) fld.states = &.{"1"};
            },
            .choice => {
                fld.kind = if (t.list_box) "list" else "combo";
                fld.multi_select = t.multi_select;
                const opts = try a.alloc(forms.Option, t.items.len);
                for (t.items, opts, 0..) |display, *o, i| o.* = .{ .export_value = if (i < t.save.len) t.save[i] else display, .display = display };
                fld.options = opts;
            },
            .text => fld.multiline = t.multi_line,
            .numeric, .date, .password, .signature, .button, .image, .barcode => fld.kind = @tagName(t.ui),
        }
        fld.max_len = t.max_chars;
        if (t.holdsValue()) {
            fld.values = try f.current(inst);
            if (inst.node) |n| if (n.loaded and n.data == null) {
                fld.values = try a.dupe([]const u8, &.{n.value});
            };
            if (fld.values.len > 0) fld.value = fld.values[0];
        }
        if (inst.node) |n| {
            if (n.items) |items| {
                const opts = try a.alloc(forms.Option, items.display.items.len);
                for (items.display.items, opts, 0..) |display, *o, i| o.* = .{ .export_value = if (i < items.save.items.len) items.save.items[i] else display, .display = display };
                if (t.ui == .choice) fld.options = opts;
            }
            if (n.props.get("caption.value.text.value")) |c| fld.label = c;
        }
        if (stateOf(inst, .presence)) |v| {
            fld.presence = v;
            fld.hidden = true;
        }
        fld.read_only = stateOf(inst, .access) != null;
        fld.events = try xfascript.eventNames(a, t);
        try out.append(a, fld);
    }
    // The values listed, within max_info_values: those of image fields last.
    var left = max_info_values;
    for ([_]bool{ false, true }) |images| for (out.items) |*fld| {
        if (std.mem.eql(u8, fld.kind, "image") != images) continue;
        var size: usize = 0;
        for (fld.values) |v| size +|= v.len;
        if (fld.values.len == 0) size = fld.value.len;
        if (size <= left) {
            left -= size;
        } else {
            fld.value = "";
            fld.values = &.{};
            fld.value_omitted = true;
        }
    };
    return .{
        .dynamic = f.dynamic,
        .scripts = if (f.template) |t| xfascript.hasScripts(t) else false,
        .fields = out.items,
        .more = more,
        .form_events = if (f.template) |t| try xfascript.formEventNames(a, t) else &.{},
        .missing_fragments = f.missing_fragments,
        .fragments_read = f.fragments_read,
        .view_images = if (f.template) |t| (if (t.el) |el| viewImages(el.parent orelse el) else false) else false,
    };
}

// Drawing

/// A node of the XFA form as merged with its data, for drawing it.
pub const ViewNode = struct {
    /// Its template element: subform, subformSet, area, pageSet,
    /// pageArea, exclGroup or field (a radio button under its exclGroup).
    /// Draws and other content are read from it.
    el: *const xml.Node,
    kind: Kind,
    som: []const u8,
    /// The instances of its containers and fields, in template order;
    /// an exclusion group's radio buttons.
    children: []const *ViewNode = &.{},
    /// A field's value ("" when empty): a check box's or radio button's
    /// on value when on; the lines of a multi-select list joined by "\n".
    value: []const u8 = "",
    /// The value as shown: formatted with the display picture, or the
    /// text of the chosen list item.
    display: []const u8 = "",
    /// presence and access when the scripts (or the saved form state)
    /// changed them, else null (the template's).
    presence: ?[]const u8 = null,
    access: ?[]const u8 = null,
    /// Presentation properties scripts set, as (path, value): the path
    /// names template elements and attributes from the node, as in
    /// "caption.value.text.value" (the caption text),
    /// "border.fill.color.value", "font.typeface", "para.hAlign" or "w".
    /// They take the place of what the template has there.
    props: []const [2][]const u8 = &.{},
    /// A choice list's items (display texts) when scripts changed them.
    items: ?[]const []const u8 = null,
    /// A field whose value is rich text (exData text/html), unchanged by
    /// scripts: the element holding its XHTML (in the data, or the
    /// template's default).
    rich: ?*const xml.Node = null,
    /// An image field's data element, when it is bound to one: its image
    /// is the element's content, or what its href names.
    image_data: ?*const xml.Node = null,
};

pub const View = struct {
    /// The template element.
    template: *const xml.Node,
    root: *ViewNode,
    notes: []const Note = &.{},
    /// The form: its allocator counts what the layout takes too.
    form: ?*const Form = null,

    /// `a` (where the view is), counted against the form's max_bytes.
    pub fn allocator(v: View, a: Allocator) Allocator {
        return if (v.form) |f| f.a else a;
    }

    /// Whether the form and its layout have taken more than max_bytes.
    pub fn tooLarge(v: View) bool {
        return if (v.form) |f| f.tooLarge() else false;
    }
};

pub const ViewOptions = struct {
    /// Run the scripts that run when the form opens (initialize,
    /// calculations, ready, docReady) first.
    scripts: bool = true,
    now: i64 = 0,
    /// Where each script run gets memory that it gives back after it;
    /// without one, from `a` (where it stays until `a` goes).
    gpa: ?Allocator = null,
};

/// The XFA form merged with its data, as a viewer shows it when it opens;
/// null without an XFA template. Memory belongs to `a` (an arena).
pub fn formView(doc: *Document, a: Allocator, opts: ViewOptions) Error!?View {
    if (!try hasXfa(doc)) return null;
    const f = (try Form.load(doc, a)) orelse return null;
    const t = f.template orelse return null;
    const template_el = (t.el orelse return null).parent orelse return null;
    f.dom = true;
    try f.bind();
    const root = f.root_node orelse return null;
    var notes: []const Note = &.{};
    if (opts.scripts and xfascript.hasScripts(t)) {
        // Each script run's memory, given back after it, from `gpa`.
        const r = xfascript.run(f, opts.gpa orelse a, f.a, root, .{ .now = opts.now, .open_only = true }) catch |e| return switch (e) {
            error.OutOfMemory => if (f.tooLarge()) error.TooComplex else error.OutOfMemory,
            else => error.TooComplex,
        };
        notes = r.notes;
    }
    // The view counts against the form's memory too.
    return .{ .template = template_el, .root = try viewNode(f, f.a, root, 0), .notes = notes, .form = f };
}

/// Longest value formatted for display (with its picture, or as a list
/// item's text): as much as a field shows (xfatext.max_text). A longer
/// one is shown as it is, not copied.
const max_display = 1 << 16;

fn viewNode(f: *Form, a: Allocator, n: *xfascript.FNode, depth: usize) Error!*ViewNode {
    if (f.tooLarge()) return error.TooComplex;
    const v = try a.create(ViewNode);
    v.* = .{ .el = n.t.el.?, .kind = n.t.kind, .som = n.som, .presence = n.presence, .access = n.access };
    if (n.props.count() > 0) {
        const list = try a.alloc([2][]const u8, n.props.count());
        for (n.props.keys(), n.props.values(), list) |k, val, *o| o.* = .{ k, val };
        v.props = list;
    }
    if (n.items) |items| v.items = items.display.items;
    if (n.t.holdsValue() or (n.parent != null and n.parent.?.t.kind == .excl_group)) {
        v.value = try viewValue(f, a, n);
        v.display = if (v.value.len > max_display) v.value else try xfascript.displayText(a, n.t, v.value);
        if (!n.loaded or std.mem.eql(u8, n.value, n.original)) v.rich = richValue(n);
    }
    if (n.t.ui == .image) if (n.inst) |inst| if (inst.data) |d| if (d.el) |el| {
        v.image_data = el;
    };
    if (depth < max_depth) {
        var kids: std.ArrayList(*ViewNode) = .empty;
        for (n.children.items) |c| if (!c.detached and c.t.el != null) try kids.append(a, try viewNode(f, a, c, depth + 1));
        v.children = kids.items;
    }
    return v;
}

/// The XHTML of a rich text field's value: its data element when that
/// holds elements, else the template's exData.
fn richValue(n: *const xfascript.FNode) ?*const xml.Node {
    const tel = n.t.el orelse return null;
    const value = tel.child("value") orelse return null;
    const ex = value.firstElement() orelse return null;
    if (!ex.is(null, "exData")) return null;
    const ct = ex.attr("contentType") orelse "";
    if (std.ascii.findIgnoreCase(ct, "html") == null) return null;
    if (n.inst) |inst| if (inst.data) |d| if (d.el) |el| {
        if (el.hasElementChildren()) return el;
        for (el.children.items) |c| if ((c.kind == .text or c.kind == .cdata) and std.mem.trim(u8, c.text, " \t\r\n").len > 0) return null;
    };
    return if (ex.hasElementChildren()) ex else null;
}

fn viewValue(f: *Form, a: Allocator, n: *xfascript.FNode) Error![]const u8 {
    if (n.parent) |p| if (p.t.kind == .excl_group) {
        const on = if (n.t.items.len > 0) n.t.items[0] else "";
        const gv = try viewValue(f, a, p);
        return if (on.len > 0 and std.mem.eql(u8, gv, on)) on else "";
    };
    if (n.loaded) return n.value;
    const inst = n.inst orelse return "";
    // One value (the usual case) as it is: a data value bound to many
    // fields (match="global") is not copied for each.
    const vals = try f.current(inst);
    if (vals.len == 1) return vals[0];
    return std.mem.join(a, "\n", vals);
}

/// The presence of a field when not visible, or its access when not
/// open, from it or a container it is in (as scripts and the saved form
/// state left them, else as the template has them).
fn stateOf(inst: *const Inst, which: enum { presence, access }) ?[]const u8 {
    const normal = if (which == .presence) "visible" else "open";
    if (inst.node) |node| {
        var up: ?*const xfascript.FNode = node;
        while (up) |m| : (up = m.parent) {
            const own = if (which == .presence) m.presence else m.access;
            const tv = if (m.t.props) |p| (if (which == .presence) p.presence else p.access) else null;
            if (own orelse tv) |v| if (!std.mem.eql(u8, v, normal)) return v;
        }
        return null;
    }
    const p = inst.t.props orelse return null;
    const v = (if (which == .presence) p.presence else p.access) orelse return null;
    return if (std.mem.eql(u8, v, normal)) null else v;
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
    xml.writeNode(a, w, el) catch return error.OutOfMemory;
    if (with_decl) w.writeByte('\n') catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

pub const ImportResult = struct {
    /// AcroForm fields set from the new data (hybrid forms).
    synced: usize = 0,
    /// Fields the form's scripts changed, and what they reported.
    calculated: usize = 0,
    notes: []const Note = &.{},
    requests: []const Request = &.{},
};

/// Replace the form data with an XML document: a datasets packet, an XDP
/// document holding one, an `xfa:data` element, or a bare data record
/// (what Acrobat exports). The form's scripts then run on the new data
/// (unless `opts.scripts` is false), and the AcroForm fields of a hybrid
/// form are set to the values their XFA fields show.
pub fn importXml(doc: *Document, gpa: Allocator, bytes: []const u8, opts: ScriptOptions) Error!ImportResult {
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
    var res: ImportResult = .{};
    if (opts.scripts and f.template != null and xfascript.hasScripts(f.template.?)) {
        // Merge the new data, then run the scripts over it.
        if (try Form.load(doc, a)) |g| {
            g.dom = true;
            try g.bind();
            if (g.root_node) |top| {
                const run = try runScripts(g, gpa, a, top, opts);
                res.notes = run.notes;
                res.calculated = run.changed.len;
                res.requests = run.requests;
                const h = run.form orelse g;
                try h.save();
                if (run.state_changed) try h.saveState();
            }
        }
    }
    res.synced = try syncAcroForm(doc, gpa, null);
    return res;
}

/// Set the AcroForm fields of a hybrid form to the values in the XFA
/// data (fields whose data node exists; with `only`, just those named).
/// Returns how many were set.
fn syncAcroForm(doc: *Document, gpa: Allocator, only: ?[]const []const u8) Error!usize {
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
    var wanted: std.StringHashMapUnmanaged(void) = .empty;
    if (only) |names| for (names) |n| try wanted.put(a, n, {});
    var values: std.ArrayList(FieldValue) = .empty;
    for (acro) |fld| {
        if (only != null and !wanted.contains(fld.name)) continue;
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
    const report = forms.setValues(doc, gpa, values.items, .{ .update_xfa = false, .scripts = false }) catch |err| return switch (err) {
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
    const res = try fill(doc, gpa, &vals, .{});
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
    }, .{});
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
    _ = try fill(doc, gpa, &.{.{ .value = .{ .name = "form1[0].P1[0].Name[0]", .value = "New" } }}, .{});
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
    }, .{});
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
    _ = try importXml(doc, gpa, "<?xml version=\"1.0\"?>\n<form1><P1><Name>Imported</Name><Agree>1</Agree></P1></form1>", .{});
    const fields = try listFields(doc, gpa);
    try testing.expectEqualStrings("Imported", fields[1].value.?);
    const ds = try datasetsOf(doc, gpa);
    defer gpa.free(ds);
    try testing.expectEqualStrings("<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data><form1><P1><Name>Imported</Name><Agree>1</Agree></P1></form1></xfa:data></xfa:datasets>\n", ds);
    try testing.expectError(error.InvalidXfa, importXml(doc, gpa, "<a>", .{}));
}

test "dataRef paths" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try a.create(DNode);
    data.* = .{ .name = "data", .is_data = true };
    var f: Form = .{ .a = a, .meter = try Meter.of(a), .doc = undefined, .src = undefined, .data = data };
    const rec = (try f.virtualChild(data, "form1")).?;
    f.record = rec;
    const scope = (try f.virtualChild(rec, "P1")).?;
    const x = (try f.resolveRef("$.a[2].b", scope, 0, false)).?;
    try testing.expectEqualStrings("b", x.name);
    try testing.expectEqual(@as(usize, 3), scope.children.items.len);
    try testing.expect((try f.resolveRef("$record.P1.a[2].b", scope, 0, false)).? == x);
    try testing.expect((try f.resolveRef("$data.form1.P1", scope, 0, false)).? == scope);
    try testing.expect((try f.resolveRef("$..b", rec, 0, false)).? == x);
    try testing.expect((try f.resolveRef("a[*]", scope, 1, false)).? == scope.children.items[1]);
    try testing.expectEqual(@as(?*DNode, null), try f.resolveRef("!data.x", scope, 0, false));
    try testing.expectEqual(@as(?*DNode, null), try f.resolveRef("$.a[x]", scope, 0, false));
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
    const res = try importXml(saved, gpa, "<form1><Page1><Name>Imported</Name><Agree>0</Agree><Color>red</Color></Page1></form1>", .{});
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

test "hostile forms fail cleanly" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // A template and data nesting 200,000 levels deep.
    const n = 200_000;
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, preamble ++ "<template xmlns=\"http://www.xfa.org/schema/xfa-template/3.3/\">");
    for (0..n) |_| try s.appendSlice(a, "<subform name=\"a\">");
    try s.appendSlice(a, "<field name=\"f\"/>");
    for (0..n) |_| try s.appendSlice(a, "</subform>");
    try s.appendSlice(a, "</template><xfa:datasets xmlns:xfa=\"" ++ ns_datasets ++ "\"><xfa:data>");
    for (0..n) |_| try s.appendSlice(a, "<a>");
    try s.appendSlice(a, "<f>x</f>");
    for (0..n) |_| try s.appendSlice(a, "</a>");
    try s.appendSlice(a, "</xfa:data></xfa:datasets>" ++ postamble);
    {
        const doc = try testDoc(gpa, &.{.{ "", s.items }});
        defer doc.deinit();
        try testing.expectError(error.TooComplex, listFields(doc, gpa));
        try testing.expectError(error.TooComplex, exportXml(doc, gpa, false));
        try testing.expectError(error.TooComplex, importXml(doc, gpa, "<form1/>", .{}));
        const report = try forms.setValues(doc, gpa, &.{.{ .name = "a.a.f", .value = "y" }}, .{});
        try testing.expectEqual(@as(?anyerror, error.TooComplex), report.xfa_error);
        try testing.expectEqual(@as(usize, 1), report.unknown.len);
    }

    // Past the nesting limit, a template packet is an error (rather than
    // ignored as a damaged one is), and so is data to import.
    var deep_t: std.ArrayList(u8) = .empty;
    var deep_d: std.ArrayList(u8) = .empty;
    try deep_t.appendSlice(a, "<template>");
    try deep_d.appendSlice(a, "<form1>");
    for (0..xml.max_depth) |_| {
        try deep_t.appendSlice(a, "<subform name=\"a\">");
        try deep_d.appendSlice(a, "<a>");
    }
    for (0..xml.max_depth) |_| {
        try deep_t.appendSlice(a, "</subform>");
        try deep_d.appendSlice(a, "</a>");
    }
    try deep_t.appendSlice(a, "</template>");
    try deep_d.appendSlice(a, "</form1>");
    {
        const doc = try testDoc(gpa, &.{ .{ "preamble", preamble }, .{ "template", deep_t.items }, .{ "postamble", postamble } });
        defer doc.deinit();
        try testing.expectError(error.TooComplex, listFields(doc, gpa));
    }
    const doc = try testDoc(gpa, &.{ .{ "preamble", preamble }, .{ "template", test_template }, .{ "postamble", postamble } });
    defer doc.deinit();
    try testing.expectError(error.TooComplex, importXml(doc, gpa, deep_d.items, .{}));

    // Names and references that would create endless data are ignored.
    var long_ref: std.ArrayList(u8) = .empty;
    try long_ref.appendSlice(a, "<template><subform name=\"form1\"><field name=\"f\"><bind match=\"dataRef\" ref=\"$");
    for (0..1000) |_| try long_ref.appendSlice(a, ".a");
    try long_ref.appendSlice(a, "\"/></field><field name=\"g\"><bind match=\"dataRef\" ref=\"$.a[99999999]\"/></field></subform></template>");
    {
        const d = try testDoc(gpa, &.{ .{ "preamble", preamble }, .{ "template", long_ref.items }, .{ "postamble", postamble } });
        defer d.deinit();
        const res = try fill(d, gpa, &.{
            .{ .value = .{ .name = "form1.f", .value = "x" } },
            .{ .value = .{ .name = "form1.g", .value = "x" } },
            .{ .value = .{ .name = "form1[0].X[99999999]", .value = "x" }, .acroform = true },
        }, .{});
        try testing.expectEqual(@as(usize, 2), res.xfa_only);
        try testing.expectEqual(@as(usize, 0), res.written);
    }

    // Instances that multiply (1000 x 1000 x 1000) hit the work limit.
    const multiply = preamble ++ "<template><subform name=\"form1\">" ++
        "<subform name=\"a\"><occur initial=\"1000\" max=\"-1\"/><subform name=\"b\"><occur initial=\"1000\" max=\"-1\"/>" ++
        "<subform name=\"c\"><occur initial=\"1000\" max=\"-1\"/><field name=\"f\"/></subform></subform></subform>" ++
        "</subform></template>" ++ postamble;
    {
        const d = try testDoc(gpa, &.{.{ "", multiply }});
        defer d.deinit();
        try testing.expectError(error.TooComplex, listFields(d, gpa));
    }
}

test "instances that neither the data nor the template holds are limited" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const row = "<subform name=\"Item\"><occur min=\"{d}\" max=\"-1\"/><field name=\"Qty\"/><field name=\"Price\"/>" ++
        "<field name=\"Amount\"><calculate><script contentType=\"application/x-javascript\">Qty.rawValue * Price.rawValue</script></calculate></field>" ++
        "<field name=\"Note\"/></subform>";
    // occur min="36000" alone would make 36,000 rows (most of a GB once
    // laid out): refused, as the other merge limits refuse a form.
    for ([_]usize{ 36_000, 1_000_000_000 }) |min| {
        const t = try std.fmt.allocPrint(a, preamble ++ "<template><subform name=\"form1\"><subform name=\"Items\">" ++ row ++ "</subform></subform></template>" ++ postamble, .{min});
        const d = try testDoc(gpa, &.{.{ "", t }});
        defer d.deinit();
        try testing.expectError(error.TooComplex, listFields(d, gpa));
        try testing.expectError(error.TooComplex, fill(d, gpa, &.{}, .{}));
    }
    // A few thousand are made, and as many from the data are not counted.
    {
        const t = try std.fmt.allocPrint(a, preamble ++ "<template><subform name=\"form1\"><subform name=\"Items\">" ++ row ++ "</subform></subform></template>" ++ postamble, .{2000});
        const d = try testDoc(gpa, &.{.{ "", t }});
        defer d.deinit();
        try testing.expectEqual(@as(usize, 8000), (try listFields(d, gpa)).len);
    }
    {
        var data: std.ArrayList(u8) = .empty;
        try data.appendSlice(a, "<xfa:datasets xmlns:xfa=\"" ++ ns_datasets ++ "\"><xfa:data><form1><Items>");
        for (0..20_000) |_| try data.appendSlice(a, "<Item><Qty>1</Qty></Item>");
        try data.appendSlice(a, "</Items></form1></xfa:data></xfa:datasets>");
        const t = try std.fmt.allocPrint(a, "<template><subform name=\"form1\"><subform name=\"Items\">" ++ row ++ "</subform></subform></template>", .{1});
        const d = try testDoc(gpa, &.{ .{ "preamble", preamble }, .{ "template", t }, .{ "datasets", data.items }, .{ "postamble", postamble } });
        defer d.deinit();
        try testing.expectEqual(@as(usize, 80_000), (try listFields(d, gpa)).len);
    }
}

test "forms that would take too much memory are refused" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // A row of 60 fields and a data packet of rows: each row is the
    // data's, so only the memory limit stops them.
    var t: std.ArrayList(u8) = .empty;
    try t.appendSlice(a, "<template><subform name=\"form1\"><subform name=\"R\"><occur min=\"0\" max=\"-1\"/>");
    for (0..60) |i| try t.print(a, "<field name=\"f{d}\"><calculate><script contentType=\"application/x-javascript\">{d}</script></calculate></field>", .{ i, i });
    try t.appendSlice(a, "</subform></subform></template>");
    for ([_]usize{ 300, 4000 }) |rows| {
        var d: std.ArrayList(u8) = .empty;
        try d.appendSlice(a, "<xfa:datasets xmlns:xfa=\"" ++ ns_datasets ++ "\"><xfa:data><form1>");
        for (0..rows) |_| try d.appendSlice(a, "<R/>");
        try d.appendSlice(a, "</form1></xfa:data></xfa:datasets>");
        const doc = try testDoc(gpa, &.{ .{ "preamble", preamble }, .{ "template", t.items }, .{ "datasets", d.items }, .{ "postamble", postamble } });
        defer doc.deinit();
        if (rows == 300) {
            try testing.expectEqual(@as(usize, 300 * 60), (try listFields(doc, gpa)).len);
            _ = try fill(doc, gpa, &.{}, .{});
            continue;
        }
        try testing.expectError(error.TooComplex, listFields(doc, gpa));
        try testing.expectError(error.TooComplex, fill(doc, gpa, &.{}, .{}));
        var va: std.heap.ArenaAllocator = .init(gpa);
        defer va.deinit();
        try testing.expectError(error.TooComplex, formView(doc, va.allocator(), .{ .gpa = gpa }));
    }
}

test "a value many fields show is not copied for each (formView)" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // 300 fields bound (match="global") to one value of 1 MB: copied for
    // each they would take 300 MB.
    var t: std.ArrayList(u8) = .empty;
    try t.appendSlice(a, "<template><subform name=\"form1\">");
    for (0..300) |_| try t.appendSlice(a, "<field name=\"V\"><ui><textEdit/></ui><bind match=\"global\"/></field>");
    try t.appendSlice(a, "</subform></template>");
    var d: std.ArrayList(u8) = .empty;
    try d.appendSlice(a, "<xfa:datasets xmlns:xfa=\"" ++ ns_datasets ++ "\"><xfa:data><form1><V>");
    try d.appendNTimes(a, 'A', 1 << 20);
    try d.appendSlice(a, "</V></form1></xfa:data></xfa:datasets>");
    const doc = try testDoc(gpa, &.{ .{ "preamble", preamble }, .{ "template", t.items }, .{ "datasets", d.items }, .{ "postamble", postamble } });
    defer doc.deinit();
    var va: std.heap.ArenaAllocator = .init(gpa);
    defer va.deinit();
    const view = (try formView(doc, va.allocator(), .{ .gpa = gpa })).?;
    const fields = view.root.children;
    try testing.expectEqual(@as(usize, 300), fields.len);
    for (fields) |v| {
        try testing.expectEqual(@as(usize, 1 << 20), v.value.len);
        try testing.expectEqual(fields[0].value.ptr, v.value.ptr);
        try testing.expectEqual(v.value.ptr, v.display.ptr);
    }
    // The view counts against the form's memory.
    try testing.expect(view.form.?.meter.bytes < 64 << 20);
    // The form's info lists values up to max_info_values in all.
    const info = (try formInfo(doc, a)).?;
    try testing.expectEqual(@as(usize, 300), info.fields.len);
    var listed: usize = 0;
    for (info.fields) |fld| {
        if (fld.value_omitted) {
            try testing.expectEqual(@as(usize, 0), fld.value.len + fld.values.len);
        } else {
            try testing.expectEqual(@as(usize, 1 << 20), fld.value.len);
            listed += 1;
        }
    }
    try testing.expectEqual(max_info_values >> 20, listed);
}

test "inlineFragments: prototypes copied past their bytes are refused" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // 20,000 copies of 8 KB of text: 160 MB written out.
    var t: std.ArrayList(u8) = .empty;
    try t.appendSlice(a, "<template><subform name=\"form1\"><proto><draw id=\"T\" w=\"7in\" h=\"0.2in\"><value><text>");
    try t.appendNTimes(a, 'x', 8192);
    try t.appendSlice(a, "</text></value></draw></proto><field name=\"F\" usehref=\"missing.xdp#X\"/>");
    for (0..20_000) |_| try t.appendSlice(a, "<draw use=\"#T\"/>");
    try t.appendSlice(a, "</subform></template>");
    const doc = try testDoc(gpa, &.{ .{ "preamble", preamble }, .{ "template", t.items }, .{ "postamble", postamble } });
    defer doc.deinit();
    try testing.expectError(error.TooComplex, inlineFragments(doc, gpa));
    try testing.expectError(error.TooComplex, listFields(doc, gpa));
}

test "the meter counts what an arena hands out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const m = try Meter.of(arena.allocator());
    const a = m.allocator();
    // Forms loaded from a meter's allocator share it.
    try testing.expectEqual(m, try Meter.of(a));
    const x = try a.alloc(u8, 100);
    try testing.expectEqual(@as(usize, 100), m.bytes);
    a.free(x);
    try testing.expectEqual(@as(usize, 100), m.bytes);
    var list: std.ArrayList(u32) = .empty;
    for (0..1000) |i| try list.append(a, @intCast(i));
    try testing.expect(m.bytes >= 100 + 4000);
}

test "wide forms bind in linear time" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // n fields with their own names, n sharing one, a [*] bind over n
    // records and a radio group of n buttons.
    const n = 20_000;
    var t: std.ArrayList(u8) = .empty;
    try t.appendSlice(a, "<template><subform name=\"form1\">");
    for (0..n) |i| try t.print(a, "<field name=\"f{d}\"/>", .{i});
    for (0..n) |_| try t.appendSlice(a, "<field name=\"s\"/>");
    try t.print(a, "<subform name=\"Row\"><occur min=\"0\" max=\"-1\" initial=\"{d}\"/>" ++
        "<bind match=\"dataRef\" ref=\"$record.Rows.Row[*]\"/><field name=\"v\"/></subform><exclGroup name=\"g\">", .{n});
    for (0..n) |i| try t.print(a, "<field><ui><checkButton/></ui><items><text>{d}</text></items></field>", .{i});
    try t.appendSlice(a, "</exclGroup></subform></template>");
    var d: std.ArrayList(u8) = .empty;
    try d.appendSlice(a, "<xfa:datasets xmlns:xfa=\"" ++ ns_datasets ++ "\"><xfa:data><form1>");
    for (0..n) |_| try d.appendSlice(a, "<s>x</s>");
    try d.appendSlice(a, "<Rows>");
    for (0..n) |i| try d.print(a, "<Row><v>{d}</v></Row>", .{i});
    try d.appendSlice(a, "</Rows></form1></xfa:data></xfa:datasets>");
    const doc = try testDoc(gpa, &.{ .{ "preamble", preamble }, .{ "template", t.items }, .{ "datasets", d.items }, .{ "postamble", postamble } });
    defer doc.deinit();

    const listed = try listFields(doc, gpa);
    try testing.expectEqual(3 * n + 1, listed.len);
    // The fields named alike took the data in order.
    try testing.expectEqualStrings("form1[0].s[19999]", listed[2 * n - 1].name);
    try testing.expectEqualStrings("x", listed[2 * n - 1].value.?);
    // Each Row instance bound its own record.
    try testing.expectEqualStrings("form1[0].Row[19999].v[0]", listed[3 * n - 1].name);
    try testing.expectEqualStrings("19999", listed[3 * n - 1].value.?);
    try testing.expectEqual(@as(usize, n), listed[3 * n].states.len);

    // Fill the fields without data, last first: their new elements still
    // come out in binding order.
    var entries: std.ArrayList(Entry) = .empty;
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        try entries.append(a, .{ .value = .{ .name = try std.fmt.allocPrint(a, "form1.f{d}", .{i}), .value = "v" } });
    }
    try entries.append(a, .{ .value = .{ .name = "form1.g", .value = "19999" } });
    const res = try fill(doc, gpa, entries.items, .{});
    try testing.expectEqual(@as(usize, n + 1), res.written);
    const ds = try exportXml(doc, gpa, false);
    defer gpa.free(ds);
    try testing.expect(std.mem.indexOf(u8, ds, "</Rows><f0>v</f0><f1>v</f1><f2>v</f2>") != null);
    try testing.expect(std.mem.endsWith(u8, ds, "<f19999>v</f19999><g>19999</g></form1></xfa:data></xfa:datasets>"));
}

test "formView: instances, values and the display picture" {
    const gpa = std.testing.allocator;
    const doc = try openFixture(gpa, "events.pdf");
    defer doc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const v = (try formView(doc, arena.allocator(), .{})).?;
    try std.testing.expect(v.template.is(null, "template"));
    try std.testing.expectEqualStrings("form1[0]", v.root.som);
    // form1: its page set, then Customer, Items, ...
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    for (v.root.children) |c| try names.print(gpa, "{s} ", .{c.el.attr("name") orelse "-"});
    try std.testing.expect(std.mem.indexOf(u8, names.items, "Customer Items") != null);
}

test "data values from attributes: data references and global fields, not normal binding" {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, &.{.{
        "",
        \\<xdp:xdp xmlns:xdp="http://ns.adobe.com/xdp/"><template xmlns="http://www.xfa.org/schema/xfa-template/3.3/">
        \\<subform name="form1"><subform name="Person">
        \\ <field name="Id"><bind match="dataRef" ref="$.id"/></field>
        \\ <field name="Kind"><bind match="global"/></field>
        \\ <field name="code"/>
        \\</subform></subform></template>
        \\<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/"><xfa:data><form1 Kind="staff"><Person id="42" code="c1"><Name>Ann</Name></Person></form1></xfa:data></xfa:datasets>
        \\</xdp:xdp>
    }});
    defer doc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const info = (try formInfo(doc, arena.allocator())).?;
    var got: std.ArrayList(u8) = .empty;
    for (info.fields) |fld| try got.print(arena.allocator(), "{s}={s};", .{ fld.name, fld.value });
    try testing.expectEqualStrings("form1[0].Person[0].Id[0]=42;form1[0].Person[0].Kind[0]=staff;form1[0].Person[0].code[0]=;", got.items);
    // Filling writes the attribute back.
    _ = try fill(doc, gpa, &.{.{ .value = .{ .name = "form1.Person.Id", .value = "7" } }}, .{});
    const out = try exportXml(doc, gpa, false);
    defer gpa.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "<Person id=\"7\" code=\"c1\">") != null);
}

test "prototypes shape the form: fields and their properties from proto elements" {
    const gpa = testing.allocator;
    const doc = try testDoc(gpa, &.{.{
        "",
        \\<xdp:xdp xmlns:xdp="http://ns.adobe.com/xdp/"><template xmlns="http://www.xfa.org/schema/xfa-template/3.3/">
        \\<subform name="form1">
        \\ <proto><subform id="row"><occur min="2" max="5"/><field name="A"><ui><choiceList/></ui><items><text>x</text><text>y</text></items></field></subform>
        \\  <field id="num"><ui><numericEdit/></ui><value><integer/></value><calculate><script>2 + 3</script></calculate></field></proto>
        \\ <subform name="Rows"><subform name="Row" use="#row"/></subform>
        \\ <field name="Five" usehref="#num"/>
        \\</subform></template></xdp:xdp>
    }});
    defer doc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try fill(doc, gpa, &.{}, .{});
    const info = (try formInfo(doc, arena.allocator())).?;
    var got: std.ArrayList(u8) = .empty;
    for (info.fields) |fld| try got.print(arena.allocator(), "{s}:{s}:{s}:{d};", .{ fld.name, fld.kind, fld.value, fld.options.len });
    try testing.expectEqualStrings("form1[0].Rows[0].Row[0].A[0]:combo::2;form1[0].Rows[0].Row[1].A[0]:combo::2;form1[0].Five[0]:numeric:5:0;", got.items);
}

test "open: the scripts a viewer runs on opening, saved once" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try openFixture(gpa, "state.pdf");
    defer doc.deinit();
    // Opened the first time: the initialize script fills Seen in.
    const first = try openForm(doc, gpa, .{});
    try testing.expect(first.modified);
    const doc2 = try roundTrip(doc, gpa);
    defer doc2.deinit();
    const info = (try formInfo(doc2, a)).?;
    var seen: []const u8 = "";
    for (info.fields) |fld| if (std.mem.eql(u8, fld.name, "form1[0].Seen[0]")) {
        seen = fld.value;
    };
    try testing.expectEqualStrings("visible, open, 2 choices, no note", seen);
    // Opened again: the same results, so nothing changes.
    const again = try openForm(doc2, gpa, .{});
    try testing.expect(!again.modified);
    // After a click that changes the form, opening shows the saved state.
    _ = try click(doc2, gpa, "form1.Change", .{});
    const doc3 = try roundTrip(doc2, gpa);
    defer doc3.deinit();
    const third = try openForm(doc3, gpa, .{});
    try testing.expect(third.modified);
    const info3 = (try formInfo(doc3, a)).?;
    for (info3.fields) |fld| if (std.mem.eql(u8, fld.name, "form1[0].Seen[0]")) {
        seen = fld.value;
    };
    try testing.expectEqualStrings("hidden, readOnly, 3 choices, kept in the form state", seen);
}

/// The fields of a form as `name=value;`, with the SOM paths shortened by
/// `cut` bytes.
fn fieldList(doc: *Document, a: Allocator, cut: usize) ![]const u8 {
    const info = (try formInfo(doc, a)).?;
    var got: std.ArrayList(u8) = .empty;
    for (info.fields) |fld| try got.print(a, "{s}={s};", .{ fld.name[@min(cut, fld.name.len)..], fld.value });
    return got.items;
}

/// `a` keeps the XDP's bytes (the document's stream uses them).
fn mergeDoc(gpa: Allocator, a: Allocator, mode: []const u8, body: []const u8, data: []const u8) !*Document {
    const xdp = try std.mem.concat(a, u8, &.{
        "<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\"><template xmlns=\"http://www.xfa.org/schema/xfa-template/3.3/\"><subform name=\"root\" mergeMode=\"",
        mode,
        "\">",
        body,
        "</subform></template><xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data>",
        data,
        "</xfa:data></xfa:datasets></xdp:xdp>",
    });
    return testDoc(gpa, &.{.{ "", xdp }});
}

test "merge modes: consumeData and matchTemplate (XFA 3.3 example 4.63)" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const sections =
        \\<subform name="section"><occur min="0" max="-1"/><bind match="dataRef" ref="$.section[*]"/><field name="item"/></subform>
        \\<subform name="section"><occur min="0" max="-1"/><bind match="dataRef" ref="$.section[*]"/><field name="item"/></subform>
    ;
    const data = "<root><section><item>item1</item></section><section><item>item2</item></section></root>";
    {
        // consumeData: the first subform takes both sections; the second
        // finds them bound already and has no instance.
        const doc = try mergeDoc(gpa, a, "consumeData", sections, data);
        defer doc.deinit();
        try testing.expectEqualStrings("section[0].item[0]=item1;section[1].item[0]=item2;", try fieldList(doc, a, "root[0].".len));
    }
    {
        // matchTemplate: each subform binds both.
        const doc = try mergeDoc(gpa, a, "matchTemplate", sections, data);
        defer doc.deinit();
        try testing.expectEqualStrings("section[0].item[0]=item1;section[1].item[0]=item2;section[2].item[0]=item1;section[3].item[0]=item2;", try fieldList(doc, a, "root[0].".len));
    }
    const shared =
        \\<subform><field name="Name"/></subform><subform><field name="Name"/></subform>
        \\<field name="Twice"/><field name="Twice"/>
        \\<subform name="Addr"><field name="City"/></subform><field name="City"/>
    ;
    const people = "<root><Name>Ann</Name><Twice>1</Twice><Twice>2</Twice><Addr/><City>Top</City></root>";
    {
        // consumeData: each data value binds once; Addr.City scope-matches
        // the City one level up.
        const doc = try mergeDoc(gpa, a, "consumeData", shared, people);
        defer doc.deinit();
        try testing.expectEqualStrings("#subform[0].Name[0]=Ann;#subform[1].Name[0]=;Twice[0]=1;Twice[1]=2;Addr[0].City[0]=Top;City[0]=;", try fieldList(doc, a, "root[0].".len));
    }
    {
        // matchTemplate: fields under different subforms share Name; under
        // one subform each Twice has its own; only direct matches.
        const doc = try mergeDoc(gpa, a, "matchTemplate", shared, people);
        defer doc.deinit();
        try testing.expectEqualStrings("#subform[0].Name[0]=Ann;#subform[1].Name[0]=Ann;Twice[0]=1;Twice[1]=2;Addr[0].City[0]=;City[0]=Top;", try fieldList(doc, a, "root[0].".len));
        // A value written through one updates both.
        _ = try fill(doc, gpa, &.{.{ .value = .{ .name = "root.#subform[1].Name", .value = "Bea" } }}, .{});
        try testing.expectEqualStrings("#subform[0].Name[0]=Bea;#subform[1].Name[0]=Bea;Twice[0]=1;Twice[1]=2;Addr[0].City[0]=;City[0]=Top;", try fieldList(doc, a, "root[0].".len));
        const out = try exportXml(doc, gpa, false);
        defer gpa.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "<root><Name>Bea</Name><Twice>1</Twice><Twice>2</Twice><Addr/><City>Top</City></root>") != null);
    }
}

test "data description: placing, namespace, order, required attributes, nulls" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try testDoc(gpa, &.{.{
        "",
        \\<xdp:xdp xmlns:xdp="http://ns.adobe.com/xdp/"><template xmlns="http://www.xfa.org/schema/xfa-template/3.3/">
        \\<subform name="order">
        \\ <field name="orderid"/>
        \\ <subform name="customer"><field name="lastname"/><field name="phone"/><field name="email"/></subform>
        \\ <field name="note"/><field name="memo"/><field name="extra"/><field name="old"/>
        \\</subform></template>
        \\<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
        \\<dd:dataDescription xmlns:dd="http://ns.adobe.com/data-description/" name="order">
        \\ <order>
        \\  <orderid/>
        \\  <phone/>
        \\  <customer dd:reqAttrs="custid"><lastname/><email xmlns="urn:mail"/></customer>
        \\  <note dd:nullType="xsi"/>
        \\  <memo dd:nullType="exclude"/>
        \\  <old/>
        \\ </order>
        \\</dd:dataDescription>
        \\<xfa:data><order xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><customer><lastname>Coyote</lastname></customer><old xsi:nil="true">kept</old></order></xfa:data>
        \\</xfa:datasets></xdp:xdp>
    }});
    defer doc.deinit();
    // xsi:nil="true" makes a value null, whatever the element holds.
    try testing.expectEqualStrings("orderid[0]=;customer[0].lastname[0]=Coyote;customer[0].phone[0]=;customer[0].email[0]=;note[0]=;memo[0]=;extra[0]=;old[0]=;", try fieldList(doc, a, "order[0].".len));
    _ = try fill(doc, gpa, &.{
        .{ .value = .{ .name = "order.orderid", .value = "A1" } },
        .{ .value = .{ .name = "order.customer.phone", .value = "555" } },
        .{ .value = .{ .name = "order.customer.email", .value = "w@e" } },
        .{ .value = .{ .name = "order.note", .value = "x" } },
        .{ .value = .{ .name = "order.memo", .value = "y" } },
        .{ .value = .{ .name = "order.extra", .value = "z" } },
        .{ .value = .{ .name = "order.old", .value = "new" } },
    }, .{});
    _ = try fill(doc, gpa, &.{
        .{ .value = .{ .name = "order.note", .value = "" } },
    }, .{});
    const out = try exportXml(doc, gpa, false);
    defer gpa.free(out);
    // phone goes where the description has it (the order, not the
    // customer); new elements take the description's order; custid is
    // required; email is in the description's namespace; note is null
    // as xsi:nil; old is no longer null; extra, undescribed, goes last.
    const want =
        \\<order xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><orderid>A1</orderid><phone>555</phone><customer custid=""><lastname>Coyote</lastname><email xmlns="urn:mail">w@e</email></customer><note xsi:nil="true"/><memo>y</memo><old>new</old><extra>z</extra></order>
    ;
    if (std.mem.indexOf(u8, out, want) == null) {
        std.debug.print("{s}\n", .{out});
        return error.TestUnexpectedResult;
    }
    // A null value the description excludes is not written.
    const doc2 = try testDoc(gpa, &.{.{
        "",
        \\<xdp:xdp xmlns:xdp="http://ns.adobe.com/xdp/"><template xmlns="http://www.xfa.org/schema/xfa-template/3.3/">
        \\<subform name="order"><field name="memo"/><field name="other"/></subform></template>
        \\<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
        \\<dd:dataDescription xmlns:dd="http://ns.adobe.com/data-description/" name="order" dd:nullType="exclude"><order><memo/><other/></order></dd:dataDescription>
        \\<xfa:data><order><other>o</other></order></xfa:data>
        \\</xfa:datasets></xdp:xdp>
    }});
    defer doc2.deinit();
    _ = try fill(doc2, gpa, &.{ .{ .value = .{ .name = "order.memo", .value = "" } }, .{ .value = .{ .name = "order.other", .value = "" } } }, .{});
    const out2 = try exportXml(doc2, gpa, false);
    defer gpa.free(out2);
    try testing.expect(std.mem.indexOf(u8, out2, "<order><other></other></order>") != null or std.mem.indexOf(u8, out2, "<order><other/></order>") != null);
}

test "hybrid form: widget actions run for the events the XFA field has no script for" {
    const gpa = testing.allocator;
    const doc = try openFixture(gpa, "hybrid-actions.pdf");
    defer doc.deinit();
    try testing.expect(fieldHasScript(doc, gpa, "form1[0].Page1[0].Name[0]", .enter));
    try testing.expect(fieldHasScript(doc, gpa, "form1.Page1.Name", .enter));
    try testing.expect(!fieldHasScript(doc, gpa, "form1[0].Page1[0].Name[0]", .exit));
    try testing.expect(!fieldHasScript(doc, gpa, "form1[0].Page1[0].Other[0]", .enter));
    try testing.expect(!fieldHasScript(doc, gpa, "nothing", .enter));
    // Filling runs the AcroForm's document scripts as well as the XFA's.
    const report = try forms.setValues(doc, gpa, &.{.{ .name = "form1[0].Page1[0].Other[0]", .value = "o" }}, .{});
    try testing.expectEqual(@as(usize, 1), report.filled);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const got = try fieldList(doc, arena.allocator(), "form1[0].Page1[0].".len);
    try testing.expectEqualStrings("Name[0]=;Other[0]=o;Log[0]=;Doc[0]=doc js;", got);
}

test "fragments fixture: the template's parts from fragment files (tests/fixtures/xfa)" {
    const gpa = testing.allocator;
    const doc = try openFixture(gpa, "fragments.pdf");
    defer doc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const names = struct {
        fn of(al: Allocator, fields: []const forms.Field) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (fields) |fld| try out.print(al, "{s}={s};", .{ fld.name, fld.value orelse "" });
            return out.items;
        }
    }.of;
    // Without fragment files: what the form says itself, and the files it
    // lacks.
    try testing.expectEqualStrings("form1[0].Name[0]=Ann;form1[0].Extra[0].Note[0]=;", try names(a, try listFields(doc, gpa)));
    const before = (try formInfo(doc, a)).?;
    try testing.expectEqual(@as(usize, 2), before.missing_fragments.len);
    try testing.expectEqualStrings("fragments/lib.xdp", before.missing_fragments[0]);
    try testing.expectEqualStrings("fragments/missing.xdp", before.missing_fragments[1]);

    const Dir = struct {
        fn read(_: *anyopaque, al: Allocator, file: xfaproto.File) xfaproto.ReadError![]const u8 {
            return xfaproto.readFile(testing.io, "tests/fixtures/xfa", file.path orelse return error.NotFound, al, file.limit);
        }
    };
    var ctx: u8 = 0;
    const fr: xfaproto.Fragments = .{ .ctx = &ctx, .readFn = Dir.read };
    doc.xfa_fragments = &fr;
    try testing.expectEqualStrings("form1[0].Name[0]=Ann;form1[0].Home[0].Street[0]=1 Main Street;form1[0].Home[0].City[0]=;" ++
        "form1[0].Home[0].Contact[0].Phone[0]=555-0100;form1[0].Home[0].Contact[0].Email[0]=;form1[0].Extra[0].Note[0]=;", try names(a, try listFields(doc, gpa)));
    const after = (try formInfo(doc, a)).?;
    try testing.expectEqual(@as(usize, 1), after.missing_fragments.len);
    try testing.expectEqualStrings("fragments/missing.xdp", after.missing_fragments[0]);
    try testing.expectEqualStrings("Phone", after.fields[3].label);
    try testing.expectEqual(@as(usize, 2), after.fragments_read);

    // For viewers that read only the PDF: the parts put in, no references
    // left; the copy needs no fragment files.
    try testing.expect(try inlineFragments(doc, gpa));
    const saved = try @import("writer.zig").saveToBytes(doc, gpa, .{});
    defer gpa.free(saved);
    const view = try Document.open(gpa, saved, .{});
    defer view.deinit();
    try testing.expectEqualStrings("form1[0].Name[0]=Ann;form1[0].Home[0].Street[0]=1 Main Street;form1[0].Home[0].City[0]=;" ++
        "form1[0].Home[0].Contact[0].Phone[0]=555-0100;form1[0].Home[0].Contact[0].Email[0]=;form1[0].Extra[0].Note[0]=;", try names(a, try listFields(view, gpa)));
    const xdp = try exportXml(view, gpa, true);
    defer gpa.free(xdp);
    try testing.expect(std.mem.indexOf(u8, xdp, "usehref") == null);
    try testing.expectEqual(@as(usize, 0), (try formInfo(view, a)).?.missing_fragments.len);
    // No fragment files to read: the references are taken out all the
    // same, and the form keeps what it says itself.
    doc.xfa_fragments = null;
    const lacking = try openFixture(gpa, "fragments.pdf");
    defer lacking.deinit();
    try testing.expect(try inlineFragments(lacking, gpa));
    const xdp2 = try exportXml(lacking, gpa, true);
    defer gpa.free(xdp2);
    try testing.expect(std.mem.indexOf(u8, xdp2, "usehref") == null);
    // The field whose prototype is missing gets a size for the viewer.
    try testing.expect(std.mem.indexOf(u8, xdp2, "<field name=\"Name\" w=\"50mm\" h=\"9mm\"><caption reserve=\"20mm\">") != null);
    try testing.expectEqualStrings("form1[0].Name[0]=Ann;form1[0].Extra[0].Note[0]=;", try names(a, try listFields(lacking, gpa)));
    // A form that names no fragment files is left as it was.
    const plain = try openFixture(gpa, "merge.pdf");
    defer plain.deinit();
    try testing.expect(!try inlineFragments(plain, gpa));
}
