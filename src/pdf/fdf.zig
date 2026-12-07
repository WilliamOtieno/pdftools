//! Form data interchange: FDF (PDF syntax), XFDF (XML) and a simple JSON
//! object format, parsed into flat `FieldValue` lists; plus FDF/XFDF
//! writers. The FDF writer reproduces pdftk's `generate_fdf` byte layout.
//!
//! Allocation: parse functions allocate many small pieces and never free
//! them individually — pass an arena (or the document arena).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const obj = @import("object.zig");
const parser_mod = @import("parser.zig");
const textstr = @import("textstr.zig");
const Object = obj.Object;
const Dict = obj.Dict;
const Array = obj.Array;

pub const FieldValue = struct {
    /// Fully qualified field name ("person.name.first"), UTF-8.
    name: []const u8,
    /// UTF-8 text, or the export/state name for buttons and choices.
    value: []const u8 = "",
    /// Several selections (multi-select list boxes). When non-empty it
    /// takes precedence over `value`.
    values: []const []const u8 = &.{},
    /// JSON true/false: check or uncheck a check box / radio button
    /// regardless of its on-state name.
    checked: ?bool = null,
    /// The value came from a PDF name object (/V /Yes) rather than a string.
    is_name: bool = false,
};

pub const Format = enum { fdf, xfdf, json };

pub const Error = error{ UnknownFormat, InvalidFdf, InvalidXfdf, InvalidJson } || Allocator.Error;

/// Guess the format of form data from its first bytes.
pub fn detectFormat(data: []const u8) ?Format {
    var s = data;
    if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) s = s[3..];
    if (std.mem.indexOf(u8, s[0..@min(s.len, 1024)], "%FDF-") != null) return .fdf;
    const t = std.mem.trimStart(u8, s, " \t\r\n");
    if (t.len == 0) return null;
    return switch (t[0]) {
        '<' => .xfdf,
        '{', '[' => .json,
        else => null,
    };
}

/// Parse FDF, XFDF or JSON form data (autodetected).
pub fn parse(alloc: Allocator, data: []const u8) Error![]FieldValue {
    return switch (detectFormat(data) orelse return error.UnknownFormat) {
        .fdf => parseFdf(alloc, data),
        .xfdf => parseXfdf(alloc, data),
        .json => parseJson(alloc, data),
    };
}

// Text helpers

/// Decode a string from form data to UTF-8: UTF-16BE (BOM), UTF-8 (BOM),
/// raw UTF-8 (when the bytes are valid UTF-8 and contain non-ASCII — what
/// most FDF generators actually emit), else PDFDocEncoding.
pub fn decodeText(alloc: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (textstr.isUtf16(bytes)) return textstr.toUtf8(alloc, bytes);
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) return bytes[3..];
    var ascii = true;
    for (bytes) |b| if (b >= 0x80) {
        ascii = false;
        break;
    };
    if (ascii) return bytes;
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    return textstr.toUtf8(alloc, bytes);
}

// FDF

const FdfCtx = struct {
    alloc: Allocator,
    objects: std.AutoHashMapUnmanaged(u32, Object) = .empty,
    out: std.ArrayList(FieldValue) = .empty,
    /// Field dictionaries already walked: a hostile FDF can list the same
    /// kids many times at every level (exponential time otherwise).
    seen: std.AutoHashMapUnmanaged(*const Dict, void) = .empty,

    fn resolve(c: *FdfCtx, o: Object) Object {
        var cur = o;
        var depth: usize = 0;
        while (cur == .ref and depth < 32) : (depth += 1) {
            cur = c.objects.get(cur.ref.num) orelse return .null;
        }
        return cur;
    }
};

fn isWs(c: u8) bool {
    return obj.isWhitespace(c);
}

/// Parse an FDF file into field values (leaf fields with a /V only),
/// following iText/pdftk semantics: /Kids nest names with ".", and /V is
/// inherited from ancestors.
pub fn parseFdf(alloc: Allocator, data: []const u8) Error![]FieldValue {
    var c: FdfCtx = .{ .alloc = alloc };
    // Collect "num gen obj" objects.
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, data, pos, "obj")) |i| {
        pos = i + 3;
        if (i + 3 < data.len and obj.isRegularChar(data[i + 3])) continue;
        var j = i;
        if (j == 0 or !isWs(data[j - 1])) continue;
        while (j > 0 and isWs(data[j - 1])) j -= 1;
        const gen_end = j;
        while (j > 0 and std.ascii.isDigit(data[j - 1])) j -= 1;
        if (j == gen_end or j == 0 or !isWs(data[j - 1])) continue;
        while (j > 0 and isWs(data[j - 1])) j -= 1;
        const num_end = j;
        while (j > 0 and std.ascii.isDigit(data[j - 1])) j -= 1;
        if (j == num_end) continue;
        var p = parser_mod.Parser.initAt(alloc, data, j);
        const io = p.parseIndirect() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        try c.objects.put(alloc, io.ref.num, io.object);
        pos = @max(pos, p.lex.pos);
    }

    var root: ?*Dict = null;
    if (std.mem.lastIndexOf(u8, data, "trailer")) |t| {
        var p = parser_mod.Parser.initAt(alloc, data, t + "trailer".len);
        const tr = p.parseObject() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => Object.null,
        };
        if (tr.asDict()) |td| if (td.get("Root")) |r| {
            root = c.resolve(r).asDict();
        };
    }
    if (root == null or root.?.get("FDF") == null) {
        var it = c.objects.valueIterator();
        while (it.next()) |v| if (v.asDict()) |d| if (d.get("FDF") != null) {
            root = d;
            break;
        };
    }
    const r = root orelse return error.InvalidFdf;
    const fdf = c.resolve(r.get("FDF") orelse return error.InvalidFdf).asDict() orelse return error.InvalidFdf;
    const fields = c.resolve(fdf.get("Fields") orelse return c.out.toOwnedSlice(alloc)).asArray() orelse
        return c.out.toOwnedSlice(alloc);
    try kidNode(&c, fields, "", null, 0);
    return c.out.toOwnedSlice(alloc);
}

fn kidNode(c: *FdfCtx, kids: *const Array, name: []const u8, inherited_v: ?Object, depth: usize) Error!void {
    if (depth > 64) return;
    for (kids.items) |kid| {
        const kd = c.resolve(kid).asDict() orelse continue;
        if ((try c.seen.getOrPut(c.alloc, kd)).found_existing) continue;
        var v = inherited_v;
        if (kd.get("V")) |vv| {
            const rv = c.resolve(vv);
            if (rv != .null) v = rv;
        }
        var new_name = name;
        if (kd.get("T")) |t| if (c.resolve(t).asString()) |ts| {
            const part = try decodeText(c.alloc, ts);
            new_name = try std.mem.concat(c.alloc, u8, &.{ name, ".", part });
        };
        if (kd.get("Kids")) |k| if (c.resolve(k).asArray()) |ka| if (ka.items.len > 0) {
            try kidNode(c, ka, new_name, v, depth + 1);
            continue;
        };
        const full = if (new_name.len > 0) new_name[1..] else new_name;
        const val = v orelse continue;
        if (try valueFromObject(c, full, val)) |fv| try c.out.append(c.alloc, fv);
    }
}

fn valueFromObject(c: *FdfCtx, name: []const u8, v: Object) Error!?FieldValue {
    switch (v) {
        .string => |s| return .{ .name = name, .value = try decodeText(c.alloc, s.bytes) },
        .name => |n| return .{ .name = name, .value = n, .is_name = true },
        .boolean => |b| return .{ .name = name, .checked = b, .value = if (b) "Yes" else "Off" },
        .integer, .real => {
            const s = obj.toOwnedString(c.alloc, v) catch return error.OutOfMemory;
            return .{ .name = name, .value = s };
        },
        .array => |arr| {
            var list: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| switch (c.resolve(item)) {
                .string => |s| try list.append(c.alloc, try decodeText(c.alloc, s.bytes)),
                .name => |n| try list.append(c.alloc, n),
                else => {},
            };
            const vals = try list.toOwnedSlice(c.alloc);
            return .{ .name = name, .value = if (vals.len > 0) vals[0] else "", .values = vals };
        },
        else => return null,
    }
}

// XFDF

fn localName(tag: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, tag, ':')) |i| return tag[i + 1 ..];
    return tag;
}

/// Decode XML character/entity references.
pub fn xmlUnescape(alloc: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null and std.mem.indexOfScalar(u8, s, '\r') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (ch == '\r') {
            // XML end-of-line normalization.
            try out.append(alloc, '\n');
            i += 1;
            if (i < s.len and s[i] == '\n') i += 1;
            continue;
        }
        if (ch != '&') {
            try out.append(alloc, ch);
            i += 1;
            continue;
        }
        const semi = std.mem.indexOfScalarPos(u8, s, i, ';') orelse {
            try out.append(alloc, ch);
            i += 1;
            continue;
        };
        const ent = s[i + 1 .. semi];
        const named = [_]struct { []const u8, u8 }{ .{ "lt", '<' }, .{ "gt", '>' }, .{ "amp", '&' }, .{ "quot", '"' }, .{ "apos", '\'' } };
        var done = false;
        for (named) |e| if (std.mem.eql(u8, ent, e[0])) {
            try out.append(alloc, e[1]);
            done = true;
        };
        if (!done and ent.len > 1 and ent[0] == '#') {
            const cp_opt: ?u21 = if (ent[1] == 'x' or ent[1] == 'X')
                std.fmt.parseInt(u21, ent[2..], 16) catch null
            else
                std.fmt.parseInt(u21, ent[1..], 10) catch null;
            if (cp_opt) |cp| {
                var buf: [4]u8 = undefined;
                if (std.unicode.utf8Encode(cp, &buf)) |n| {
                    try out.appendSlice(alloc, buf[0..n]);
                    done = true;
                } else |_| {}
            }
        }
        if (done) {
            i = semi + 1;
        } else {
            try out.append(alloc, ch);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

fn attrValue(alloc: Allocator, attrs: []const u8, want: []const u8) Allocator.Error!?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and (isWs(attrs[i]) or attrs[i] == '/')) i += 1;
        const ks = i;
        while (i < attrs.len and attrs[i] != '=' and !isWs(attrs[i])) i += 1;
        const key = attrs[ks..i];
        while (i < attrs.len and isWs(attrs[i])) i += 1;
        if (i >= attrs.len or attrs[i] != '=') {
            if (i == ks) i += 1;
            continue;
        }
        i += 1;
        while (i < attrs.len and isWs(attrs[i])) i += 1;
        if (i >= attrs.len) break;
        const q = attrs[i];
        var val: []const u8 = undefined;
        if (q == '"' or q == '\'') {
            const end = std.mem.indexOfScalarPos(u8, attrs, i + 1, q) orelse attrs.len;
            val = attrs[i + 1 .. end];
            i = end + 1;
        } else {
            const vs = i;
            while (i < attrs.len and !isWs(attrs[i])) i += 1;
            val = attrs[vs..i];
        }
        if (std.mem.eql(u8, localName(key), want)) return try xmlUnescape(alloc, val);
    }
    return null;
}

/// Parse XFDF (<xfdf><fields><field name="a"><field name="b"><value>..).
/// Nested <field> elements join their names with "."; several <value>
/// elements produce a multi-value entry.
pub fn parseXfdf(alloc: Allocator, data: []const u8) Error![]FieldValue {
    var out: std.ArrayList(FieldValue) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    // Values collected for the innermost open field.
    var cur_values: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    var capture: ?std.ArrayList(u8) = null;
    var capture_rich = false;
    var rich_text: ?[]const u8 = null;
    var saw_xfdf = false;

    var i: usize = 0;
    while (i < data.len) {
        if (data[i] != '<') {
            const end = std.mem.indexOfScalarPos(u8, data, i, '<') orelse data.len;
            if (capture) |*cap| try cap.appendSlice(alloc, try xmlUnescape(alloc, data[i..end]));
            i = end;
            continue;
        }
        if (std.mem.startsWith(u8, data[i..], "<!--")) {
            const end = std.mem.indexOfPos(u8, data, i + 4, "-->") orelse data.len;
            i = @min(data.len, end + 3);
            continue;
        }
        if (std.mem.startsWith(u8, data[i..], "<![CDATA[")) {
            const end = std.mem.indexOfPos(u8, data, i + 9, "]]>") orelse data.len;
            if (capture) |*cap| try cap.appendSlice(alloc, data[i + 9 .. end]);
            i = @min(data.len, end + 3);
            continue;
        }
        if (std.mem.startsWith(u8, data[i..], "<?")) {
            const end = std.mem.indexOfPos(u8, data, i + 2, "?>") orelse data.len;
            i = @min(data.len, end + 2);
            continue;
        }
        if (std.mem.startsWith(u8, data[i..], "<!")) {
            const end = std.mem.indexOfScalarPos(u8, data, i, '>') orelse data.len;
            i = @min(data.len, end + 1);
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, data, i, '>') orelse return error.InvalidXfdf;
        const inner = data[i + 1 .. end];
        i = end + 1;
        if (inner.len == 0) continue;
        if (inner[0] == '/') {
            const tag = localName(std.mem.trim(u8, inner[1..], " \t\r\n"));
            if (std.mem.eql(u8, tag, "field")) {
                if (stack.items.len == 0) continue;
                var vals = cur_values.pop().?;
                if (vals.items.len == 0) if (rich_text) |rt| try vals.append(alloc, rt);
                rich_text = null;
                if (vals.items.len > 0) {
                    const name = try std.mem.join(alloc, ".", stack.items);
                    const slice = try vals.toOwnedSlice(alloc);
                    try out.append(alloc, .{ .name = name, .value = slice[0], .values = if (slice.len > 1) slice else &.{} });
                }
                _ = stack.pop();
            } else if (std.mem.eql(u8, tag, "value")) {
                if (capture) |*cap| {
                    if (cur_values.items.len > 0) try cur_values.items[cur_values.items.len - 1].append(alloc, try cap.toOwnedSlice(alloc));
                }
                capture = null;
            } else if (std.mem.eql(u8, tag, "value-richtext")) {
                if (capture) |*cap| {
                    rich_text = try stripTags(alloc, try cap.toOwnedSlice(alloc));
                }
                capture = null;
                capture_rich = false;
            }
            continue;
        }
        if (capture_rich) {
            // Keep rich text markup for later stripping.
            if (capture) |*cap| {
                try cap.append(alloc, '<');
                try cap.appendSlice(alloc, inner);
                try cap.append(alloc, '>');
            }
            continue;
        }
        const self_closing = inner[inner.len - 1] == '/';
        var name_end: usize = 0;
        while (name_end < inner.len and !isWs(inner[name_end]) and inner[name_end] != '/') name_end += 1;
        const tag = localName(inner[0..name_end]);
        const attrs = inner[name_end..];
        if (std.mem.eql(u8, tag, "xfdf")) {
            saw_xfdf = true;
        } else if (std.mem.eql(u8, tag, "field")) {
            const nm = (try attrValue(alloc, attrs, "name")) orelse "";
            if (!self_closing) {
                // Every value joins the whole stack into its name: deep
                // nesting would cost quadratic memory.
                if (stack.items.len >= 64) return error.InvalidXfdf;
                try stack.append(alloc, nm);
                try cur_values.append(alloc, .empty);
            }
        } else if (std.mem.eql(u8, tag, "value")) {
            if (self_closing) {
                if (cur_values.items.len > 0) try cur_values.items[cur_values.items.len - 1].append(alloc, "");
            } else capture = .empty;
        } else if (std.mem.eql(u8, tag, "value-richtext")) {
            if (!self_closing) {
                capture = .empty;
                capture_rich = true;
            }
        }
    }
    if (!saw_xfdf and out.items.len == 0) return error.InvalidXfdf;
    return out.toOwnedSlice(alloc);
}

fn stripTags(alloc: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '<') {
            const end = std.mem.indexOfScalarPos(u8, s, i, '>') orelse s.len;
            const tag = s[i + 1 .. end];
            if (std.mem.startsWith(u8, tag, "/p") or std.mem.startsWith(u8, tag, "br")) {
                if (out.items.len > 0) try out.append(alloc, '\n');
            }
            i = @min(s.len, end + 1);
            continue;
        }
        try out.append(alloc, s[i]);
        i += 1;
    }
    return xmlUnescape(alloc, std.mem.trim(u8, out.items, "\n"));
}

// JSON

/// Parse a JSON object: {"name": "text" | true | false | number | null |
/// ["a","b"] | {nested object -> dotted names}}, or an array of
/// {"name": ..., "value": ...} objects.
pub fn parseJson(alloc: Allocator, data: []const u8) Error![]FieldValue {
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, data, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    var out: std.ArrayList(FieldValue) = .empty;
    switch (root) {
        .object => |o| try jsonObject(alloc, &out, o, "", 0),
        .array => |arr| for (arr.items) |item| {
            const o = switch (item) {
                .object => |o| o,
                else => return error.InvalidJson,
            };
            const n = o.get("name") orelse return error.InvalidJson;
            const name = switch (n) {
                .string => |s| s,
                else => return error.InvalidJson,
            };
            const v = o.get("value") orelse o.get("values") orelse std.json.Value.null;
            try jsonValue(alloc, &out, name, v);
        },
        else => return error.InvalidJson,
    }
    return out.toOwnedSlice(alloc);
}

fn jsonObject(alloc: Allocator, out: *std.ArrayList(FieldValue), o: std.json.ObjectMap, prefix: []const u8, depth: usize) Error!void {
    if (depth > 64) return error.InvalidJson; // deeper than any field name
    var it = o.iterator();
    while (it.next()) |e| {
        const name = if (prefix.len == 0) e.key_ptr.* else try std.mem.concat(alloc, u8, &.{ prefix, ".", e.key_ptr.* });
        switch (e.value_ptr.*) {
            .object => |sub| try jsonObject(alloc, out, sub, name, depth + 1),
            else => try jsonValue(alloc, out, name, e.value_ptr.*),
        }
    }
}

fn jsonScalar(alloc: Allocator, v: std.json.Value) Error!?[]const u8 {
    return switch (v) {
        .string => |s| s,
        .integer => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
        .float => |f| blk: {
            var aw: Writer.Allocating = .init(alloc);
            obj.writeReal(&aw.writer, f) catch return error.OutOfMemory;
            break :blk try aw.toOwnedSlice();
        },
        .number_string => |s| s,
        .null => "",
        else => null,
    };
}

fn jsonValue(alloc: Allocator, out: *std.ArrayList(FieldValue), name: []const u8, v: std.json.Value) Error!void {
    switch (v) {
        .bool => |b| try out.append(alloc, .{ .name = name, .value = if (b) "Yes" else "Off", .checked = b }),
        .array => |arr| {
            var list: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| {
                if (try jsonScalar(alloc, item)) |s| try list.append(alloc, s);
            }
            const vals = try list.toOwnedSlice(alloc);
            try out.append(alloc, .{ .name = name, .value = if (vals.len > 0) vals[0] else "", .values = vals });
        },
        else => {
            const s = (try jsonScalar(alloc, v)) orelse return error.InvalidJson;
            try out.append(alloc, .{ .name = name, .value = s });
        },
    }
}

// Writers

/// A node of an FDF/XFDF field tree.
pub const Node = struct {
    /// Partial name (UTF-8).
    name: []const u8,
    value: Value,

    pub const Value = union(enum) {
        /// Text value (UTF-8), written as a PDF string.
        string: []const u8,
        /// State/export name (raw name bytes), written as a PDF name.
        name: []const u8,
        /// Several selections, written as an array of strings.
        strings: []const []const u8,
        kids: []const Node,
    };
};

/// Write a PDF string the way iText does: PDFDocEncoding when possible,
/// else UTF-16BE with BOM; only \r \n \t \b \f ( ) \ are escaped.
pub fn writeItextString(w: *Writer, utf8: []const u8, scratch: Allocator) !void {
    const bytes = try textstr.fromUtf8(scratch, utf8);
    defer scratch.free(bytes);
    try w.writeByte('(');
    for (bytes) |b| switch (b) {
        '\r' => try w.writeAll("\\r"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        0x08 => try w.writeAll("\\b"),
        0x0C => try w.writeAll("\\f"),
        '(', ')', '\\' => {
            try w.writeByte('\\');
            try w.writeByte(b);
        },
        else => try w.writeByte(b),
    };
    try w.writeByte(')');
}

/// Write a PDF name the way iText's PdfName.encodeName does.
pub fn writeItextName(w: *Writer, raw: []const u8) !void {
    try w.writeByte('/');
    for (raw) |c| switch (c) {
        ' ', '%', '(', ')', '<', '>', '[', ']', '{', '}', '/', '#' => try w.print("#{x}", .{c}),
        else => if (c >= 32 and c <= 126) try w.writeByte(c) else try w.print("#{x:0>2}", .{c}),
    };
}

fn writeFdfNodes(w: *Writer, nodes: []const Node, scratch: Allocator) !void {
    try w.writeByte('[');
    for (nodes, 0..) |n, i| {
        if (i > 0) try w.writeByte(' ');
        try w.writeAll("\n<<\n/T ");
        try writeItextString(w, n.name, scratch);
        try w.writeByte('\n');
        switch (n.value) {
            .string => |s| {
                try w.writeAll("/V ");
                try writeItextString(w, s, scratch);
            },
            .name => |s| {
                try w.writeAll("/V ");
                try writeItextName(w, s);
            },
            .strings => |list| {
                try w.writeAll("/V [");
                for (list, 0..) |s, k| {
                    if (k > 0) try w.writeByte(' ');
                    try writeItextString(w, s, scratch);
                }
                try w.writeByte(']');
            },
            .kids => |kids| {
                try w.writeAll("/Kids ");
                try writeFdfNodes(w, kids, scratch);
            },
        }
        try w.writeAll("\n>>");
    }
    try w.writeByte(']');
}

/// Write FDF in pdftk's layout.
pub fn writeFdf(w: *Writer, nodes: []const Node, scratch: Allocator) !void {
    try w.writeAll("%FDF-1.2\n%\xE2\xE3\xCF\xD3\n1 0 obj\n\n<<\n/FDF \n<<\n/Fields ");
    try writeFdfNodes(w, nodes, scratch);
    try w.writeAll("\n>>\n>>\nendobj\n\ntrailer\n\n<<\n/Root 1 0 R\n>>\n%%EOF\n");
}

pub fn xmlEscape(w: *Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '&' => try w.writeAll("&amp;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&apos;"),
        '\r' => try w.writeAll("&#13;"),
        else => if (c < 0x20 and c != '\n' and c != '\t') {} else try w.writeByte(c),
    };
}

fn writeXfdfNodes(w: *Writer, nodes: []const Node, indent: usize) !void {
    for (nodes) |n| {
        try w.splatByteAll(' ', indent);
        try w.writeAll("<field name=\"");
        try xmlEscape(w, n.name);
        try w.writeAll("\">\n");
        switch (n.value) {
            .string, .name => |s| {
                try w.splatByteAll(' ', indent + 2);
                try w.writeAll("<value>");
                try xmlEscape(w, s);
                try w.writeAll("</value>\n");
            },
            .strings => |list| for (list) |s| {
                try w.splatByteAll(' ', indent + 2);
                try w.writeAll("<value>");
                try xmlEscape(w, s);
                try w.writeAll("</value>\n");
            },
            .kids => |kids| try writeXfdfNodes(w, kids, indent + 2),
        }
        try w.splatByteAll(' ', indent);
        try w.writeAll("</field>\n");
    }
}

pub fn writeXfdf(w: *Writer, nodes: []const Node) !void {
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<xfdf xmlns=\"http://ns.adobe.com/xfdf/\" xml:space=\"preserve\">\n  <fields>\n");
    try writeXfdfNodes(w, nodes, 4);
    try w.writeAll("  </fields>\n</xfdf>\n");
}

const pdfgin_fdf =
    "%FDF-1.2\n1 0 obj\n<<\n/FDF\n<<\n/Fields [\n<<\n/T (name)\n/V (Jane \\(J\\) Doe)\n>>\n" ++
    "<<\n/T (person.name.first)\n/V (Zürich)\n>>\n<<\n/T (agree)\n/V (Yes)\n>>\n]\n>>\n>>\nendobj\ntrailer\n<<\n/Root 1 0 R\n>>\n%%EOF\n";

test "parse pdfgin-style FDF" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const vals = try parse(arena.allocator(), pdfgin_fdf);
    try std.testing.expectEqual(@as(usize, 3), vals.len);
    try std.testing.expectEqualStrings("name", vals[0].name);
    try std.testing.expectEqualStrings("Jane (J) Doe", vals[0].value);
    try std.testing.expectEqualStrings("person.name.first", vals[1].name);
    try std.testing.expectEqualStrings("Zürich", vals[1].value); // raw UTF-8 kept
    try std.testing.expectEqualStrings("Yes", vals[2].value);
}

test "parse hierarchical FDF with inherited V and names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src =
        "%FDF-1.2\n1 0 obj<</FDF<</Fields[<</T(person)/Kids[<</T(name)/Kids[<</T(first)/V(Ann)>><</T(last)/V<FEFF004F00E9>>>]>>]>>" ++
        "<</T(color)/V/Green>><</T(langs)/V[(English)(French)]>>]>>>>endobj\ntrailer<</Root 1 0 R>>\n%%EOF";
    const vals = try parseFdf(arena.allocator(), src);
    try std.testing.expectEqual(@as(usize, 4), vals.len);
    try std.testing.expectEqualStrings("person.name.first", vals[0].name);
    try std.testing.expectEqualStrings("person.name.last", vals[1].name);
    try std.testing.expectEqualStrings("Oé", vals[1].value);
    try std.testing.expect(vals[2].is_name);
    try std.testing.expectEqualStrings("Green", vals[2].value);
    try std.testing.expectEqual(@as(usize, 2), vals[3].values.len);
}

test "parse XFDF" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<xfdf xmlns="http://ns.adobe.com/xfdf/" xml:space="preserve">
        \\<fields>
        \\<field name="person"><field name="name"><field name="first"><value>A &amp; B &#233;</value></field></field></field>
        \\<field name="langs"><value>English</value><value>French</value></field>
        \\<field name="empty"><value/></field>
        \\</fields></xfdf>
    ;
    const vals = try parseXfdf(arena.allocator(), src);
    try std.testing.expectEqual(@as(usize, 3), vals.len);
    try std.testing.expectEqualStrings("person.name.first", vals[0].name);
    try std.testing.expectEqualStrings("A & B é", vals[0].value);
    try std.testing.expectEqual(@as(usize, 2), vals[1].values.len);
    try std.testing.expectEqualStrings("", vals[2].value);
}

test "parse JSON" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const vals = try parse(arena.allocator(), "{\"name\": \"Ann\", \"agree\": true, \"n\": 42, \"langs\": [\"a\",\"b\"], \"person\": {\"name\": {\"first\": \"Bo\"}}}");
    try std.testing.expectEqual(@as(usize, 5), vals.len);
    try std.testing.expectEqual(@as(?bool, true), vals[1].checked);
    try std.testing.expectEqualStrings("42", vals[2].value);
    try std.testing.expectEqualStrings("person.name.first", vals[4].name);
}

test "hostile nesting and shared kids" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each field lists the next one 8 times: 8^40 paths without dedup.
    var fdf_src: std.ArrayList(u8) = .empty;
    try fdf_src.appendSlice(a, "%FDF-1.2\n1 0 obj<</FDF<</Fields[2 0 R]>>>>endobj\n");
    for (2..42) |n| try fdf_src.print(a, "{d} 0 obj<</T(a)/Kids[{d} 0 R {d} 0 R {d} 0 R {d} 0 R {d} 0 R {d} 0 R {d} 0 R {d} 0 R]>>endobj\n", .{ n, n + 1, n + 1, n + 1, n + 1, n + 1, n + 1, n + 1, n + 1 });
    try fdf_src.appendSlice(a, "42 0 obj<</T(z)/V(v)>>endobj\ntrailer<</Root 1 0 R>>\n%%EOF");
    const vals = try parseFdf(a, fdf_src.items);
    try std.testing.expectEqual(@as(usize, 1), vals.len);

    var json: std.ArrayList(u8) = .empty;
    for (0..100_000) |_| try json.appendSlice(a, "{\"a\":");
    try json.append(a, '1');
    for (0..100_000) |_| try json.append(a, '}');
    try std.testing.expectError(error.InvalidJson, parseJson(a, json.items));

    var xfdf: std.ArrayList(u8) = .empty;
    try xfdf.appendSlice(a, "<xfdf><fields>");
    for (0..100_000) |_| try xfdf.appendSlice(a, "<field name=\"a\"><value>x</value>");
    try std.testing.expectError(error.InvalidXfdf, parseXfdf(a, xfdf.items));
}

test "write FDF in pdftk layout" {
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const kids = [_]Node{.{ .name = "first", .value = .{ .string = "" } }};
    const nodes = [_]Node{
        .{ .name = "zip", .value = .{ .string = "" } },
        .{ .name = "color", .value = .{ .name = "Green" } },
        .{ .name = "person", .value = .{ .kids = &kids } },
    };
    try writeFdf(&aw.writer, &nodes, std.testing.allocator);
    try std.testing.expectEqualStrings(
        "%FDF-1.2\n%\xE2\xE3\xCF\xD3\n1 0 obj\n\n<<\n/FDF \n<<\n/Fields [\n<<\n/T (zip)\n/V ()\n>> \n<<\n/T (color)\n/V /Green\n>> \n<<\n/T (person)\n/Kids [\n<<\n/T (first)\n/V ()\n>>]\n>>]\n>>\n>>\nendobj\n\ntrailer\n\n<<\n/Root 1 0 R\n>>\n%%EOF\n",
        aw.written(),
    );
}
