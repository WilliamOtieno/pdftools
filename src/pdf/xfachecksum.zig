//! The checksum of an XFA form's saved state: the `checksum` attribute of
//! the form packet (xfastate.zig). A viewer restores the state a form
//! packet holds only when its checksum matches the form's template and
//! data, so that state saved for other data is not applied.
//!
//! Adobe does not document the checksum. This is PDFium's (branch
//! chromium/3029: xfa/fxfa/app/xfa_checksum.cpp and the SAX reader in
//! xfa/fde/xml/cfx_saxreader.cpp, from Foxit): the SHA-1 of a canonical
//! text of the template packet and then of the datasets packet, in
//! standard base64 (28 characters with the padding). The packets are the
//! children of the XDP's root element named `template` and `datasets` (by
//! local name), each from the `<` of its start tag to the `>` of its end
//! tag, in the bytes a viewer reads: the one XDP stream, or the streams of
//! the /XFA array joined in order. PDFium checks a form packet against the
//! packets found so when it opens a form.
//!
//! The canonical text is what PDFium's SAX reader reports, written out
//! again:
//!   - a start tag as `<name attr="value" ...>` (double quotes, one space
//!     before each attribute), an empty-element tag as `<name ...></name>`,
//!     an end tag as `</name>`;
//!   - text as written, except that `&quot;` and `&apos;` are decoded
//!     (`&amp;`, `&lt;`, `&gt;` and character references stay as they
//!     are); attribute values the same way;
//!   - text before a start tag or a processing instruction is left out
//!     when it is only whitespace (bytes up to 0x20); before an end tag,
//!     a comment or a CDATA section it is kept;
//!   - a CDATA section as `<![CDATA[...]]>`, a comment as `<!--...-->`, a
//!     processing instruction as `<?target attr="value" data?>` (`<?target
//!     attr="value" ?>` without data);
//!   - DOCTYPE and other declarations, and text outside every element,
//!     are left out.
//! The reader's quirks are kept so that the checksum is the one PDFium
//! computes: inside a CDATA section or a declaration it pairs brackets and
//! quotes (an apostrophe in a CDATA section hides what follows up to the
//! next one), and an `&` without a `;` stays pending into what follows.
//! `Sax` is a port of its state machine; its work and memory are linear in
//! the input, and no input makes it fail other than by running out of
//! memory.
//!
//! An XDP in UTF-16 (one with a UTF-16 byte order mark, the only way
//! PDFium tells it) is checked the same way, on the stream's bytes: PDFium
//! hashes the raw bytes between the offsets its XML parser records, and
//! for UTF-16 those offsets are not where the packets are. The parser
//! counts a position as the byte offset of the 32K-character buffer it is
//! reading plus the UTF-8 length of the characters read from it (one
//! character a UTF-16 unit), so the bytes hashed are a stretch of the
//! UTF-16 text at about half the packets' offsets, read by the byte-wise
//! reader as they are. `utf16Packets` finds those stretches as PDFium
//! does, so that a checksum written for a UTF-16 form is the one PDFium
//! computes for it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha1 = std.crypto.hash.Sha1;

/// Length of a checksum: 20 bytes in base64.
pub const len = 28;
pub const Checksum = [len]u8;

/// The template and datasets packets of an XDP document, as stored.
pub const Packets = struct { template: []const u8, datasets: []const u8 };

/// The checksum of XDP document `xdp`; null when it lacks the template or
/// the datasets packet.
pub fn ofXdp(gpa: Allocator, xdp: []const u8) Allocator.Error!?Checksum {
    const p = (if (isUtf16(xdp)) try utf16Packets(gpa, xdp) else packets(xdp)) orelse return null;
    return try compute(gpa, &.{ p.template, p.datasets });
}

/// Whether PDFium reads XDP document `xdp` as UTF-16: it starts with a
/// UTF-16 byte order mark.
pub fn isUtf16(xdp: []const u8) bool {
    return xdp.len >= 2 and ((xdp[0] == 0xFF and xdp[1] == 0xFE) or (xdp[0] == 0xFE and xdp[1] == 0xFF));
}

/// Whether `checksum` (a form packet's attribute) is that of XDP document
/// `xdp`. As PDFium checks it: 28 characters, both packets there, equal.
pub fn matches(gpa: Allocator, checksum: []const u8, xdp: []const u8) Allocator.Error!bool {
    if (checksum.len != len) return false;
    const sum = (try ofXdp(gpa, xdp)) orelse return false;
    return std.mem.eql(u8, &sum, checksum);
}

/// The checksum of `parts` (the template packet, then the datasets
/// packet), each read as a document of its own.
pub fn compute(gpa: Allocator, parts: []const []const u8) Allocator.Error!Checksum {
    var h = Sha1.init(.{});
    var s: Sax = .{ .gpa = gpa, .hash = &h };
    defer s.deinit();
    for (parts) |p| try s.feed(p);
    var digest: [Sha1.digest_length]u8 = undefined;
    h.final(&digest);
    return encode(digest);
}

/// The canonical text of `parts`, as `compute` hashes it (gpa-owned).
pub fn canonical(gpa: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    var s: Sax = .{ .gpa = gpa, .text = &text };
    defer s.deinit();
    for (parts) |p| try s.feed(p);
    return text.toOwnedSlice(gpa);
}

fn encode(digest: [Sha1.digest_length]u8) Checksum {
    var out: Checksum = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

// Finding the packets

/// The template and datasets packets of XDP document `xdp`, found as
/// PDFium's XML parser finds them: while either is still to be seen, an
/// element with that local name that is a child of the root element
/// starts it (a later one replacing an earlier), and its end tag ends it.
/// Null when either is missing or the markup is cut short.
pub fn packets(xdp: []const u8) ?Packets {
    var depth: usize = 0;
    var seen: [2]bool = .{ false, false };
    var start: [2]usize = .{ 0, 0 };
    var found: [2]?[]const u8 = .{ null, null };
    var open: ?usize = null;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, xdp, i, '<')) |lt| {
        const rest = xdp[lt..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            i = (std.mem.indexOfPos(u8, xdp, lt + 4, "-->") orelse return null) + 3;
        } else if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
            i = (std.mem.indexOfPos(u8, xdp, lt + 9, "]]>") orelse return null) + 3;
        } else if (std.mem.startsWith(u8, rest, "<?")) {
            i = (std.mem.indexOfPos(u8, xdp, lt + 2, "?>") orelse return null) + 2;
        } else if (std.mem.startsWith(u8, rest, "<!")) {
            i = declEnd(xdp, lt + 2) orelse return null;
        } else if (std.mem.startsWith(u8, rest, "</")) {
            const gt = std.mem.indexOfScalarPos(u8, xdp, lt + 2, '>') orelse return null;
            if (depth == 0) return null;
            depth -= 1;
            if (depth == 1) if (open) |k| {
                found[k] = xdp[start[k] .. gt + 1];
                open = null;
            };
            i = gt + 1;
        } else {
            const gt = tagEnd(xdp, lt + 1) orelse return null;
            if (depth == 1 and !(seen[0] and seen[1])) {
                var name = xdp[lt + 1 .. gt];
                if (std.mem.indexOfAny(u8, name, " \t\r\n/")) |e| name = name[0..e];
                if (std.mem.indexOfScalar(u8, name, ':')) |c| name = name[c + 1 ..];
                const k: ?usize = if (std.mem.eql(u8, name, "template")) 0 else if (std.mem.eql(u8, name, "datasets")) 1 else null;
                if (k) |x| {
                    seen[x] = true;
                    start[x] = lt;
                    open = x;
                }
            }
            if (xdp[gt - 1] == '/' and gt - 1 > lt) {
                // An empty-element tag ends at once.
                if (depth == 1) if (open) |k| {
                    found[k] = xdp[start[k] .. gt + 1];
                    open = null;
                };
            } else depth += 1;
            i = gt + 1;
        }
    }
    return .{ .template = found[0] orelse return null, .datasets = found[1] orelse return null };
}

/// What PDFium's checksum reads of a UTF-16 XDP document for its template
/// and datasets packets (see the module comment): for each, the bytes
/// from the offset CXFA_XMLParser records as its start (m_nStart), as
/// many as it records as its size (m_nSize), taken as
/// CXFA_ChecksumContext::UpdateChecksum takes them. Either may be empty
/// (PDFium then reads nothing). Null when the packets are not both there.
fn utf16Packets(gpa: Allocator, xdp: []const u8) Allocator.Error!?Packets {
    const be = xdp[0] == 0xFE;
    const units = (xdp.len - 2) / 2;
    // The characters as the parser has them, one a UTF-16 unit, written
    // in UTF-8 one unit at a time: offsets in this text are the UTF-8
    // lengths PDFium counts.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.ensureTotalCapacity(gpa, units);
    for (0..units) |i| {
        const u = unitAt(xdp, be, i);
        if (u < 0x80) {
            try text.append(gpa, @intCast(u));
        } else if (u < 0x800) {
            try text.appendSlice(gpa, &.{ @intCast(0xC0 | u >> 6), @intCast(0x80 | (u & 0x3F)) });
        } else {
            try text.appendSlice(gpa, &.{ @intCast(0xE0 | u >> 12), @intCast(0x80 | ((u >> 6) & 0x3F)), @intCast(0x80 | (u & 0x3F)) });
        }
    }
    const p = packets(text.items) orelse return null;
    return .{
        .template = utf16Range(xdp, text.items, p.template),
        .datasets = utf16Range(xdp, text.items, p.datasets),
    };
}

fn unitAt(xdp: []const u8, be: bool, i: usize) u16 {
    const a: u16 = xdp[2 + 2 * i];
    const b: u16 = xdp[3 + 2 * i];
    return if (be) a << 8 | b else b << 8 | a;
}

/// Characters a buffer of CFDE_XMLSyntaxParser holds (m_iXMLPlaneSize).
const plane_size = 32 * 1024;

/// The bytes PDFium hashes for `packet`, an element of `text` (the
/// UTF-8 of `xdp`'s units). The parser reads `plane` characters at a
/// time; GetCurrentBinaryPos is the stream offset of the buffer being
/// read plus the UTF-8 length of what has been read from it. The start
/// is taken when the tag name ends (at its delimiter), less the
/// characters since the `<`; the end when the `>` of the end tag has been
/// read, before the next buffer.
fn utf16Range(xdp: []const u8, text: []const u8, packet: []const u8) []const u8 {
    const plane: usize = @min(plane_size, xdp.len);
    const s8 = @intFromPtr(packet.ptr) - @intFromPtr(text.ptr);
    const e8 = s8 + packet.len;
    var name_end = s8 + 1;
    while (name_end < e8 and text[name_end] > 0x20 and text[name_end] != '/' and text[name_end] != '>') name_end += 1;
    const lt = unitIndex(text, s8);
    const d = unitIndex(text, name_end);
    const e = unitIndex(text, e8);
    const kd = d / plane;
    const ke = (e - 1) / plane;
    const start: i64 = @as(i64, @intCast(2 + 2 * plane * kd + (name_end - unitOffset(text, plane * kd)))) - @as(i64, @intCast(d - lt));
    const end: i64 = @intCast(2 + 2 * plane * ke + (e8 - unitOffset(text, plane * ke)));
    return pdfiumRead(xdp, start, end - start);
}

/// Units in `text` before byte `off` (a unit boundary).
fn unitIndex(text: []const u8, off: usize) usize {
    var n: usize = 0;
    for (text[0..off]) |c| n += @intFromBool(c & 0xC0 != 0x80);
    return n;
}

/// The byte offset in `text` of unit `k`.
fn unitOffset(text: []const u8, k: usize) usize {
    var n: usize = 0;
    for (text, 0..) |c, i| if (c & 0xC0 != 0x80) {
        if (n == k) return i;
        n += 1;
    };
    return text.len;
}

/// What UpdateChecksum(file, offset, size) parses of `file`: `size` as a
/// size_t (0: the whole file), both cast to uint32_t, and
/// CFX_SAXFile::StartFile's checks (nothing from past the end; a length
/// past it is cut; an end that wraps around reads nothing).
fn pdfiumRead(file: []const u8, offset: i64, size: i64) []const u8 {
    const file_size: u32 = @truncate(file.len);
    var len64: u64 = @bitCast(size);
    if (len64 == 0) len64 = file.len;
    const start: u32 = @truncate(@as(u64, @bitCast(offset)));
    var count: u32 = @truncate(len64);
    if (start >= file_size) return &.{};
    if (count == std.math.maxInt(u32) or start +% count > file_size) count = file_size - start;
    const end = start +% count;
    if (count == 0 or end <= start) return &.{};
    return file[start..end];
}

/// The `>` that ends the start tag from `from`, past quoted values.
fn tagEnd(b: []const u8, from: usize) ?usize {
    var quote: u8 = 0;
    for (b[from..], from..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') return i;
    }
    return null;
}

/// Past the `>` that ends a declaration (`<!DOCTYPE ...>`) from `from`,
/// with its bracketed internal subset and quoted strings.
fn declEnd(b: []const u8, from: usize) ?usize {
    var quote: u8 = 0;
    var brackets: usize = 0;
    for (b[from..], from..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else switch (c) {
            '"', '\'' => quote = c,
            '[' => brackets += 1,
            ']' => brackets -|= 1,
            '>' => if (brackets == 0) return i + 1,
            else => {},
        }
    }
    return null;
}

// The canonical text

const Mode = enum { text, node_start, decl_or_comment, decl_node, comment, comment_content, tag_name, attr_name, attr_equal, attr_value, maybe_close, tag_end, target_data };

/// What the reader takes a node for (its items stack).
const Item = enum { unknown, instruction, comment, tag };

/// PDFium's CFX_SAXReader, parsing with NotSkipSpace and without
/// converting `&amp;`, `&lt;`, `&gt;` and character references, together
/// with the checksum's handler (CXFA_SAXReaderHandler), which writes the
/// canonical text to the hash (or, for tests, to `text`).
///
/// Like PDFium's, the data and name buffers share one position, are never
/// shortened, and keep their bytes from one packet to the next: malformed
/// markup reads what an earlier part left there, as PDFium does (bytes it
/// never wrote read as zeros, as its zeroed allocations do).
const Sax = struct {
    gpa: Allocator,
    hash: ?*Sha1 = null,
    text: ?*std.ArrayList(u8) = null,

    // The reader.
    mode: Mode = .text,
    prev: Mode = .text,
    items: std.ArrayList(Item) = .empty,
    data: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    /// The position in `data` or `name`, whichever is being filled.
    pos: usize = 0,
    data_len: usize = 0,
    name_len: usize = 0,
    /// Where a pending entity (`&...`) starts in `data`.
    entity: ?usize = null,
    /// Closing brackets and quotes awaited inside a declaration; the
    /// innermost (or the quote of an attribute value being read).
    skip: std.ArrayList(u8) = .empty,
    skip_char: u8 = 0,
    /// Dashes seen in a row in a comment.
    dashes: usize = 0,
    char_data: bool = false,
    cur: u8 = 0,

    // The handler: the text of the node being read, and the last start
    // tag's name and kind.
    buf: std.ArrayList(u8) = .empty,
    tag: std.ArrayList(u8) = .empty,
    node: Item = .unknown,

    fn deinit(s: *Sax) void {
        const gpa = s.gpa;
        s.items.deinit(gpa);
        s.data.deinit(gpa);
        s.name.deinit(gpa);
        s.skip.deinit(gpa);
        s.buf.deinit(gpa);
        s.tag.deinit(gpa);
    }

    /// Read one packet (a fresh parse, with a fresh handler).
    fn feed(s: *Sax, bytes: []const u8) Allocator.Error!void {
        if (bytes.len == 0) return;
        s.mode = .text;
        s.prev = .text;
        s.items.clearRetainingCapacity();
        try s.items.append(s.gpa, .unknown);
        s.pos = 0;
        s.data_len = 0;
        s.name_len = 0;
        s.entity = null;
        s.skip.clearRetainingCapacity();
        s.skip_char = 0;
        s.dashes = 0;
        s.char_data = false;
        s.buf.clearRetainingCapacity();
        s.tag.clearRetainingCapacity();
        s.node = .unknown;
        for (bytes) |c| {
            s.cur = c;
            try s.step();
        }
    }

    fn step(s: *Sax) !void {
        switch (s.mode) {
            .text => try s.parseText(),
            .node_start => try s.parseNodeStart(),
            .decl_or_comment => try s.parseDeclOrComment(),
            .decl_node => try s.skipNode(),
            // The byte after `<!-` (meant to be the second dash).
            .comment => s.mode = .comment_content,
            .comment_content => try s.parseCommentContent(),
            .tag_name => try s.parseTagName(),
            .attr_name => try s.parseAttrName(),
            .attr_equal => try s.parseAttrEqual(),
            .attr_value => try s.parseAttrValue(),
            .maybe_close => try s.parseMaybeClose(),
            .tag_end => try s.parseTagEnd(),
            .target_data => try s.parseTargetData(),
        }
    }

    // Buffers and the items stack.

    /// Set byte `i` of `list`, which grows with zeros to reach it.
    fn put(s: *Sax, list: *std.ArrayList(u8), i: usize, c: u8) !void {
        if (i >= list.items.len) try list.appendNTimes(s.gpa, 0, i + 1 - list.items.len);
        list.items[i] = c;
    }

    /// The first `n` bytes of `list`, which grows with zeros to have them.
    fn first(s: *Sax, list: *std.ArrayList(u8), n: usize) ![]const u8 {
        if (n > list.items.len) try list.appendNTimes(s.gpa, 0, n - list.items.len);
        return list.items[0..n];
    }

    fn appendData(s: *Sax, c: u8) !void {
        try s.put(&s.data, s.pos, c);
        s.pos += 1;
    }

    fn appendName(s: *Sax, c: u8) !void {
        try s.put(&s.name, s.pos, c);
        s.pos += 1;
    }

    fn top(s: *const Sax) ?Item {
        return if (s.items.items.len > 0) s.items.items[s.items.items.len - 1] else null;
    }

    fn setTop(s: *Sax, it: Item) void {
        if (s.items.items.len > 0) s.items.items[s.items.items.len - 1] = it;
    }

    fn pop(s: *Sax) void {
        _ = s.items.pop();
    }

    /// A byte of text or of an attribute value: `&quot;` and `&apos;`
    /// become their characters, other entities stay as written.
    fn parseChar(s: *Sax, c: u8) !void {
        try s.put(&s.data, s.pos, c);
        if (s.entity) |es| if (c == ';') {
            var replaced = false;
            // An entity left pending from earlier may start past the
            // position (PDFium then reads stale memory): no entity.
            if (es + 1 <= s.pos) {
                const name = s.data.items[es + 1 .. s.pos];
                const ch: ?u8 = if (std.mem.eql(u8, name, "quot")) '"' else if (std.mem.eql(u8, name, "apos")) '\'' else null;
                if (ch) |x| {
                    s.data.items[es] = x;
                    replaced = true;
                }
            }
            s.pos = if (replaced) es + 1 else s.pos + 1;
            s.entity = null;
            return;
        };
        if (s.entity == null and c == '&') s.entity = s.pos;
        s.pos += 1;
    }

    // The states.

    fn parseText(s: *Sax) !void {
        if (s.cur == '<') {
            if (s.pos > 0) {
                s.data_len = s.pos;
                s.pos = 0;
                try s.notifyData();
            }
            try s.items.append(s.gpa, .unknown);
            s.mode = .node_start;
            return;
        }
        try s.parseChar(s.cur);
    }

    fn parseNodeStart(s: *Sax) !void {
        switch (s.cur) {
            '?' => {
                s.setTop(.instruction);
                s.mode = .tag_name;
            },
            '!' => s.mode = .decl_or_comment,
            '/' => s.mode = .tag_end,
            '>' => {
                s.pop();
                s.mode = .text;
            },
            else => if (s.cur > 0x20) {
                s.setTop(.tag);
                s.mode = .tag_name;
                try s.appendData(s.cur);
            },
        }
    }

    fn parseDeclOrComment(s: *Sax) !void {
        if (s.cur == '-') {
            s.mode = .comment;
            s.setTop(.comment);
            s.dashes = 0;
        } else {
            s.mode = .decl_node;
            s.skip_char = '>';
            try s.skip.append(s.gpa, '>');
            try s.skipNode();
        }
    }

    fn parseCommentContent(s: *Sax) !void {
        if (s.cur == '-') {
            s.dashes += 1;
        } else if (s.cur == '>' and s.dashes == 2) {
            s.data_len = s.pos;
            s.pos = 0;
            try s.notifyTargetData();
            s.pop();
            s.mode = .text;
        } else {
            while (s.dashes > 0) : (s.dashes -= 1) try s.appendData('-');
            try s.appendData(s.cur);
        }
    }

    fn parseTagName(s: *Sax) !void {
        const c = s.cur;
        if (c < 0x21 or c == '/' or c == '>' or c == '?') {
            s.data_len = s.pos;
            s.pos = 0;
            try s.notifyEnter();
            if (c < 0x21) {
                s.mode = .attr_name;
            } else if (c == '/' or c == '?') {
                s.prev = s.mode;
                s.mode = .maybe_close;
            } else {
                try s.notifyBreak();
                s.mode = .text;
            }
        } else try s.appendData(c);
    }

    fn parseAttrName(s: *Sax) !void {
        const c = s.cur;
        if (c < 0x21 or c == '=') {
            if (s.pos < 1 and c < 0x21) return;
            s.name_len = s.pos;
            s.pos = 0;
            s.skip_char = 0;
            s.mode = if (c == '=') .attr_value else .attr_equal;
            return;
        }
        if (c == '/' or c == '>' or c == '?') {
            if (c == '>') {
                try s.notifyBreak();
                s.mode = .text;
            } else {
                s.prev = s.mode;
                s.mode = .maybe_close;
            }
            return;
        }
        try s.appendName(c);
    }

    fn parseAttrEqual(s: *Sax) !void {
        if (s.cur == '=') {
            s.skip_char = 0;
            s.mode = .attr_value;
            return;
        }
        // In a processing instruction, the rest is its data.
        if (s.top() == .instruction) {
            s.pos = s.name_len;
            try s.appendName(' ');
            s.mode = .target_data;
            try s.parseTargetData();
        }
    }

    fn parseAttrValue(s: *Sax) !void {
        if (s.skip_char != 0) {
            if (s.cur == s.skip_char) {
                s.data_len = s.pos;
                s.pos = 0;
                try s.notifyAttribute();
                s.skip_char = 0;
                s.mode = .attr_name;
                return;
            }
            return s.parseChar(s.cur);
        }
        if (s.cur < 0x21) return;
        if (s.pos < 1 and (s.cur == '\'' or s.cur == '"')) s.skip_char = s.cur;
    }

    fn parseMaybeClose(s: *Sax) !void {
        if (s.cur == '>') {
            if (s.top() == .instruction) {
                s.name_len = s.pos;
                s.pos = 0;
                try s.notifyTargetData();
            }
            try s.notifyClose();
            s.pop();
            s.mode = .text;
            return;
        }
        switch (s.prev) {
            .tag_name => {
                try s.appendData('/');
                s.mode = .tag_name;
                s.prev = .text;
                try s.parseTagName();
            },
            .attr_name => {
                try s.appendName('/');
                s.mode = .attr_name;
                s.prev = .text;
                try s.parseAttrName();
            },
            .target_data => {
                try s.appendName('?');
                s.mode = .target_data;
                s.prev = .text;
                try s.parseTargetData();
            },
            else => {},
        }
    }

    fn parseTagEnd(s: *Sax) !void {
        if (s.cur < 0x21) return;
        if (s.cur == '>') {
            s.pop();
            s.data_len = s.pos;
            s.pos = 0;
            try s.notifyEnd();
            s.pop();
            s.mode = .text;
        } else try s.parseChar(s.cur);
    }

    fn parseTargetData(s: *Sax) !void {
        if (s.cur == '?') {
            s.prev = s.mode;
            s.mode = .maybe_close;
        } else try s.appendName(s.cur);
    }

    /// A declaration (`<!DOCTYPE ...>`) or CDATA section, skipped to its
    /// `>` with brackets and quotes paired; a CDATA section is reported.
    fn skipNode(s: *Sax) !void {
        var n = s.skip.items.len;
        if (s.skip_char == '\'' or s.skip_char == '"') {
            if (s.cur != s.skip_char) return;
            if (n > 0) n -= 1;
            s.skip.shrinkRetainingCapacity(n);
            s.skip_char = if (n > 0) s.skip.items[n - 1] else 0;
            return;
        }
        switch (s.cur) {
            '<', '[', '(', '\'', '"' => {
                const close: u8 = switch (s.cur) {
                    '<' => '>',
                    '[' => ']',
                    '(' => ')',
                    else => s.cur,
                };
                s.skip_char = close;
                try s.skip.append(s.gpa, close);
            },
            else => if (s.cur == s.skip_char and n > 0) {
                n -= 1;
                s.skip.shrinkRetainingCapacity(n);
                s.skip_char = if (n > 0) s.skip.items[n - 1] else 0;
                if (n == 0 and s.cur == '>') {
                    s.data_len = s.pos;
                    s.pos = 0;
                    const d = try s.first(&s.data, s.data_len);
                    s.pop();
                    if (d.len >= 9 and std.mem.startsWith(u8, d, "[CDATA[") and std.mem.endsWith(u8, d, "]]")) {
                        s.data_len -= 9;
                        std.mem.copyForwards(u8, s.data.items[0..s.data_len], s.data.items[7..][0..s.data_len]);
                        s.char_data = true;
                        try s.notifyData();
                        s.char_data = false;
                    }
                    s.mode = .text;
                }
            },
        }
        if (n > 0) try s.parseChar(s.cur);
    }

    // What the reader reports, and the handler's answers.

    fn notifyData(s: *Sax) !void {
        if (s.top() != .tag) return;
        const d = try s.first(&s.data, s.data_len);
        if (s.char_data) try s.buf.appendSlice(s.gpa, "<![CDATA[");
        try s.buf.appendSlice(s.gpa, d);
        if (s.char_data) try s.buf.appendSlice(s.gpa, "]]>");
    }

    fn notifyEnter(s: *Sax) !void {
        const it = s.top() orelse return;
        if (it != .tag and it != .instruction) return;
        const name = try s.first(&s.data, s.data_len);
        // Text before a start tag counts unless it is all whitespace.
        try s.flush(true);
        s.node = it;
        try s.buf.appendSlice(s.gpa, if (it == .instruction) "<?" else "<");
        try s.buf.appendSlice(s.gpa, name);
        s.tag.clearRetainingCapacity();
        try s.tag.appendSlice(s.gpa, name);
    }

    fn notifyAttribute(s: *Sax) !void {
        const it = s.top() orelse return;
        if (it != .tag and it != .instruction) return;
        const name = try s.first(&s.name, s.name_len);
        const value = try s.first(&s.data, s.data_len);
        try s.buf.append(s.gpa, ' ');
        try s.buf.appendSlice(s.gpa, name);
        try s.buf.appendSlice(s.gpa, "=\"");
        try s.buf.appendSlice(s.gpa, value);
        try s.buf.append(s.gpa, '"');
    }

    fn notifyBreak(s: *Sax) !void {
        if (s.top() != .tag) return;
        try s.buf.append(s.gpa, '>');
        try s.flush(false);
    }

    fn notifyClose(s: *Sax) !void {
        const it = s.top() orelse return;
        if (it != .tag and it != .instruction) return;
        switch (s.node) {
            .instruction => try s.buf.appendSlice(s.gpa, "?>"),
            .tag => {
                try s.buf.appendSlice(s.gpa, "></");
                try s.buf.appendSlice(s.gpa, s.tag.items);
                try s.buf.append(s.gpa, '>');
            },
            else => {},
        }
        try s.flush(false);
    }

    fn notifyEnd(s: *Sax) !void {
        if (s.top() != .tag) return;
        const name = try s.first(&s.data, s.data_len);
        try s.buf.appendSlice(s.gpa, "</");
        try s.buf.appendSlice(s.gpa, name);
        try s.buf.append(s.gpa, '>');
        try s.flush(false);
    }

    fn notifyTargetData(s: *Sax) !void {
        switch (s.top() orelse return) {
            .instruction => {
                const d = try s.first(&s.name, s.name_len);
                try s.buf.append(s.gpa, ' ');
                try s.buf.appendSlice(s.gpa, d);
            },
            .comment => {
                const d = try s.first(&s.data, s.data_len);
                try s.buf.appendSlice(s.gpa, "<!--");
                try s.buf.appendSlice(s.gpa, d);
                try s.buf.appendSlice(s.gpa, "-->");
                try s.flush(false);
            },
            else => {},
        }
    }

    /// Hash the text gathered, unless `check_space` and it is all
    /// whitespace; start again.
    fn flush(s: *Sax, check_space: bool) !void {
        const b = s.buf.items;
        if (b.len == 0) return;
        const keep = !check_space or for (b) |c| {
            if (c > 0x20) break true;
        } else false;
        if (keep) {
            if (s.hash) |h| h.update(b);
            if (s.text) |t| try t.appendSlice(s.gpa, b);
        }
        s.buf.clearRetainingCapacity();
    }
};

const testing = std.testing;

fn expectCanonical(want: []const u8, xml: []const u8) !void {
    const got = try canonical(testing.allocator, &.{xml});
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "SHA-1 in base64" {
    var digest: [Sha1.digest_length]u8 = undefined;
    Sha1.hash("abc", &digest, .{});
    try testing.expectEqualStrings("qZk+NkcGgWq6PiVxeFDCbJzQ2J0=", &encode(digest));
    // The canonical text of <a>abc</a> is itself (hashlib's SHA-1).
    try testing.expectEqualStrings("AgQyN4DX3NGPhXG5E0ND6p6gZws=", &try compute(testing.allocator, &.{"<a>abc</a>"}));
}

test "the canonical text" {
    // Attributes: double quotes, one space, &quot; and &apos; decoded.
    try expectCanonical("<a x=\"1\" y=\"p\"q&amp;r's&#10;\">t</a>", "<a  x='1'\n y = \"p&quot;q&amp;r&apos;s&#10;\"  >t</a >");
    // Text: entities as in attributes.
    try expectCanonical("<a>1 &amp; 2 &lt; 3 &gt; &#x41; \"q\" 'r' &unknown;</a>", "<a>1 &amp; 2 &lt; 3 &gt; &#x41; &quot;q&quot; &apos;r&apos; &unknown;</a>");
    // Whitespace before a start tag is left out, before an end tag kept.
    try expectCanonical("<a><b>x</b><c> </c>\n</a>", "<a>\n  <b>x</b>\n  <c> </c>\n</a>");
    try expectCanonical("<a> x <b></b></a>", "<a> x <b/></a>");
    // Empty elements.
    try expectCanonical("<a><b></b><c x=\"1\"></c></a>", "<a><b/><c x=\"1\" /></a>");
    // CDATA sections (brackets inside are paired), comments, instructions.
    try expectCanonical("<a><![CDATA[if (a > b) [x] = 1]]></a>", "<a><![CDATA[if (a > b) [x] = 1]]></a>");
    try expectCanonical("<a>\n<!-- c - d --></a>", "<a>\n<!-- c - d --></a>");
    try expectCanonical("<a><?pi data  here?><?q ?><?r v=\"1\" ?></a>", "<a>\n<?pi  data  here?><?q?>\n<?r v='1'?></a>");
    // The XML declaration is an instruction; the DOCTYPE and text outside
    // the element are left out.
    try expectCanonical("<?xml version=\"1.0\" encoding=\"UTF-8\" ?><a></a>", "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE a [<!ENTITY e \"x>\">]>\n<a/>\ntail");
    // PDFium's quirks: an apostrophe in a CDATA section hides what follows
    // up to the next one (here, the rest of the packet).
    try expectCanonical("<a>", "<a><![CDATA[it's]]><c/></a>");
    try expectCanonical("<a><b><![CDATA[it's]]></b></a>", "<a><b><![CDATA[it's]]></b><c/>'s]]></b></a>");
    // Empty input, and input cut short.
    try expectCanonical("", "");
    try expectCanonical("<a>", "<a><b x=\"1");
}

test "the template and datasets packets of an XDP" {
    const xdp = "\xEF\xBB\xBF<?xml version=\"1.0\"?>\n<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\"><!-- <template> -->\n" ++
        "<config><template/></config>\n<template a=\"x>y\"><subform><![CDATA[</template>]]></subform></template>\n" ++
        "<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data/></xfa:datasets>\n<datasets/></xdp:xdp>";
    const p = packets(xdp).?;
    try testing.expectEqualStrings("<template a=\"x>y\"><subform><![CDATA[</template>]]></subform></template>", p.template);
    try testing.expectEqualStrings("<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data/></xfa:datasets>", p.datasets);
    // An empty element is a packet too; without either, there is none.
    try testing.expectEqualStrings("<datasets/>", packets("<x><template/><datasets/></x>").?.datasets);
    try testing.expect(packets("<x><template/></x>") == null);
    try testing.expect(packets("<x><template><a></template>") == null);
    try testing.expect(packets("<x><y><template/><datasets/></y></x>") == null);
}

const sample_xdp =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<xdp:xdp xmlns:xdp="http://ns.adobe.com/xdp/">
    \\<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?templateDesigner Hyphenation excludeAllCaps:1?>
    \\  <subform name="form1" restoreState="auto">
    \\    <field name="A" w="1in"><caption><value><text>Say &quot;hi&quot; &amp; go</text></value></caption></field>
    \\    <!-- a note -->
    \\  </subform>
    \\</template>
    \\<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
    \\  <xfa:data><form1><A>x &lt; y</A></form1></xfa:data>
    \\</xfa:datasets>
    \\<form checksum="kept out" xmlns="http://www.xfa.org/schema/xfa-form/3.3/"/>
    \\</xdp:xdp>
;

test "a checksum computed independently" {
    // Python's hashlib over the canonical text written out by hand.
    const xdp = sample_xdp;
    const want = "<template xmlns=\"http://www.xfa.org/schema/xfa-template/3.3/\"><?templateDesigner Hyphenation excludeAllCaps:1?>" ++
        "<subform name=\"form1\" restoreState=\"auto\"><field name=\"A\" w=\"1in\"><caption><value><text>Say \"hi\" &amp; go</text></value></caption></field>" ++
        "\n    <!-- a note -->\n  </subform>\n</template>" ++
        "<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data><form1><A>x &lt; y</A></form1></xfa:data>\n</xfa:datasets>";
    const p = packets(xdp).?;
    const text = try canonical(testing.allocator, &.{ p.template, p.datasets });
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(want, text);
    const sum = (try ofXdp(testing.allocator, xdp)).?;
    try testing.expectEqualStrings("KCyVul+Ew3/fvPfTEDQsPkVkJU8=", &sum);
    try testing.expect(try matches(testing.allocator, &sum, xdp));
    try testing.expect(!try matches(testing.allocator, sum[0..27], xdp));
    // Whitespace before a start tag does not count; the data does.
    const spaced = try std.mem.replaceOwned(u8, testing.allocator, xdp, "  <subform", "\n\t  <subform");
    defer testing.allocator.free(spaced);
    try testing.expect(try matches(testing.allocator, &sum, spaced));
    const changed = try std.mem.replaceOwned(u8, testing.allocator, xdp, "x &lt; y", "x &lt; z");
    defer testing.allocator.free(changed);
    try testing.expect(!try matches(testing.allocator, &sum, changed));
}

/// `utf8` in UTF-16 with a byte order mark (test inputs).
fn testUtf16(a: Allocator, utf8: []const u8, be: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var units: std.ArrayList(u16) = .empty;
    defer units.deinit(a);
    try units.append(a, 0xFEFF);
    var it = (try std.unicode.Utf8View.init(utf8)).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x10000) try units.append(a, @intCast(cp)) else try units.appendSlice(a, &.{ @intCast(0xD800 + ((cp - 0x10000) >> 10)), @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF)) });
    }
    for (units.items) |u| try out.appendSlice(a, if (be) &.{ @intCast(u >> 8), @intCast(u & 0xFF) } else &.{ @intCast(u & 0xFF), @intCast(u >> 8) });
    return out.toOwnedSlice(a);
}

fn offsetIn(whole: []const u8, part: []const u8) usize {
    return @intFromPtr(part.ptr) - @intFromPtr(whole.ptr);
}

test "UTF-16: the bytes PDFium reads, and their checksum" {
    // Offsets and checksums from Python: a port of PDFium's XML parser
    // positions and of its SAX reader and checksum handler, written from
    // the C++ (not from this file).
    const a = testing.allocator;
    for ([_]bool{ false, true }) |be| {
        const x = try testUtf16(a, sample_xdp, be);
        defer a.free(x);
        try testing.expect(isUtf16(x));
        const p = (try utf16Packets(a, x)).?;
        // About half the packets' offsets: the first half of the template,
        // and none of the data.
        try testing.expectEqual(@as(usize, 88), offsetIn(x, p.template));
        try testing.expectEqual(@as(usize, 312), p.template.len);
        try testing.expectEqual(@as(usize, 401), offsetIn(x, p.datasets));
        try testing.expectEqual(@as(usize, 136), p.datasets.len);
        const sum = (try ofXdp(a, x)).?;
        try testing.expectEqualStrings("YfhwOj69AKqoY/LgmXDzF7ZuSl8=", &sum);
        try testing.expect(try matches(a, &sum, x));
        // So, as in PDFium, changing the data keeps the checksum.
        const edited = try std.mem.replaceOwned(u8, a, sample_xdp, "x &lt; y", "x &lt; z");
        defer a.free(edited);
        const changed = try testUtf16(a, edited, be);
        defer a.free(changed);
        try testing.expect(try matches(a, &sum, changed));
    }
    // Past one buffer of the parser (32K characters), with characters of
    // two and three UTF-8 bytes.
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(a);
    try big.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-16\"?>\n<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\">\n<config><note>");
    for (0..1500) |_| try big.appendSlice(a, "Zürich 東京 ");
    try big.appendSlice(a, "</note></config>\n<template xmlns=\"http://www.xfa.org/schema/xfa-template/3.3/\"><subform name=\"form1\"><field name=\"A\"/></subform></template>\n" ++
        "<xfa:datasets xmlns:xfa=\"http://www.xfa.org/schema/xfa-data/1.0/\"><xfa:data><form1><A>");
    for (0..20000) |_| try big.appendSlice(a, "é");
    try big.appendSlice(a, "</A></form1></xfa:data></xfa:datasets>\n</xdp:xdp>");
    const x = try testUtf16(a, big.items, false);
    defer a.free(x);
    try testing.expectEqual(@as(usize, 70754), x.len);
    const p = (try utf16Packets(a, x)).?;
    try testing.expectEqual(@as(usize, 22620), offsetIn(x, p.template));
    try testing.expectEqual(@as(usize, 122), p.template.len);
    try testing.expectEqual(@as(usize, 22743), offsetIn(x, p.datasets));
    try testing.expectEqual(@as(usize, 47951), p.datasets.len);
    try testing.expectEqualStrings("wdeyvvb2+cATe5fd5+1BdBTiWGg=", &((try ofXdp(a, x)).?));
    // What UpdateChecksum reads of a range: nothing from past the end
    // (or before the start), the rest of the file for a size of 0 or -1,
    // a length past the end cut, nothing when the end wraps around.
    try testing.expectEqual(@as(usize, 0), pdfiumRead("abc", 3, 1).len);
    try testing.expectEqualStrings("bc", pdfiumRead("abc", 1, 0));
    try testing.expectEqualStrings("bc", pdfiumRead("abc", 1, 9));
    try testing.expectEqual(@as(usize, 0), pdfiumRead("abc", -1, 2).len);
    try testing.expectEqualStrings("bc", pdfiumRead("abc", 1, -1));
    try testing.expectEqual(@as(usize, 0), pdfiumRead("abc", 2, -2).len);
}

test "hostile input" {
    // Every prefix of markup full of special cases, and random bytes:
    // nothing fails, and the work stays linear.
    const sample = "<?xml v='1'?><!DOCTYPE x [<!ENTITY e '>'>]><a b='&amp;&quot;' c=d e>&apos;<![CDATA[x'y\"z(]]>" ++
        "<!-- - -- ---><?p a b?c?><a/b/><//a></ a><?q='?><x &a=1;/></a>&;&#;&a&b;";
    for (0..sample.len + 1) |n| {
        _ = try compute(testing.allocator, &.{ sample[0..n], sample[n..] });
        _ = packets(sample[0..n]);
    }
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var buf: [512]u8 = undefined;
    const alphabet = "<>/?!-[]()'\"&;=# \nax:";
    for (0..300) |_| {
        const n = r.uintLessThan(usize, buf.len);
        for (buf[0..n]) |*c| c.* = if (r.boolean()) alphabet[r.uintLessThan(usize, alphabet.len)] else r.int(u8);
        _ = try compute(testing.allocator, &.{ buf[0..n], buf[0 .. n / 2] });
        _ = packets(buf[0..n]);
        // The same bytes read as UTF-16.
        if (n >= 2) {
            buf[0] = 0xFF;
            buf[1] = 0xFE;
            _ = try ofXdp(testing.allocator, buf[0..n]);
        }
    }
}
