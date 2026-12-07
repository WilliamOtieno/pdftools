//! Copies object graphs from one document into another. Shared objects
//! (fonts, images) are copied once per importer and reused. All bytes are
//! copied into the destination arena, so the source can be freed afterwards.

const std = @import("std");
const Allocator = std.mem.Allocator;
const obj = @import("object.zig");
const document = @import("document.zig");
const Document = document.Document;
const Object = obj.Object;
const Ref = obj.Ref;
const Dict = obj.Dict;

pub const Error = document.Error;

pub const Importer = struct {
    gpa: Allocator,
    dst: *Document,
    src: *Document,
    /// Source object number -> destination reference.
    map: std.AutoHashMapUnmanaged(u32, Ref) = .empty,
    /// Source pages that are being imported. References to any other source
    /// page (from annotations, outlines, form fields) become null, so we do
    /// not drag unselected pages along.
    selected_pages: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Source page numbers, for recognizing page references cheaply.
    all_pages: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Source pages already placed in the destination page list.
    placed: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Dictionary keys dropped during import (e.g. "SE" for outlines).
    skip_keys: []const []const u8 = &.{},
    /// Indirect objects reserved in the destination but not copied yet.
    /// Copying each one where it is referenced would recurse once per
    /// reference, and a long chain (n 0 obj [n+1 0 R]) overflows the stack:
    /// the outermost importRef copies them in a loop instead.
    pending: std.ArrayList(Pending) = .empty,
    draining: bool = false,

    const Pending = struct { src: Ref, dst: Ref };

    pub fn init(gpa: Allocator, dst: *Document, src: *Document) Error!Importer {
        var im: Importer = .{ .gpa = gpa, .dst = dst, .src = src };
        for (try src.pages()) |p| try im.all_pages.put(gpa, p.num, {});
        return im;
    }

    pub fn deinit(im: *Importer) void {
        im.map.deinit(im.gpa);
        im.selected_pages.deinit(im.gpa);
        im.all_pages.deinit(im.gpa);
        im.placed.deinit(im.gpa);
        im.pending.deinit(im.gpa);
    }

    /// Declare which source pages will be imported (before importing any).
    pub fn selectPage(im: *Importer, page: Ref) Error!void {
        try im.selected_pages.put(im.gpa, page.num, {});
    }

    /// Import an indirect object; null if it is missing or an unselected page.
    pub fn importRef(im: *Importer, r: Ref) Error!?Ref {
        if (im.map.get(r.num)) |m| return m;
        const is_page = im.all_pages.contains(r.num);
        // Pages are always imported as pages (never via /Parent chains).
        if (is_page and !im.selected_pages.contains(r.num)) return null;
        if (!is_page and try im.src.get(r) == .null) return null;
        // Reserve the number first so cycles terminate.
        const nr = try im.dst.add(.null);
        try im.map.put(im.gpa, r.num, nr);
        try im.pending.append(im.gpa, .{ .src = r, .dst = nr });
        if (im.draining) return nr;
        im.draining = true;
        defer im.draining = false;
        errdefer im.pending.clearRetainingCapacity();
        while (im.pending.pop()) |p| {
            if (im.all_pages.contains(p.src.num)) {
                try im.importPageInto(p.src, p.dst, true);
            } else {
                try im.dst.set(p.dst, try im.importObject(try im.src.get(p.src)));
            }
        }
        return nr;
    }

    /// Deep-copy a direct object into the destination.
    pub fn importObject(im: *Importer, o: Object) Error!Object {
        const a = im.dst.allocator();
        return switch (o) {
            .ref => |r| if (try im.importRef(r)) |nr| .{ .ref = nr } else .null,
            .string => |s| .{ .string = .{ .bytes = try a.dupe(u8, s.bytes), .hex = s.hex } },
            .name => |n| .{ .name = try a.dupe(u8, n) },
            .array => |arr| blk: {
                const na = try a.create(obj.Array);
                na.* = .empty;
                try na.ensureTotalCapacity(a, arr.items.len);
                for (arr.items) |item| na.appendAssumeCapacity(try im.importObject(item));
                break :blk .{ .array = na };
            },
            .dict => |d| .{ .dict = try im.importDict(d, &.{}) },
            .stream => |s| blk: {
                const ns = try a.create(obj.Stream);
                ns.* = .{ .dict = try im.importDict(s.dict, &.{}), .data = try a.dupe(u8, s.data) };
                break :blk .{ .stream = ns };
            },
            else => o,
        };
    }

    pub fn importDict(im: *Importer, d: *const Dict, skip_keys: []const []const u8) Error!*Dict {
        const a = im.dst.allocator();
        const nd = try Dict.create(a);
        try nd.entries.ensureTotalCapacity(a, d.entries.items.len);
        outer: for (d.entries.items) |e| {
            for (skip_keys) |sk| if (std.mem.eql(u8, sk, e.key)) continue :outer;
            for (im.skip_keys) |sk| if (std.mem.eql(u8, sk, e.key)) continue :outer;
            const v = try im.importObject(e.value);
            if (v == .null) continue;
            nd.entries.appendAssumeCapacity(.{ .key = try a.dupe(u8, e.key), .value = v });
        }
        return nd;
    }

    /// Place a source page in the destination: returns a new, parentless
    /// page object with inherited attributes copied onto it. The first
    /// placement of a page reuses the copy made when something referenced
    /// it (e.g. a link); placing the same page again yields a distinct
    /// duplicate that shares content and resources but drops form widgets
    /// (a widget can only live on one page).
    pub fn importPage(im: *Importer, page: Ref) Error!Ref {
        try im.selectPage(page);
        const gop = try im.placed.getOrPut(im.gpa, page.num);
        if (!gop.found_existing) {
            if (im.map.get(page.num)) |m| return m;
            return im.importPageFresh(page, true);
        }
        return im.importPageFresh(page, false);
    }

    fn importPageFresh(im: *Importer, page: Ref, first_time: bool) Error!Ref {
        if ((try im.src.resolveDict(.{ .ref = page })) == null) return error.InvalidPageTree;
        const nr = try im.dst.add(.null);
        if (first_time) try im.map.put(im.gpa, page.num, nr);
        try im.importPageInto(page, nr, first_time);
        return nr;
    }

    fn importPageInto(im: *Importer, page: Ref, nr: Ref, first_time: bool) Error!void {
        const a = im.dst.allocator();
        const src_page = (try im.src.resolveDict(.{ .ref = page })) orelse return error.InvalidPageTree;

        const nd = try im.importDict(src_page, &.{ "Parent", "Annots", "B", "StructParents" });
        for ([_][]const u8{ "Resources", "MediaBox", "CropBox", "Rotate" }) |key| {
            if (nd.contains(key)) continue;
            if (try im.src.pageAttr(src_page, key)) |v| try nd.put(a, key, try im.importObject(v));
        }
        if (!nd.contains("MediaBox")) try nd.put(a, "MediaBox", try Object.rect(a, .{ 0, 0, 612, 792 }));
        if (!nd.contains("Resources")) try nd.put(a, "Resources", try Object.newDict(a));
        try nd.put(a, "Type", .{ .name = "Page" });
        // Set the page now so references back to it (annotation /P) resolve.
        try im.dst.set(nr, .{ .dict = nd });

        if (try im.src.getArray(src_page, "Annots")) |annots| {
            const na = try a.create(obj.Array);
            na.* = .empty;
            for (annots.items) |item| {
                if (first_time) {
                    const v = try im.importObject(item);
                    if (v != .null) try na.append(a, v);
                } else {
                    // Duplicate page: fresh copies of non-widget annotations.
                    const ad = (try im.src.resolveDict(item)) orelse continue;
                    if (std.mem.eql(u8, ad.getName("Subtype") orelse "", "Widget")) continue;
                    const cd = try im.importDict(ad, &.{ "P", "Parent", "Popup", "IRT" });
                    try cd.put(a, "P", .{ .ref = nr });
                    try na.append(a, .{ .ref = try im.dst.add(.{ .dict = cd }) });
                }
            }
            if (na.items.len > 0) try nd.put(a, "Annots", .{ .array = na });
        }
    }
};

test "import pages between documents" {
    const gpa = std.testing.allocator;
    const bytes = try document.buildTestPdf(gpa, 3);
    defer gpa.free(bytes);
    const src = try Document.open(gpa, bytes, .{});
    defer src.deinit();
    const dst = try Document.create(gpa);
    defer dst.deinit();

    var im = try Importer.init(gpa, dst, src);
    defer im.deinit();
    const p3 = try im.importPage(try src.pageRef(2));
    const p1 = try im.importPage(try src.pageRef(0));
    try dst.setPages(&.{ p3, p1 });
    dst.invalidatePages();
    try std.testing.expectEqual(@as(usize, 2), try dst.pageCount());
    const content = try dst.pageContents(try dst.pageDict(0));
    try std.testing.expect(std.mem.indexOf(u8, content, "(Page 3)") != null);
    // MediaBox was inherited from the source page tree.
    const mb = try dst.pageMediaBox(try dst.pageDict(1));
    try std.testing.expectEqual(@as(f64, 792), mb[3]);
}

test "long reference chains do not recurse" {
    const gpa = std.testing.allocator;
    const src = try Document.create(gpa);
    defer src.deinit();
    const dst = try Document.create(gpa);
    defer dst.deinit();
    const a = src.allocator();
    var prev = try src.add(Object.int(7));
    for (0..200_000) |_| prev = try src.add(try Object.newArray(a, &.{.{ .ref = prev }}));
    var im = try Importer.init(gpa, dst, src);
    defer im.deinit();
    var r = (try im.importRef(prev)).?;
    for (0..200_000) |_| r = (try dst.get(r)).array.items[0].ref;
    try std.testing.expectEqual(@as(?i64, 7), (try dst.get(r)).asInt());
}
