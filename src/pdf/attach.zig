//! Embedded files: document-level (/Names /EmbeddedFiles) and page-level
//! FileAttachment annotations (pdftk attach_files / unpack_files).

const std = @import("std");
const Allocator = std.mem.Allocator;
const obj = @import("object.zig");
const document = @import("document.zig");
const textstr = @import("textstr.zig");
const nametree = @import("nametree.zig");
const Document = document.Document;
const Object = obj.Object;
const Dict = obj.Dict;

pub const Error = document.Error;

/// `name` (from a document) as a plain file name to extract to: no
/// directory part, not "." or "..", and control characters (which could
/// drive a terminal when listed) replaced by '_', as is ':' on Windows
/// (drive letters, alternate data streams). Null when nothing is left.
pub fn safeFileName(alloc: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
    const base = std.fs.path.basename(name);
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return null;
    const windows = @import("builtin").os.tag == .windows;
    for (base) |c| {
        if (c < 0x20 or c == 0x7F or (windows and c == ':')) break;
    } else return base;
    const out = try alloc.dupe(u8, base);
    for (out) |*c| {
        if (c.* < 0x20 or c.* == 0x7F or (windows and c.* == ':')) c.* = '_';
    }
    return out;
}

test safeFileName {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("evil.txt", (try safeFileName(a, "../../evil.txt")).?);
    try std.testing.expectEqualStrings("abs.txt", (try safeFileName(a, "/tmp/abs.txt")).?);
    try std.testing.expect(try safeFileName(a, "..") == null);
    try std.testing.expect(try safeFileName(a, "a/.") == null);
    try std.testing.expect(try safeFileName(a, "") == null);
    const esc = (try safeFileName(a, "\x1b]0;x\x07.txt")).?;
    defer a.free(esc);
    try std.testing.expectEqualStrings("_]0;x_.txt", esc);
}

pub const Attachment = struct {
    name: []const u8,
    description: []const u8 = "",
    data: []const u8,
    /// Zero-based page for FileAttachment annotations; null = document-level.
    page: ?u32 = null,
};

/// All embedded files (decoded). Strings are allocated with `alloc` or
/// borrowed from the document.
pub fn list(doc: *Document, alloc: Allocator) Error![]Attachment {
    var out: std.ArrayList(Attachment) = .empty;
    const cat = try doc.catalog();
    if (try doc.getDict(cat, "Names")) |names| {
        if (try doc.getDict(names, "EmbeddedFiles")) |tree| {
            for (try nametree.flattenNames(doc, alloc, tree)) |e| {
                const fs = (try doc.resolveDict(e.value)) orelse continue;
                if (try fromFilespec(doc, alloc, fs, e.key, null)) |att| try out.append(alloc, att);
            }
        }
    }
    for (try doc.pages(), 0..) |_, i| {
        const pd = try doc.pageDict(i);
        const annots = (try doc.getArray(pd, "Annots")) orelse continue;
        for (annots.items) |item| {
            const ad = (try doc.resolveDict(item)) orelse continue;
            const st = ad.getName("Subtype") orelse continue;
            if (!std.mem.eql(u8, st, "FileAttachment")) continue;
            const fs = (try doc.getDict(ad, "FS")) orelse continue;
            if (try fromFilespec(doc, alloc, fs, "", @intCast(i))) |att| try out.append(alloc, att);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn fromFilespec(doc: *Document, alloc: Allocator, fs: *const Dict, fallback_name: []const u8, page: ?u32) Error!?Attachment {
    const ef = (try doc.getDict(fs, "EF")) orelse return null;
    const s = (try doc.getStream(ef, "UF")) orelse (try doc.getStream(ef, "F")) orelse return null;
    const data = doc.decodeStream(s) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var name: []const u8 = fallback_name;
    if (try doc.getString(fs, "UF")) |uf| {
        name = try textstr.toUtf8(alloc, uf);
    } else if (try doc.getString(fs, "F")) |f| {
        name = try textstr.toUtf8(alloc, f);
    } else if (fallback_name.len > 0) {
        name = try textstr.toUtf8(alloc, fallback_name);
    }
    const desc = if (try doc.getString(fs, "Desc")) |d| try textstr.toUtf8(alloc, d) else "";
    return .{ .name = std.fs.path.basename(name), .description = desc, .data = data, .page = page };
}

pub const AddOptions = struct {
    /// Attach to this zero-based page as a FileAttachment annotation.
    page: ?u32 = null,
    description: []const u8 = "",
};

/// Embed `data` under `name` (UTF-8 file name, path components stripped).
pub fn add(doc: *Document, name_in: []const u8, data: []const u8, opts: AddOptions) Error!void {
    const a = doc.allocator();
    const name = std.fs.path.basename(name_in);

    const sd = try Dict.create(a);
    try sd.put(a, "Type", .{ .name = "EmbeddedFile" });
    const params = try Dict.create(a);
    try params.put(a, "Size", Object.int(data.len));
    var md5: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(data, &md5, .{});
    try params.put(a, "CheckSum", .{ .string = .{ .bytes = try a.dupe(u8, &md5), .hex = true } });
    try sd.put(a, "Params", .{ .dict = params });
    const stream_ref = try doc.addStream(sd, try a.dupe(u8, data));

    const fs = try Dict.create(a);
    try fs.put(a, "Type", .{ .name = "Filespec" });
    try fs.put(a, "F", .{ .string = .{ .bytes = try asciiName(a, name) } });
    try fs.put(a, "UF", .{ .string = .{ .bytes = try textstr.utf16beWithBom(a, name) } });
    if (opts.description.len > 0) try fs.put(a, "Desc", .{ .string = .{ .bytes = try textstr.fromUtf8(a, opts.description) } });
    const ef = try Dict.create(a);
    try ef.put(a, "F", .{ .ref = stream_ref });
    try ef.put(a, "UF", .{ .ref = stream_ref });
    try fs.put(a, "EF", .{ .dict = ef });
    const fs_ref = try doc.add(.{ .dict = fs });

    if (opts.page) |p| {
        const pd = try doc.pageDict(p);
        const mb = try doc.pageCropBox(pd);
        const annot = try Dict.create(a);
        try annot.put(a, "Type", .{ .name = "Annot" });
        try annot.put(a, "Subtype", .{ .name = "FileAttachment" });
        // Small icon near the top-left corner, stacked for multiple files.
        const n_existing: f64 = @floatFromInt(if (try doc.getArray(pd, "Annots")) |arr| arr.items.len else 0);
        const y = mb[3] - 36 - 24 * @mod(n_existing, 20);
        try annot.put(a, "Rect", try Object.rect(a, .{ mb[0] + 18, y, mb[0] + 36, y + 18 }));
        try annot.put(a, "FS", .{ .ref = fs_ref });
        try annot.put(a, "Contents", .{ .string = .{ .bytes = try textstr.fromUtf8(a, name) } });
        try annot.put(a, "Name", .{ .name = "PushPin" });
        try annot.put(a, "F", Object.int(4));
        try annot.put(a, "P", .{ .ref = try doc.pageRef(p) });
        const annot_ref = try doc.add(.{ .dict = annot });
        try appendToArray(doc, pd, "Annots", .{ .ref = annot_ref });
        return;
    }

    const cat = try doc.catalog();
    var names = try doc.getDict(cat, "Names");
    if (names == null) {
        const nd = try Dict.create(a);
        try cat.put(a, "Names", .{ .dict = nd });
        names = nd;
    }
    var entries: std.ArrayList(nametree.NameEntry) = .empty;
    if (try doc.getDict(names.?, "EmbeddedFiles")) |tree| {
        try entries.appendSlice(a, try nametree.flattenNames(doc, a, tree));
    }
    // Make the key unique.
    var key: []const u8 = try asciiName(a, name);
    var n: usize = 1;
    while (hasKey(entries.items, key)) : (n += 1) {
        key = try std.fmt.allocPrint(a, "{s} ({d})", .{ try asciiName(a, name), n });
    }
    try entries.append(a, .{ .key = key, .value = .{ .ref = fs_ref } });
    const tree = try nametree.buildNames(doc, entries.items);
    try names.?.put(a, "EmbeddedFiles", .{ .ref = try doc.add(.{ .dict = tree }) });
}

fn hasKey(entries: []const nametree.NameEntry, key: []const u8) bool {
    for (entries) |e| if (std.mem.eql(u8, e.key, key)) return true;
    return false;
}

/// ASCII-only version of a file name for the legacy /F entry.
fn asciiName(a: Allocator, name: []const u8) ![]u8 {
    const out = try a.dupe(u8, name);
    for (out) |*c| if (c.* < 0x20 or c.* >= 0x7F) {
        c.* = '_';
    };
    return out;
}

/// Append to an array entry of a dict, creating it (or making an indirect
/// array direct) as needed.
pub fn appendToArray(doc: *Document, d: *Dict, key: []const u8, value: Object) Error!void {
    const a = doc.allocator();
    if (try doc.getArray(d, key)) |arr| {
        try arr.append(a, value);
        return;
    }
    try d.put(a, key, try Object.newArray(a, &.{value}));
}

test "attach and list" {
    const gpa = std.testing.allocator;
    const bytes = try document.buildTestPdf(gpa, 2);
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    try add(doc, "notes.txt", "hello attachments", .{ .description = "Notes" });
    try add(doc, "/tmp/data.csv", "a,b\n1,2\n", .{ .page = 1 });
    try add(doc, "notes.txt", "second", .{});

    const writer = @import("writer.zig");
    const out = try writer.saveToBytes(doc, gpa, .{});
    defer gpa.free(out);
    const doc2 = try Document.open(gpa, out, .{});
    defer doc2.deinit();
    const atts = try list(doc2, doc2.allocator());
    try std.testing.expectEqual(@as(usize, 3), atts.len);
    try std.testing.expectEqualStrings("notes.txt", atts[0].name);
    try std.testing.expectEqualStrings("hello attachments", atts[0].data);
    try std.testing.expectEqualStrings("Notes", atts[0].description);
    try std.testing.expectEqualStrings("data.csv", atts[2].name);
    try std.testing.expectEqual(@as(?u32, 1), atts[2].page);
}
