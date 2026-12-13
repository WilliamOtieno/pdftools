//! ASN.1 for the signature code: a bounds-checked reader for DER (and the
//! BER indefinite lengths some PDF signers still write), an encoder, object
//! identifiers, ASN.1 times and PEM armour.
//!
//! Everything read here comes from untrusted files, so every length is
//! checked against its enclosing element; nothing is asserted.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{InvalidDer};

/// Identifier octets of the universal types used by X.509 and CMS.
pub const tag = struct {
    pub const boolean: u8 = 0x01;
    pub const integer: u8 = 0x02;
    pub const bit_string: u8 = 0x03;
    pub const octet_string: u8 = 0x04;
    pub const null_: u8 = 0x05;
    pub const oid: u8 = 0x06;
    pub const enumerated: u8 = 0x0A;
    pub const utf8_string: u8 = 0x0C;
    pub const printable_string: u8 = 0x13;
    pub const t61_string: u8 = 0x14;
    pub const ia5_string: u8 = 0x16;
    pub const utc_time: u8 = 0x17;
    pub const generalized_time: u8 = 0x18;
    pub const universal_string: u8 = 0x1C;
    pub const bmp_string: u8 = 0x1E;
    pub const sequence: u8 = 0x30;
    pub const set: u8 = 0x31;

    /// Context-specific tag [n], primitive or constructed.
    pub fn context(n: u5, constructed: bool) u8 {
        return 0x80 | @as(u8, if (constructed) 0x20 else 0) | n;
    }
};

/// One TLV element.
pub const Element = struct {
    /// Identifier octet. High tag numbers (>= 31) are rejected when reading.
    tag: u8,
    /// Contents octets (for an indefinite length: up to the end-of-contents).
    body: []const u8,
    /// The whole encoding: identifier, length and contents.
    raw: []const u8,

    pub fn constructed(e: Element) bool {
        return e.tag & 0x20 != 0;
    }

    /// A reader over the contents of a constructed element.
    pub fn reader(e: Element) Reader {
        return .{ .bytes = e.body };
    }

    /// The first element inside, which must have identifier `t`.
    pub fn child(e: Element, t: u8) Error!Element {
        var r = e.reader();
        return r.expect(t);
    }

    /// Value of a BIT STRING without unused bits.
    pub fn bitString(e: Element) Error![]const u8 {
        if (e.tag != tag.bit_string or e.body.len == 0 or e.body[0] != 0) return error.InvalidDer;
        return e.body[1..];
    }

    /// Value of an OCTET STRING. Constructed (BER) octet strings are
    /// joined into `a` memory.
    pub fn octets(e: Element, a: Allocator) (Error || Allocator.Error)![]const u8 {
        return e.octetsDepth(a, 0);
    }

    fn octetsDepth(e: Element, a: Allocator, depth: usize) (Error || Allocator.Error)![]const u8 {
        if (e.tag == tag.octet_string) return e.body;
        if (e.tag != tag.octet_string | 0x20) return error.InvalidDer;
        // Segments nest a level or two in practice; deeper nesting only
        // serves to overflow the stack.
        if (depth >= 8) return error.InvalidDer;
        var out: std.ArrayList(u8) = .empty;
        var r = e.reader();
        while (!r.atEnd()) try out.appendSlice(a, try (try r.next()).octetsDepth(a, depth + 1));
        return out.items;
    }

    /// INTEGER contents as an unsigned big-endian magnitude (leading zero
    /// octets removed). Negative values are rejected.
    pub fn unsignedInt(e: Element) Error![]const u8 {
        if (e.tag != tag.integer or e.body.len == 0 or e.body[0] & 0x80 != 0) return error.InvalidDer;
        var b = e.body;
        while (b.len > 1 and b[0] == 0) b = b[1..];
        return b;
    }

    /// A small INTEGER.
    pub fn smallInt(e: Element) Error!i64 {
        if (e.tag != tag.integer or e.body.len == 0 or e.body.len > 8) return error.InvalidDer;
        var v: i64 = if (e.body[0] & 0x80 != 0) -1 else 0;
        for (e.body) |b| v = (v << 8) | b;
        return v;
    }

    pub fn isOid(e: Element, oid_body: []const u8) bool {
        return e.tag == tag.oid and std.mem.eql(u8, e.body, oid_body);
    }
};

const max_depth = 48;

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn init(bytes: []const u8) Reader {
        return .{ .bytes = bytes };
    }

    pub fn atEnd(r: *const Reader) bool {
        return r.pos >= r.bytes.len;
    }

    pub fn peekTag(r: *const Reader) ?u8 {
        return if (r.pos < r.bytes.len) r.bytes[r.pos] else null;
    }

    pub fn next(r: *Reader) Error!Element {
        const e = try parseAt(r.bytes, r.pos, 0);
        r.pos += e.raw.len;
        return e;
    }

    /// The next element, which must have identifier `t`.
    pub fn expect(r: *Reader, t: u8) Error!Element {
        if (r.peekTag() != t) return error.InvalidDer;
        return r.next();
    }

    /// The next element if it has identifier `t`.
    pub fn optional(r: *Reader, t: u8) Error!?Element {
        if (r.peekTag() != t) return null;
        return try r.next();
    }
};

/// Parse the element at `bytes[pos..]`.
fn parseAt(bytes: []const u8, pos: usize, depth: usize) Error!Element {
    if (depth > max_depth) return error.InvalidDer;
    if (pos + 2 > bytes.len) return error.InvalidDer;
    const t = bytes[pos];
    if (t & 0x1F == 0x1F) return error.InvalidDer;
    var i = pos + 1;
    const l0 = bytes[i];
    i += 1;
    if (l0 == 0x80) {
        // BER indefinite length: constructed contents up to 00 00.
        if (t & 0x20 == 0) return error.InvalidDer;
        const start = i;
        while (true) {
            if (i + 2 > bytes.len) return error.InvalidDer;
            if (bytes[i] == 0 and bytes[i + 1] == 0) break;
            const child = try parseAt(bytes, i, depth + 1);
            i += child.raw.len;
        }
        return .{ .tag = t, .body = bytes[start..i], .raw = bytes[pos .. i + 2] };
    }
    var len: usize = l0;
    if (l0 & 0x80 != 0) {
        const n = l0 & 0x7F;
        if (n == 0 or n > 4 or i + n > bytes.len) return error.InvalidDer;
        len = 0;
        for (bytes[i .. i + n]) |b| len = (len << 8) | b;
        i += n;
    }
    if (len > bytes.len - i) return error.InvalidDer;
    return .{ .tag = t, .body = bytes[i .. i + len], .raw = bytes[pos .. i + len] };
}

/// Parse one element that starts at the beginning of `bytes`; trailing
/// bytes (the zero padding of a PDF /Contents string) are ignored.
pub fn parse(bytes: []const u8) Error!Element {
    return parseAt(bytes, 0, 0);
}

// Object identifiers

/// DER contents of an object identifier given in dotted form.
pub fn oid(comptime dotted: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(20000);
        var arcs: [32]u64 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, dotted, '.');
        while (it.next()) |part| : (n += 1) arcs[n] = std.fmt.parseInt(u64, part, 10) catch unreachable;
        var out: [64]u8 = undefined;
        var len: usize = 0;
        const first = arcs[0] * 40 + arcs[1];
        for ([_]u64{first} ++ arcs[2..n].*) |arc| {
            var tmp: [10]u8 = undefined;
            var k: usize = 0;
            var v = arc;
            while (true) {
                tmp[k] = @intCast(v & 0x7F);
                k += 1;
                v >>= 7;
                if (v == 0) break;
            }
            while (k > 0) {
                k -= 1;
                out[len] = tmp[k] | (if (k > 0) 0x80 else 0);
                len += 1;
            }
        }
        const final = out[0..len].*;
        break :blk &final;
    };
}

/// Dotted form of an object identifier, for messages.
pub fn formatOid(a: Allocator, body: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var v: u64 = 0;
    var first = true;
    for (body) |b| {
        if (v > (std.math.maxInt(u64) >> 7)) return "?";
        v = (v << 7) | (b & 0x7F);
        if (b & 0x80 != 0) continue;
        if (first) {
            const x: u64 = if (v < 80) v / 40 else 2;
            try out.print(a, "{d}.{d}", .{ x, v - x * 40 });
            first = false;
        } else try out.print(a, ".{d}", .{v});
        v = 0;
    }
    return out.items;
}

// Times

/// Seconds since the Unix epoch of a UTCTime or GeneralizedTime. Accepts
/// the forms DER prescribes ("YYMMDDHHMMSSZ", "YYYYMMDDHHMMSS[.f]Z") and,
/// leniently, a "+hhmm"/"-hhmm" offset instead of "Z".
pub fn parseTime(e: Element) Error!i64 {
    const s = e.body;
    var i: usize = 0;
    var year: i64 = undefined;
    switch (e.tag) {
        tag.utc_time => {
            const yy = try digits(s, &i, 2);
            year = if (yy < 50) 2000 + yy else 1900 + yy;
        },
        tag.generalized_time => year = try digits(s, &i, 4),
        else => return error.InvalidDer,
    }
    const month = try digits(s, &i, 2);
    const day = try digits(s, &i, 2);
    const hour = try digits(s, &i, 2);
    const minute = try digits(s, &i, 2);
    var second: i64 = 0;
    if (i < s.len and std.ascii.isDigit(s[i])) second = try digits(s, &i, 2);
    if (i < s.len and (s[i] == '.' or s[i] == ',')) {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    }
    var offset: i64 = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        const sign: i64 = if (s[i] == '-') -1 else 1;
        i += 1;
        const oh = try digits(s, &i, 2);
        const om = try digits(s, &i, 2);
        offset = sign * (oh * 3600 + om * 60);
    } else if (i < s.len and s[i] == 'Z') {
        i += 1;
    }
    if (i != s.len) return error.InvalidDer;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return error.InvalidDer;
    return unixTime(year, @intCast(month), @intCast(day), hour, minute, second) - offset;
}

fn digits(s: []const u8, i: *usize, n: usize) Error!i64 {
    if (i.* + n > s.len) return error.InvalidDer;
    var v: i64 = 0;
    for (s[i.* .. i.* + n]) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidDer;
        v = v * 10 + (c - '0');
    }
    i.* += n;
    return v;
}

/// Unix time of a UTC calendar date (proleptic Gregorian).
pub fn unixTime(year: i64, month: u8, day: u8, hour: i64, minute: i64, second: i64) i64 {
    // Days from civil, after Howard Hinnant.
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return days * 86400 + hour * 3600 + minute * 60 + second;
}

/// A GeneralizedTime ("YYYYMMDDHHMMSSZ") element.
pub fn encodeTime(a: Allocator, t: i64) Allocator.Error![]u8 {
    const s = try formatTime(a, t); // "YYYY-MM-DD HH:MM:SS UTC"
    var digits_buf: [14]u8 = undefined;
    var n: usize = 0;
    for (s[0..19]) |c| if (std.ascii.isDigit(c)) {
        digits_buf[n] = c;
        n += 1;
    };
    return encode(a, tag.generalized_time, &.{ digits_buf[0..n], "Z" });
}

/// "YYYY-MM-DD HH:MM:SS UTC".
pub fn formatTime(a: Allocator, t: i64) Allocator.Error![]const u8 {
    const days = @divFloor(t, 86400);
    const secs: u64 = @intCast(t - days * 86400);
    // Civil from days.
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{
        @as(u64, @intCast(@max(y, 0))), @as(u64, @intCast(m)), @as(u64, @intCast(d)), secs / 3600, secs / 60 % 60, secs % 60,
    });
}

// Encoding

/// Encode one element: identifier `t`, then the concatenation of `parts`.
pub fn encode(a: Allocator, t: u8, parts: []const []const u8) Allocator.Error![]u8 {
    var len: usize = 0;
    for (parts) |p| len += p.len;
    var hdr: [6]u8 = undefined;
    const h = header(&hdr, t, len);
    const out = try a.alloc(u8, h.len + len);
    @memcpy(out[0..h.len], h);
    var i = h.len;
    for (parts) |p| {
        @memcpy(out[i .. i + p.len], p);
        i += p.len;
    }
    return out;
}

/// Identifier and definite length octets.
pub fn header(buf: *[6]u8, t: u8, len: usize) []const u8 {
    buf[0] = t;
    if (len < 0x80) {
        buf[1] = @intCast(len);
        return buf[0..2];
    }
    var n: u8 = 0;
    var v = len;
    while (v > 0) : (v >>= 8) n += 1;
    buf[1] = 0x80 | n;
    var k: u8 = 0;
    while (k < n) : (k += 1) buf[2 + k] = @truncate(len >> @intCast(8 * (n - 1 - k)));
    return buf[0 .. 2 + n];
}

/// An INTEGER from an unsigned big-endian magnitude.
pub fn encodeUnsigned(a: Allocator, magnitude: []const u8) Allocator.Error![]u8 {
    var m = magnitude;
    while (m.len > 1 and m[0] == 0) m = m[1..];
    if (m.len == 0) return encode(a, tag.integer, &.{"\x00"});
    if (m[0] & 0x80 != 0) return encode(a, tag.integer, &.{ "\x00", m });
    return encode(a, tag.integer, &.{m});
}

pub fn encodeOid(a: Allocator, body: []const u8) Allocator.Error![]u8 {
    return encode(a, tag.oid, &.{body});
}

/// A SET OF with its elements in DER order (sorted by their encodings).
pub fn encodeSetOf(a: Allocator, t: u8, items: [][]const u8) Allocator.Error![]u8 {
    std.mem.sort([]const u8, items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return encode(a, t, items);
}

// PEM

pub const PemBlock = struct {
    /// The word(s) after "BEGIN", e.g. "CERTIFICATE" or "PRIVATE KEY".
    label: []const u8,
    der: []const u8,
    /// RFC 1421 headers before the base64 ("Proc-Type: 4,ENCRYPTED" and
    /// "DEK-Info: ..." of a traditional encrypted key), or empty.
    headers: []const u8 = "",
};

/// The PEM blocks of `text`. Input that is not PEM but starts like a DER
/// SEQUENCE is returned as one block with an empty label.
pub fn pemBlocks(a: Allocator, text: []const u8) (Error || Allocator.Error)![]PemBlock {
    var out: std.ArrayList(PemBlock) = .empty;
    const begin = "-----BEGIN ";
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, begin)) |b| {
        const label_start = b + begin.len;
        const label_end = std.mem.indexOfPos(u8, text, label_start, "-----") orelse return error.InvalidDer;
        const label = text[label_start..label_end];
        const body_start = label_end + 5;
        const end_marker = try std.fmt.allocPrint(a, "-----END {s}-----", .{label});
        const body_end = std.mem.indexOfPos(u8, text, body_start, end_marker) orelse return error.InvalidDer;
        pos = body_end + end_marker.len;
        // Skip RFC 1421 headers ("Proc-Type: ...") of legacy encrypted keys.
        var body = text[body_start..body_end];
        var headers: []const u8 = "";
        if (std.mem.indexOf(u8, body, ":") != null) {
            if (std.mem.indexOf(u8, body, "\n\n") orelse std.mem.indexOf(u8, body, "\r\n\r\n")) |blank| {
                headers = body[0..blank];
                body = body[blank..];
            }
        }
        const dec = std.base64.standard.decoderWithIgnore(" \t\r\n");
        const buf = try a.alloc(u8, body.len);
        const n = dec.decode(buf, body) catch return error.InvalidDer;
        try out.append(a, .{ .label = label, .der = buf[0..n], .headers = headers });
    }
    if (out.items.len == 0 and text.len > 2 and text[0] == tag.sequence) {
        try out.append(a, .{ .label = "", .der = text });
    }
    return out.items;
}

test "read DER and BER" {
    const t = std.testing;
    // SEQUENCE { INTEGER 5, OCTET STRING "ab" }
    const der = [_]u8{ 0x30, 0x07, 0x02, 0x01, 0x05, 0x04, 0x02, 'a', 'b' };
    const e = try parse(&der);
    try t.expectEqual(tag.sequence, e.tag);
    var r = e.reader();
    try t.expectEqual(@as(i64, 5), try (try r.expect(tag.integer)).smallInt());
    try t.expectEqualStrings("ab", (try r.expect(tag.octet_string)).body);
    try t.expect(r.atEnd());
    // Lengths beyond the input are rejected, not trusted.
    try t.expectError(error.InvalidDer, parse(&[_]u8{ 0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF, 0 }));
    try t.expectError(error.InvalidDer, parse(&[_]u8{ 0x30, 0x05, 0x02 }));
    try t.expectError(error.InvalidDer, parse(&[_]u8{0x30}));
    // Indefinite length with a constructed OCTET STRING inside.
    const ber = [_]u8{ 0x30, 0x80, 0x24, 0x80, 0x04, 0x01, 'x', 0x04, 0x01, 'y', 0x00, 0x00, 0x00, 0x00, 0xAA };
    const b = try parse(&ber);
    try t.expectEqual(@as(usize, 14), b.raw.len);
    var br = b.reader();
    const os = try br.next();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("xy", try os.octets(arena.allocator()));
    // Deeply nested constructed OCTET STRINGs (definite lengths) are
    // rejected instead of recursing once per level.
    const levels = 100_000;
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(t.allocator);
    var len: usize = 3;
    try deep.appendSlice(t.allocator, &.{ 'z', 0x01, 0x04 }); // OCTET STRING "z", reversed
    for (0..levels) |_| {
        // Prepend 0x24 with a long-form length (built back to front).
        var hdr: [6]u8 = .{ 0x24, 0x84, 0, 0, 0, 0 };
        std.mem.writeInt(u32, hdr[2..6], @intCast(len), .big);
        std.mem.reverse(u8, &hdr);
        try deep.appendSlice(t.allocator, &hdr);
        len += 6;
    }
    std.mem.reverse(u8, deep.items);
    const d = try parse(deep.items);
    try t.expectError(error.InvalidDer, d.octets(arena.allocator()));
}

test "encode and object identifiers" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualSlices(u8, &.{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02 }, oid("1.2.840.113549.1.7.2"));
    try t.expectEqualStrings("1.2.840.113549.1.7.2", try formatOid(a, oid("1.2.840.113549.1.7.2")));
    try t.expectEqualStrings("2.16.840.1.101.3.4.2.1", try formatOid(a, oid("2.16.840.1.101.3.4.2.1")));
    const long = try a.alloc(u8, 300);
    @memset(long, 7);
    const enc = try encode(a, tag.octet_string, &.{long});
    try t.expectEqualSlices(u8, &.{ 0x04, 0x82, 0x01, 0x2C }, enc[0..4]);
    try t.expectEqualSlices(u8, &.{ 0x02, 0x02, 0x00, 0x80 }, try encodeUnsigned(a, &.{ 0, 0, 0x80 }));
    var items = [_][]const u8{ "\x31\x01\x02", "\x31\x01\x01" };
    try t.expectEqualSlices(u8, "\x31\x06\x31\x01\x01\x31\x01\x02", try encodeSetOf(a, tag.set, &items));
}

test "times" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const utc: Element = .{ .tag = tag.utc_time, .body = "491231235959Z", .raw = "" };
    try t.expectEqual(@as(i64, 2524607999), try parseTime(utc));
    const gen: Element = .{ .tag = tag.generalized_time, .body = "20240229120000.25Z", .raw = "" };
    try t.expectEqual(@as(i64, 1709208000), try parseTime(gen));
    const off: Element = .{ .tag = tag.generalized_time, .body = "20240229140000+0200", .raw = "" };
    try t.expectEqual(@as(i64, 1709208000), try parseTime(off));
    try t.expectEqualStrings("2024-02-29 12:00:00 UTC", try formatTime(arena.allocator(), 1709208000));
    try t.expectEqualStrings("1970-01-01 00:00:00 UTC", try formatTime(arena.allocator(), 0));
    const enc = try encodeTime(arena.allocator(), 1709208000);
    try t.expectEqualStrings("20240229120000Z", enc[2..]);
    try t.expectEqual(@as(i64, 1709208000), try parseTime(try parse(enc)));
    const bad: Element = .{ .tag = tag.utc_time, .body = "49123123Z", .raw = "" };
    try t.expectError(error.InvalidDer, parseTime(bad));
}

test pemBlocks {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const text =
        \\-----BEGIN EC PARAMETERS-----
        \\BggqhkjOPQMBBw==
        \\-----END EC PARAMETERS-----
        \\junk
        \\-----BEGIN CERTIFICATE-----
        \\MAMCAQU=
        \\-----END CERTIFICATE-----
    ;
    const blocks = try pemBlocks(arena.allocator(), text);
    try t.expectEqual(@as(usize, 2), blocks.len);
    try t.expectEqualStrings("EC PARAMETERS", blocks[0].label);
    try t.expectEqualSlices(u8, oid("1.2.840.10045.3.1.7"), blocks[0].der[2..]);
    try t.expectEqualSlices(u8, &.{ 0x30, 0x03, 0x02, 0x01, 0x05 }, blocks[1].der);
}
