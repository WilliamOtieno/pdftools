//! PDF "text strings" (ISO 32000 7.9.2.2): either PDFDocEncoding,
//! UTF-16BE with a BOM, or (PDF 2.0) UTF-8 with a BOM.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Unicode code points for PDFDocEncoding bytes that differ from Latin-1.
/// 0 means "undefined"; we pass those through as the Latin-1 code point.
const pdfdoc_low = [8]u21{ 0x02D8, 0x02C7, 0x02C6, 0x02D9, 0x02DD, 0x02DB, 0x02DA, 0x02DC }; // 0x18..0x1F
const pdfdoc_high = [33]u21{ // 0x80..0xA0
    0x2022, 0x2020, 0x2021, 0x2026, 0x2014, 0x2013, 0x0192, 0x2044,
    0x2039, 0x203A, 0x2212, 0x2030, 0x201E, 0x201C, 0x201D, 0x2018,
    0x2019, 0x201A, 0x2122, 0xFB01, 0xFB02, 0x0141, 0x0152, 0x0160,
    0x0178, 0x017D, 0x0131, 0x0142, 0x0153, 0x0161, 0x017E, 0x0000,
    0x20AC,
};

pub fn pdfDocToCodepoint(b: u8) u21 {
    if (b >= 0x18 and b <= 0x1F) return pdfdoc_low[b - 0x18];
    if (b >= 0x80 and b <= 0xA0) {
        const cp = pdfdoc_high[b - 0x80];
        return if (cp == 0) b else cp;
    }
    return b;
}

pub fn codepointToPdfDoc(cp: u21) ?u8 {
    if (cp < 0x18 or (cp >= 0x20 and cp < 0x7F)) return @intCast(cp);
    if (cp >= 0xA1 and cp <= 0xFF) return @intCast(cp);
    if (cp == 0x7F) return null;
    for (pdfdoc_low, 0..) |c, i| if (c == cp) return @intCast(0x18 + i);
    for (pdfdoc_high, 0..) |c, i| if (c != 0 and c == cp) return @intCast(0x80 + i);
    return null;
}

pub fn isUtf16(bytes: []const u8) bool {
    return bytes.len >= 2 and bytes[0] == 0xFE and bytes[1] == 0xFF;
}

/// Decode a PDF text string to UTF-8.
pub fn toUtf8(alloc: Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (isUtf16(bytes)) {
        var i: usize = 2;
        while (i + 1 < bytes.len) {
            var cu: u21 = (@as(u21, bytes[i]) << 8) | bytes[i + 1];
            i += 2;
            if (cu >= 0xD800 and cu <= 0xDBFF and i + 1 < bytes.len) {
                const lo: u21 = (@as(u21, bytes[i]) << 8) | bytes[i + 1];
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    cu = 0x10000 + ((cu - 0xD800) << 10) + (lo - 0xDC00);
                    i += 2;
                }
            }
            // Embedded language escape sequences start with U+001B; drop them.
            if (cu == 0x1B) {
                while (i + 1 < bytes.len) {
                    const c = (@as(u21, bytes[i]) << 8) | bytes[i + 1];
                    i += 2;
                    if (c == 0x1B) break;
                }
                continue;
            }
            if (cu >= 0xD800 and cu <= 0xDFFF) cu = 0xFFFD;
            try appendCodepoint(alloc, &out, cu);
        }
        return out.toOwnedSlice(alloc);
    }
    if (bytes.len >= 3 and bytes[0] == 0xEF and bytes[1] == 0xBB and bytes[2] == 0xBF) {
        try out.appendSlice(alloc, bytes[3..]);
        return out.toOwnedSlice(alloc);
    }
    for (bytes) |b| try appendCodepoint(alloc, &out, pdfDocToCodepoint(b));
    return out.toOwnedSlice(alloc);
}

fn appendCodepoint(alloc: Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch std.unicode.utf8Encode(0xFFFD, &buf) catch unreachable;
    try out.appendSlice(alloc, buf[0..n]);
}

/// Encode UTF-8 as a PDF text string: PDFDocEncoding when possible,
/// UTF-16BE with BOM otherwise. Invalid UTF-8 is treated as Latin-1.
pub fn fromUtf8(alloc: Allocator, utf8: []const u8) ![]u8 {
    var simple: std.ArrayList(u8) = .empty;
    defer simple.deinit(alloc);
    const view = std.unicode.Utf8View.init(utf8) catch {
        return alloc.dupe(u8, utf8);
    };
    var it = view.iterator();
    var ok = true;
    while (it.nextCodepoint()) |cp| {
        if (codepointToPdfDoc(cp)) |b| {
            try simple.append(alloc, b);
        } else {
            ok = false;
            break;
        }
    }
    if (ok) return simple.toOwnedSlice(alloc);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &.{ 0xFE, 0xFF });
    it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            const hi: u16 = @intCast(0xD800 + (v >> 10));
            const lo: u16 = @intCast(0xDC00 + (v & 0x3FF));
            try out.appendSlice(alloc, &.{ @intCast(hi >> 8), @intCast(hi & 0xFF), @intCast(lo >> 8), @intCast(lo & 0xFF) });
        } else {
            try out.appendSlice(alloc, &.{ @intCast(cp >> 8), @intCast(cp & 0xFF) });
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Encode UTF-8 as UTF-16BE with a BOM, unconditionally.
pub fn utf16beWithBom(alloc: Allocator, utf8: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &.{ 0xFE, 0xFF });
    const view = std.unicode.Utf8View.init(utf8) catch {
        for (utf8) |b| try out.appendSlice(alloc, &.{ 0, b });
        return out.toOwnedSlice(alloc);
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            const hi: u16 = @intCast(0xD800 + (v >> 10));
            const lo: u16 = @intCast(0xDC00 + (v & 0x3FF));
            try out.appendSlice(alloc, &.{ @intCast(hi >> 8), @intCast(hi & 0xFF), @intCast(lo >> 8), @intCast(lo & 0xFF) });
        } else {
            try out.appendSlice(alloc, &.{ @intCast(cp >> 8), @intCast(cp & 0xFF) });
        }
    }
    return out.toOwnedSlice(alloc);
}

test "text string round trip" {
    const a = std.testing.allocator;
    const enc = try fromUtf8(a, "Hello – “world”");
    defer a.free(enc);
    try std.testing.expect(!isUtf16(enc)); // en dash and curly quotes exist in PDFDocEncoding
    const dec = try toUtf8(a, enc);
    defer a.free(dec);
    try std.testing.expectEqualStrings("Hello – “world”", dec);

    const enc2 = try fromUtf8(a, "日本語 😀");
    defer a.free(enc2);
    try std.testing.expect(isUtf16(enc2));
    const dec2 = try toUtf8(a, enc2);
    defer a.free(dec2);
    try std.testing.expectEqualStrings("日本語 😀", dec2);
}
