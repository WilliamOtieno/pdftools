//! A small XML 1.0 parser and serializer, made for XFA packets.
//!
//! The tree keeps the source text of every node, so serializing a parsed
//! document reproduces it byte for byte: attribute order, quoting and
//! whitespace survive. Only changed nodes are written anew, and only their
//! own markup (a changed attribute regenerates its element's start tag
//! but keeps the other attributes as written).
//!
//! Supported: namespaces (every element's namespace URI is resolved while
//! parsing), the predefined entities, character references and general
//! entities declared in an internal DTD subset, CDATA sections, comments
//! and processing instructions. Input is UTF-8, with or without a BOM, or
//! UTF-16 with a BOM; output uses the encoding of the input.
//!
//! Lenient where XFA producers are: an unbound namespace prefix resolves
//! to "", an undeclared entity is kept as written, and a fragment with
//! several top-level elements (an XFA packet) is accepted.
//!
//! Elements may nest `max_depth` levels deep. Nothing here recurses over
//! the tree, so trees built in memory may go deeper.
//!
//! All memory comes from the allocator given to `parse`; use an arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Error = error{ InvalidXml, TooDeep, OutOfMemory };
pub const WriteError = Writer.Error || Allocator.Error;

/// Deepest element nesting `parse` accepts (error.TooDeep beyond it). Real
/// XFA packets nest a few dozen levels.
pub const max_depth = 256;

pub const Encoding = enum { utf8, utf8_bom, utf16le, utf16be };

pub const ns_xml = "http://www.w3.org/XML/1998/namespace";
pub const ns_xhtml = "http://www.w3.org/1999/xhtml";

pub const Attr = struct {
    /// Qualified name as written (`xfa:dataNode`).
    name: []const u8,
    /// Decoded value.
    value: []const u8,
    /// Source text including the whitespace before the name; null once
    /// the value changed.
    raw: ?[]const u8 = null,
};

pub const Node = struct {
    kind: Kind,
    parent: ?*Node = null,
    /// Element: qualified name. Processing instruction: target.
    name: []const u8 = "",
    /// Element: namespace URI ("" for none).
    ns: []const u8 = "",
    attrs: std.ArrayList(Attr) = .empty,
    children: std.ArrayList(*Node) = .empty,
    /// Text and CDATA: the decoded text.
    text: []const u8 = "",
    /// Source text (an element's start tag); null means generate it.
    raw: ?[]const u8 = null,
    /// An element's end tag as written; null when it had none (`<a/>`).
    raw_end: ?[]const u8 = null,
    /// The element was written as an empty-element tag (`<a/>`).
    empty_tag: bool = false,

    pub const Kind = enum { document, element, text, cdata, comment, pi, doctype };

    pub fn isElement(n: *const Node) bool {
        return n.kind == .element;
    }

    pub fn prefix(n: *const Node) []const u8 {
        const i = std.mem.indexOfScalar(u8, n.name, ':') orelse return "";
        return n.name[0..i];
    }

    pub fn localName(n: *const Node) []const u8 {
        return localPart(n.name);
    }

    /// Is this an element with local name `local` (and namespace `ns`,
    /// unless null)?
    pub fn is(n: *const Node, ns: ?[]const u8, local: []const u8) bool {
        if (n.kind != .element or !std.mem.eql(u8, n.localName(), local)) return false;
        return if (ns) |u| std.mem.eql(u8, n.ns, u) else true;
    }

    /// Attribute value by qualified name.
    pub fn attr(n: *const Node, name: []const u8) ?[]const u8 {
        for (n.attrs.items) |at| if (std.mem.eql(u8, at.name, name)) return at.value;
        return null;
    }

    /// Attribute value by local name, ignoring namespace declarations.
    pub fn attrLocal(n: *const Node, local: []const u8) ?[]const u8 {
        for (n.attrs.items) |at| {
            if (isNsDecl(at.name)) continue;
            if (std.mem.eql(u8, localPart(at.name), local)) return at.value;
        }
        return null;
    }

    /// Set an attribute; its element's start tag is regenerated.
    pub fn setAttr(n: *Node, a: Allocator, name: []const u8, value: []const u8) !void {
        n.raw = null;
        for (n.attrs.items) |*at| if (std.mem.eql(u8, at.name, name)) {
            at.value = value;
            at.raw = null;
            return;
        };
        try n.attrs.append(a, .{ .name = name, .value = value });
    }

    /// The namespace URI bound to `pfx` ("" for the default namespace) in
    /// scope at this element.
    pub fn lookupNamespace(n: *const Node, pfx: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, pfx, "xml")) return ns_xml;
        var cur: ?*const Node = n;
        while (cur) |c| : (cur = c.parent) {
            if (c.kind != .element) continue;
            for (c.attrs.items) |at| {
                if (pfx.len == 0) {
                    if (std.mem.eql(u8, at.name, "xmlns")) return at.value;
                } else if (std.mem.startsWith(u8, at.name, "xmlns:") and std.mem.eql(u8, at.name[6..], pfx)) return at.value;
            }
        }
        return null;
    }

    /// First element child with local name `local` (any namespace).
    pub fn child(n: *const Node, local: []const u8) ?*Node {
        for (n.children.items) |c| if (c.is(null, local)) return c;
        return null;
    }

    pub fn firstElement(n: *const Node) ?*Node {
        for (n.children.items) |c| if (c.kind == .element) return c;
        return null;
    }

    pub fn hasElementChildren(n: *const Node) bool {
        return n.firstElement() != null;
    }

    /// Concatenated text and CDATA of all descendants.
    pub fn textContent(n: *const Node, a: Allocator) ![]const u8 {
        if (n.kind == .text or n.kind == .cdata) return n.text;
        if (n.children.items.len == 1 and (n.children.items[0].kind == .text or n.children.items[0].kind == .cdata))
            return n.children.items[0].text;
        var out: std.ArrayList(u8) = .empty;
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(a);
        try stack.append(a, .{ .node = n });
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top.next == top.node.children.items.len) {
                _ = stack.pop();
                continue;
            }
            const c = top.node.children.items[top.next];
            top.next += 1;
            switch (c.kind) {
                .text, .cdata => try out.appendSlice(a, c.text),
                .element => try stack.append(a, .{ .node = c }),
                else => {},
            }
        }
        return out.toOwnedSlice(a);
    }

    /// Replace the children with one text node (none for "").
    pub fn setText(n: *Node, a: Allocator, text: []const u8) !void {
        n.children.clearRetainingCapacity();
        if (text.len > 0) try n.appendChild(a, try createText(a, text));
    }

    /// Append `c`, resolving its namespace in its new scope.
    pub fn appendChild(n: *Node, a: Allocator, c: *Node) !void {
        try n.insertChild(a, n.children.items.len, c);
    }

    pub fn insertChild(n: *Node, a: Allocator, index: usize, c: *Node) !void {
        c.parent = n;
        try n.children.insert(a, index, c);
        if (c.kind == .element) try resolveTree(a, c);
    }

    /// Append an element without element children whose namespace URI the
    /// caller knows. Unlike appendChild it does not look through the
    /// ancestors' declarations, which adds up when appending many.
    pub fn appendChildNs(n: *Node, a: Allocator, c: *Node, ns: []const u8) !void {
        c.parent = n;
        c.ns = ns;
        try n.children.append(a, c);
    }

    pub fn removeChild(n: *Node, c: *const Node) void {
        for (n.children.items, 0..) |x, i| if (x == c) {
            _ = n.children.orderedRemove(i);
            return;
        };
    }

    pub fn indexOf(n: *const Node, c: *const Node) ?usize {
        for (n.children.items, 0..) |x, i| if (x == c) return i;
        return null;
    }
};

fn localPart(name: []const u8) []const u8 {
    const i = std.mem.indexOfScalar(u8, name, ':') orelse return name;
    return name[i + 1 ..];
}

fn isNsDecl(name: []const u8) bool {
    return std.mem.eql(u8, name, "xmlns") or std.mem.startsWith(u8, name, "xmlns:");
}

/// A step of an iterative walk: a node and its next child.
const Frame = struct { node: *const Node, next: usize = 0, mark: usize = 0 };

/// Namespace declarations in scope during a walk: each prefix's URIs,
/// innermost last.
const Scope = struct {
    a: Allocator,
    map: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
    /// Prefixes in declaration order, to undo them.
    decls: std.ArrayList([]const u8) = .empty,

    fn declare(s: *Scope, pfx: []const u8, uri: []const u8) !void {
        const gop = try s.map.getOrPut(s.a, pfx);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(s.a, uri);
        try s.decls.append(s.a, pfx);
    }

    /// Declare an element's namespaces.
    fn enter(s: *Scope, el: *const Node) !void {
        for (el.attrs.items) |at| {
            if (std.mem.eql(u8, at.name, "xmlns")) {
                try s.declare("", at.value);
            } else if (std.mem.startsWith(u8, at.name, "xmlns:")) try s.declare(at.name[6..], at.value);
        }
    }

    fn mark(s: *const Scope) usize {
        return s.decls.items.len;
    }

    /// Drop the declarations made since `to`.
    fn undo(s: *Scope, to: usize) void {
        while (s.decls.items.len > to) _ = s.map.getPtr(s.decls.pop().?).?.pop();
    }

    /// The URI of `pfx`; "" when unbound.
    fn lookup(s: *const Scope, pfx: []const u8) []const u8 {
        if (std.mem.eql(u8, pfx, "xml")) return ns_xml;
        const uris = s.map.get(pfx) orelse return "";
        return if (uris.items.len > 0) uris.items[uris.items.len - 1] else "";
    }
};

/// Re-resolve the namespaces of an element (and its subtree) moved into a
/// new scope.
fn resolveTree(a: Allocator, n: *Node) !void {
    var scope: Scope = .{ .a = a };
    var path: std.ArrayList(*const Node) = .empty;
    var up = n.parent;
    while (up) |p| : (up = p.parent) if (p.kind == .element) try path.append(a, p);
    var i = path.items.len;
    while (i > 0) {
        i -= 1;
        try scope.enter(path.items[i]);
    }
    var stack: std.ArrayList(Frame) = .empty;
    try scope.enter(n);
    n.ns = scope.lookup(n.prefix());
    try stack.append(a, .{ .node = n, .mark = 0 });
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.next == top.node.children.items.len) {
            scope.undo(top.mark);
            _ = stack.pop();
            continue;
        }
        const c = top.node.children.items[top.next];
        top.next += 1;
        if (c.kind != .element) continue;
        const m = scope.mark();
        try scope.enter(c);
        c.ns = scope.lookup(c.prefix());
        try stack.append(a, .{ .node = c, .mark = m });
    }
}

pub fn createElement(a: Allocator, name: []const u8) !*Node {
    const n = try a.create(Node);
    n.* = .{ .kind = .element, .name = name };
    return n;
}

pub fn createText(a: Allocator, text: []const u8) !*Node {
    const n = try a.create(Node);
    n.* = .{ .kind = .text, .text = text };
    return n;
}

pub const Document = struct {
    /// The document node: prolog, element(s), epilog.
    node: *Node,
    encoding: Encoding,

    /// The first top-level element.
    pub fn root(d: *const Document) ?*Node {
        return d.node.firstElement();
    }

    /// Serialize as UTF-8 (with the BOM when the input had one). `a`
    /// holds the walk's stack.
    pub fn write(d: *const Document, a: Allocator, w: *Writer) WriteError!void {
        if (d.encoding == .utf8_bom) try w.writeAll("\xEF\xBB\xBF");
        try writeNode(a, w, d.node);
    }

    /// Serialize in the input's encoding.
    pub fn toBytes(d: *const Document, a: Allocator) ![]u8 {
        var aw: Writer.Allocating = .init(a);
        d.write(a, &aw.writer) catch return error.OutOfMemory;
        const utf8 = aw.written();
        return switch (d.encoding) {
            .utf8, .utf8_bom => try aw.toOwnedSlice(),
            .utf16le, .utf16be => try utf8ToUtf16(a, utf8, d.encoding == .utf16be),
        };
    }
};

/// Serialize a node and its subtree as UTF-8. `a` holds the walk's stack.
pub fn writeNode(a: Allocator, w: *Writer, n: *const Node) WriteError!void {
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(a);
    try writeStart(w, n);
    if (n.kind == .element or n.kind == .document) try stack.append(a, .{ .node = n });
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.next == top.node.children.items.len) {
            try writeEnd(w, top.node);
            _ = stack.pop();
            continue;
        }
        const c = top.node.children.items[top.next];
        top.next += 1;
        try writeStart(w, c);
        if (c.kind == .element) try stack.append(a, .{ .node = c });
    }
}

/// An element's end tag (when it needs one).
fn writeEnd(w: *Writer, n: *const Node) Writer.Error!void {
    if (n.kind != .element) return;
    const self_closed = if (n.raw != null) n.empty_tag else true;
    if (n.children.items.len > 0 or !self_closed) {
        if (n.raw_end) |e| try w.writeAll(e) else {
            try w.writeAll("</");
            try w.writeAll(n.name);
            try w.writeByte('>');
        }
    }
}

/// A node without its children: an element's start tag, or the whole of
/// any other node.
fn writeStart(w: *Writer, n: *const Node) Writer.Error!void {
    switch (n.kind) {
        .document => {},
        .element => {
            const has_children = n.children.items.len > 0;
            if (n.raw) |raw| {
                if (n.empty_tag and has_children) {
                    // `<a .../>` that gained children: drop the slash.
                    const slash = std.mem.lastIndexOfScalar(u8, raw, '/') orelse raw.len - 1;
                    try w.writeAll(raw[0..slash]);
                    try w.writeByte('>');
                } else try w.writeAll(raw);
            } else {
                try w.writeByte('<');
                try w.writeAll(n.name);
                for (n.attrs.items) |at| {
                    if (at.raw) |r| {
                        try w.writeAll(r);
                    } else {
                        try w.writeByte(' ');
                        try w.writeAll(at.name);
                        try w.writeAll("=\"");
                        try escape(w, at.value, true);
                        try w.writeByte('"');
                    }
                }
                try w.writeAll(if (has_children) ">" else "/>");
            }
        },
        .text => if (n.raw) |r| try w.writeAll(r) else try escape(w, n.text, false),
        .cdata => if (n.raw) |r| try w.writeAll(r) else {
            // "]]>" cannot appear inside a CDATA section: split it.
            try w.writeAll("<![CDATA[");
            var rest = n.text;
            while (std.mem.indexOf(u8, rest, "]]>")) |i| {
                try w.writeAll(rest[0 .. i + 2]);
                try w.writeAll("]]><![CDATA[");
                rest = rest[i + 2 ..];
            }
            try w.writeAll(rest);
            try w.writeAll("]]>");
        },
        .comment, .pi, .doctype => if (n.raw) |r| try w.writeAll(r),
    }
}

/// Escape text for element content or (with `in_attr`) a double-quoted
/// attribute value. Characters XML 1.0 does not allow are dropped.
pub fn escape(w: *Writer, text: []const u8, in_attr: bool) Writer.Error!void {
    for (text) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '\r' => try w.writeAll("&#13;"),
        '"' => if (in_attr) try w.writeAll("&quot;") else try w.writeByte(c),
        '\n' => if (in_attr) try w.writeAll("&#10;") else try w.writeByte(c),
        '\t' => if (in_attr) try w.writeAll("&#9;") else try w.writeByte(c),
        else => if (c >= 0x20) try w.writeByte(c),
    };
}

// Parsing

/// Parse a document (or a packet fragment). UTF-16 input needs a BOM.
pub fn parse(a: Allocator, bytes: []const u8) Error!*Document {
    var encoding: Encoding = .utf8;
    var src = bytes;
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) {
        encoding = .utf8_bom;
        src = bytes[3..];
    } else if (std.mem.startsWith(u8, bytes, "\xFF\xFE")) {
        encoding = .utf16le;
        src = try utf16ToUtf8(a, bytes[2..], false);
    } else if (std.mem.startsWith(u8, bytes, "\xFE\xFF")) {
        encoding = .utf16be;
        src = try utf16ToUtf8(a, bytes[2..], true);
    }
    var p: Parser = .{ .a = a, .src = src, .scope = .{ .a = a } };
    const node = try p.parseDocument();
    const d = try a.create(Document);
    d.* = .{ .node = node, .encoding = encoding };
    return d;
}

fn utf16ToUtf8(a: Allocator, bytes: []const u8, big_endian: bool) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, bytes.len);
    var i: usize = 0;
    while (i + 1 < bytes.len) {
        const unit = struct {
            fn get(b: []const u8, at: usize, be: bool) u21 {
                return if (be) (@as(u21, b[at]) << 8) | b[at + 1] else (@as(u21, b[at + 1]) << 8) | b[at];
            }
        }.get;
        var cp = unit(bytes, i, big_endian);
        i += 2;
        if (cp >= 0xD800 and cp <= 0xDBFF) {
            if (i + 1 >= bytes.len) return error.InvalidXml;
            const lo = unit(bytes, i, big_endian);
            if (lo < 0xDC00 or lo > 0xDFFF) return error.InvalidXml;
            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
            i += 2;
        } else if (cp >= 0xDC00 and cp <= 0xDFFF) return error.InvalidXml;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidXml;
        try out.appendSlice(a, buf[0..n]);
    }
    if (i != bytes.len) return error.InvalidXml;
    return out.toOwnedSlice(a);
}

/// `utf8` as UTF-16 with a byte order mark.
pub fn utf8ToUtf16(a: Allocator, utf8: []const u8, big_endian: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, utf8.len * 2 + 2);
    const put = struct {
        fn f(o: *std.ArrayList(u8), al: Allocator, u: u16, be: bool) !void {
            if (be) try o.appendSlice(al, &.{ @intCast(u >> 8), @intCast(u & 0xFF) }) else try o.appendSlice(al, &.{ @intCast(u & 0xFF), @intCast(u >> 8) });
        }
    }.f;
    try put(&out, a, 0xFEFF, big_endian);
    var i: usize = 0;
    while (i < utf8.len) {
        // Invalid UTF-8 (from an edit) becomes U+FFFD.
        var cp: u21 = 0xFFFD;
        var len: usize = 1;
        if (std.unicode.utf8ByteSequenceLength(utf8[i])) |n| {
            if (i + n <= utf8.len) if (std.unicode.utf8Decode(utf8[i .. i + n])) |c| {
                cp = c;
                len = n;
            } else |_| {};
        } else |_| {}
        i += len;
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            try put(&out, a, @intCast(0xD800 + (v >> 10)), big_endian);
            try put(&out, a, @intCast(0xDC00 + (v & 0x3FF)), big_endian);
        } else try put(&out, a, @intCast(cp), big_endian);
    }
    return out.toOwnedSlice(a);
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// Most entity text one document may expand to (guards against
/// "billion laughs" declarations).
const max_expansion = 16 << 20;

const Parser = struct {
    a: Allocator,
    src: []const u8,
    pos: usize = 0,
    /// General entities from the internal DTD subset.
    entities: std.StringHashMapUnmanaged([]const u8) = .empty,
    expanded: usize = 0,
    /// In-scope namespace declarations.
    scope: Scope,

    fn parseDocument(p: *Parser) Error!*Node {
        const doc = try p.a.create(Node);
        doc.* = .{ .kind = .document };
        var stack: std.ArrayList(*Node) = .empty;
        var marks: std.ArrayList(usize) = .empty;
        try stack.append(p.a, doc);
        const s = p.src;
        while (p.pos < s.len) {
            const cur = stack.items[stack.items.len - 1];
            const start = p.pos;
            if (s[start] != '<') {
                const end = std.mem.indexOfScalarPos(u8, s, start, '<') orelse s.len;
                const raw = s[start..end];
                p.pos = end;
                const n = try p.node(.text, raw);
                n.text = try p.decode(raw, false, 0);
                try p.add(cur, n);
                continue;
            }
            const rest = s[start..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                const end = std.mem.indexOfPos(u8, s, start + 4, "-->") orelse return error.InvalidXml;
                p.pos = end + 3;
                try p.add(cur, try p.node(.comment, s[start..p.pos]));
            } else if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
                const end = std.mem.indexOfPos(u8, s, start + 9, "]]>") orelse return error.InvalidXml;
                p.pos = end + 3;
                const n = try p.node(.cdata, s[start..p.pos]);
                n.text = try normalizeNewlines(p.a, s[start + 9 .. end]);
                try p.add(cur, n);
            } else if (std.mem.startsWith(u8, rest, "<?")) {
                const end = std.mem.indexOfPos(u8, s, start + 2, "?>") orelse return error.InvalidXml;
                p.pos = end + 2;
                const n = try p.node(.pi, s[start..p.pos]);
                var t = start + 2;
                while (t < end and !isSpace(s[t])) t += 1;
                n.name = s[start + 2 .. t];
                try p.add(cur, n);
            } else if (std.mem.startsWith(u8, rest, "<!DOCTYPE")) {
                try p.doctype();
                try p.add(cur, try p.node(.doctype, s[start..p.pos]));
            } else if (std.mem.startsWith(u8, rest, "</")) {
                var t = start + 2;
                while (t < s.len and !isSpace(s[t]) and s[t] != '>') t += 1;
                const name = s[start + 2 .. t];
                while (t < s.len and isSpace(s[t])) t += 1;
                if (t >= s.len or s[t] != '>') return error.InvalidXml;
                if (cur.kind != .element or !std.mem.eql(u8, cur.name, name)) return error.InvalidXml;
                p.pos = t + 1;
                cur.raw_end = s[start..p.pos];
                _ = stack.pop();
                p.scope.undo(marks.pop().?);
            } else {
                // The stack holds the document node and the open elements.
                if (stack.items.len > max_depth) return error.TooDeep;
                const mark = p.scope.mark();
                const el = try p.startTag();
                try p.add(cur, el);
                if (el.empty_tag) {
                    p.scope.undo(mark);
                } else {
                    try stack.append(p.a, el);
                    try marks.append(p.a, mark);
                }
            }
        }
        if (stack.items.len != 1) return error.InvalidXml;
        return doc;
    }

    fn node(p: *Parser, kind: Node.Kind, raw: []const u8) !*Node {
        const n = try p.a.create(Node);
        n.* = .{ .kind = kind, .raw = raw };
        return n;
    }

    fn add(p: *Parser, parent: *Node, n: *Node) !void {
        n.parent = parent;
        try parent.children.append(p.a, n);
    }

    fn startTag(p: *Parser) Error!*Node {
        const s = p.src;
        const start = p.pos;
        var i = start + 1;
        while (i < s.len and !isSpace(s[i]) and s[i] != '>' and s[i] != '/') i += 1;
        const name = s[start + 1 .. i];
        if (name.len == 0) return error.InvalidXml;
        const el = try p.node(.element, "");
        el.name = name;
        while (true) {
            const ws = i;
            while (i < s.len and isSpace(s[i])) i += 1;
            if (i >= s.len) return error.InvalidXml;
            if (s[i] == '>') {
                i += 1;
                break;
            }
            if (s[i] == '/') {
                if (i + 1 >= s.len or s[i + 1] != '>') return error.InvalidXml;
                el.empty_tag = true;
                i += 2;
                break;
            }
            const ns = i;
            while (i < s.len and !isSpace(s[i]) and s[i] != '=' and s[i] != '>' and s[i] != '/') i += 1;
            const aname = s[ns..i];
            if (aname.len == 0) return error.InvalidXml;
            while (i < s.len and isSpace(s[i])) i += 1;
            if (i >= s.len or s[i] != '=') return error.InvalidXml;
            i += 1;
            while (i < s.len and isSpace(s[i])) i += 1;
            if (i >= s.len or (s[i] != '"' and s[i] != '\'')) return error.InvalidXml;
            const q = s[i];
            const vend = std.mem.indexOfScalarPos(u8, s, i + 1, q) orelse return error.InvalidXml;
            const value = try p.decode(s[i + 1 .. vend], true, 0);
            i = vend + 1;
            try el.attrs.append(p.a, .{ .name = aname, .value = value, .raw = s[ws..i] });
        }
        p.pos = i;
        el.raw = s[start..i];
        try p.scope.enter(el);
        el.ns = p.scope.lookup(el.prefix());
        return el;
    }

    /// Skip a DOCTYPE declaration, collecting general entities from its
    /// internal subset.
    fn doctype(p: *Parser) Error!void {
        const s = p.src;
        var i = p.pos + "<!DOCTYPE".len;
        while (i < s.len) {
            switch (s[i]) {
                '"', '\'' => {
                    const end = std.mem.indexOfScalarPos(u8, s, i + 1, s[i]) orelse return error.InvalidXml;
                    i = end + 1;
                },
                '[' => i = try p.internalSubset(i + 1),
                '>' => {
                    p.pos = i + 1;
                    return;
                },
                else => i += 1,
            }
        }
        return error.InvalidXml;
    }

    fn internalSubset(p: *Parser, from: usize) Error!usize {
        const s = p.src;
        var i = from;
        while (i < s.len) {
            if (s[i] == ']') return i + 1;
            if (std.mem.startsWith(u8, s[i..], "<!--")) {
                const end = std.mem.indexOfPos(u8, s, i + 4, "-->") orelse return error.InvalidXml;
                i = end + 3;
            } else if (std.mem.startsWith(u8, s[i..], "<!ENTITY")) {
                i += "<!ENTITY".len;
                while (i < s.len and isSpace(s[i])) i += 1;
                const parameter = i < s.len and s[i] == '%';
                if (parameter) i += 1;
                while (i < s.len and isSpace(s[i])) i += 1;
                const ns = i;
                while (i < s.len and !isSpace(s[i]) and s[i] != '>') i += 1;
                const name = s[ns..i];
                while (i < s.len and isSpace(s[i])) i += 1;
                if (i < s.len and (s[i] == '"' or s[i] == '\'')) {
                    const end = std.mem.indexOfScalarPos(u8, s, i + 1, s[i]) orelse return error.InvalidXml;
                    if (!parameter and !p.entities.contains(name)) try p.entities.put(p.a, name, s[i + 1 .. end]);
                    i = end + 1;
                }
                // External entities (SYSTEM/PUBLIC) are not loaded.
                while (i < s.len and s[i] != '>') {
                    if (s[i] == '"' or s[i] == '\'') {
                        i = (std.mem.indexOfScalarPos(u8, s, i + 1, s[i]) orelse return error.InvalidXml) + 1;
                    } else i += 1;
                }
                i += 1;
            } else if (s[i] == '"' or s[i] == '\'') {
                i = (std.mem.indexOfScalarPos(u8, s, i + 1, s[i]) orelse return error.InvalidXml) + 1;
            } else i += 1;
        }
        return error.InvalidXml;
    }

    /// Decode references and normalize line ends (and, in attribute
    /// values, whitespace) in `raw`.
    fn decode(p: *Parser, raw: []const u8, in_attr: bool, depth: usize) Error![]const u8 {
        var plain = true;
        for (raw) |c| if (c == '&' or c == '\r' or (in_attr and (c == '\n' or c == '\t'))) {
            plain = false;
            break;
        };
        if (plain) return raw;
        var out: std.ArrayList(u8) = .empty;
        try p.decodeInto(&out, raw, in_attr, depth);
        return out.toOwnedSlice(p.a);
    }

    fn decodeInto(p: *Parser, out: *std.ArrayList(u8), raw: []const u8, in_attr: bool, depth: usize) Error!void {
        var i: usize = 0;
        while (i < raw.len) {
            const c = raw[i];
            if (c == '\r') {
                try out.append(p.a, if (in_attr) ' ' else '\n');
                i += 1;
                if (i < raw.len and raw[i] == '\n') i += 1;
                continue;
            }
            if (in_attr and (c == '\n' or c == '\t')) {
                try out.append(p.a, ' ');
                i += 1;
                continue;
            }
            if (c != '&') {
                try out.append(p.a, c);
                i += 1;
                continue;
            }
            const semi = std.mem.indexOfScalarPos(u8, raw, i, ';') orelse {
                try out.append(p.a, c);
                i += 1;
                continue;
            };
            const ref = raw[i + 1 .. semi];
            if (try p.expand(out, ref, in_attr, depth)) {
                i = semi + 1;
            } else {
                try out.append(p.a, c);
                i += 1;
            }
        }
    }

    /// Append the expansion of `&ref;`; false when it is not a known
    /// reference.
    fn expand(p: *Parser, out: *std.ArrayList(u8), ref: []const u8, in_attr: bool, depth: usize) Error!bool {
        const predefined = [_]struct { []const u8, u8 }{ .{ "lt", '<' }, .{ "gt", '>' }, .{ "amp", '&' }, .{ "quot", '"' }, .{ "apos", '\'' } };
        for (predefined) |e| if (std.mem.eql(u8, ref, e[0])) {
            try out.append(p.a, e[1]);
            return true;
        };
        if (ref.len > 1 and ref[0] == '#') {
            const cp = (if (ref[1] == 'x')
                std.fmt.parseInt(u21, ref[2..], 16)
            else
                std.fmt.parseInt(u21, ref[1..], 10)) catch return false;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch return false;
            try out.appendSlice(p.a, buf[0..n]);
            return true;
        }
        const text = p.entities.get(ref) orelse return false;
        if (depth >= 8) return error.InvalidXml;
        p.expanded += text.len;
        if (p.expanded > max_expansion) return error.InvalidXml;
        try p.decodeInto(out, text, in_attr, depth + 1);
        return true;
    }
};

fn normalizeNewlines(a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\r') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\r') {
            try out.append(a, '\n');
            if (i + 1 < s.len and s[i + 1] == '\n') i += 1;
        } else try out.append(a, s[i]);
    }
    return out.toOwnedSlice(a);
}

// Tests

const testing = std.testing;

fn roundTrip(a: Allocator, src: []const u8) ![]u8 {
    const d = try parse(a, src);
    return d.toBytes(a);
}

test "round trip keeps the source text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\r\n<!-- c -->\n" ++
        "<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\"   timeStamp='2024'\n uuid=\"x\" >\n" ++
        "  <a b = \"1\"  c='&amp;&#x41;'/><t>x &lt; y &gt; z</t><![CDATA[<raw> & ]]><?pi data?>\n" ++
        "</xdp:xdp  >\n";
    try testing.expectEqualStrings(src, try roundTrip(a, src));
}

test "namespaces, entities and text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\<!DOCTYPE r [ <!ENTITY who "W&#246;rld"> <!ENTITY greet "Hello &who;"> ]>
        \\<r xmlns="urn:d" xmlns:x="urn:x"><x:e x:at="1&#10;2" plain="a
        \\b">&greet;! &unknown; <x:in xmlns:x="urn:y"/></x:e><f><![CDATA[a]]>b</f></r>
    ;
    const d = try parse(a, src);
    const r = d.root().?;
    try testing.expectEqualStrings("urn:d", r.ns);
    const e = r.child("e").?;
    try testing.expectEqualStrings("urn:x", e.ns);
    try testing.expect(e.is("urn:x", "e"));
    try testing.expectEqualStrings("1\n2", e.attrLocal("at").?);
    try testing.expectEqualStrings("a b", e.attr("plain").?);
    try testing.expectEqualStrings("Hello Wörld! &unknown; ", try e.textContent(a));
    try testing.expectEqualStrings("urn:y", e.child("in").?.ns);
    try testing.expectEqualStrings("ab", try r.child("f").?.textContent(a));
    try testing.expectEqualStrings(src, try d.toBytes(a));
}

test "edits regenerate only what changed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parse(a,
        \\<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
        \\  <xfa:data><form1  id = 'k' ><Name>Old</Name><Empty/></form1></xfa:data>
        \\</xfa:datasets>
    );
    const form1 = d.root().?.child("data").?.child("form1").?;
    try form1.child("Name").?.setText(a, "A & <B>");
    try form1.child("Empty").?.appendChild(a, try createText(a, "x"));
    const added = try createElement(a, "Added");
    try form1.appendChild(a, added);
    try added.setText(a, "\"q\"");
    try form1.appendChild(a, try createElement(a, "Blank"));
    try testing.expectEqualStrings("", added.ns);
    try testing.expectEqualStrings(
        \\<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
        \\  <xfa:data><form1  id = 'k' ><Name>A &amp; &lt;B&gt;</Name><Empty>x</Empty><Added>"q"</Added><Blank/></form1></xfa:data>
        \\</xfa:datasets>
    , try d.toBytes(a));
    try form1.setAttr(a, "x", "a\"b");
    try testing.expect(std.mem.indexOf(u8, try d.toBytes(a), "<form1  id = 'k' x=\"a&quot;b\">") != null);
}

test "UTF-16 input is written back as UTF-16" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "<?xml version=\"1.0\" encoding=\"UTF-16\"?><d>Zürich \u{1F600}</d>";
    for ([_]bool{ false, true }) |be| {
        const bytes = try utf8ToUtf16(a, text, be);
        const d = try parse(a, bytes);
        try testing.expectEqual(if (be) Encoding.utf16be else Encoding.utf16le, d.encoding);
        try testing.expectEqualStrings("Zürich \u{1F600}", try d.root().?.textContent(a));
        try testing.expectEqualSlices(u8, bytes, try d.toBytes(a));
    }
    // A UTF-8 BOM survives too.
    const bom = "\xEF\xBB\xBF<a/>";
    try testing.expectEqualStrings(bom, try roundTrip(a, bom));
}

test "malformed input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "<a>", "<a></b>", "<a b=1/>", "<a b=\"1></a>", "<!-- x", "</a>", "<a><![CDATA[x</a>", "\xFF\xFE<\x00" }) |src| {
        try testing.expectError(error.InvalidXml, parse(a, src));
    }
    // So is deep nesting, at the limit and beyond.
    var deep: std.ArrayList(u8) = .empty;
    for (0..max_depth) |_| try deep.appendSlice(a, "<a>");
    for (0..max_depth) |_| try deep.appendSlice(a, "</a>");
    try testing.expectEqualStrings(deep.items, try roundTrip(a, deep.items));
    for ([_][]const u8{ "<a>", "<a/>" }) |inner| {
        var s: std.ArrayList(u8) = .empty;
        for (0..max_depth) |_| try s.appendSlice(a, "<a>");
        try s.appendSlice(a, inner);
        try testing.expectError(error.TooDeep, parse(a, s.items));
    }
    // Exponential entity expansion is refused.
    try testing.expectError(error.InvalidXml, parse(a,
        \\<!DOCTYPE r [<!ENTITY a "&b;&b;"><!ENTITY b "&c;&c;"><!ENTITY c "&d;&d;"><!ENTITY d "&e;&e;">
        \\<!ENTITY e "&f;&f;"><!ENTITY f "&g;&g;"><!ENTITY g "&h;&h;"><!ENTITY h "&i;&i;"><!ENTITY i "&j;&j;"><!ENTITY j "x">]><r>&a;</r>
    ));
}

test "deep and wide trees are walked without recursion" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Deeper than parse accepts, built in memory.
    const n = 100_000;
    const top = try createElement(a, "a");
    var cur = top;
    for (0..n) |_| {
        const c = try createElement(a, "a");
        try cur.appendChildNs(a, c, "");
        cur = c;
    }
    try cur.appendChild(a, try createText(a, "x"));
    var aw: Writer.Allocating = .init(a);
    try writeNode(a, &aw.writer, top);
    try testing.expectEqual((n + 1) * "<a></a>".len + 1, aw.written().len);
    try testing.expectEqualStrings("x", try top.textContent(a));
    // Moving it into a new scope re-resolves every namespace.
    const root = (try parse(a, "<r xmlns=\"urn:r\"/>")).root().?;
    try root.appendChild(a, top);
    try testing.expectEqualStrings("urn:r", cur.ns);

    // Many siblings and namespace declarations parse in linear time.
    var wide: std.ArrayList(u8) = .empty;
    try wide.appendSlice(a, "<r");
    for (0..20_000) |i| try wide.print(a, " xmlns:p{d}=\"urn:{d}\"", .{ i, i });
    try wide.append(a, '>');
    for (0..20_000) |i| try wide.print(a, "<p{d}:e/>", .{i});
    try wide.appendSlice(a, "</r>");
    const d = try parse(a, wide.items);
    try testing.expectEqualStrings("urn:19999", d.root().?.children.items[19_999].ns);
    try testing.expectEqualStrings(wide.items, try d.toBytes(a));
}
