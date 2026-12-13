//! Images the XFA form of a session names by a relative path
//! (`<image href="logo.png"/>`), for drawing its pages (print, render):
//! files under the directory of a file `serve` opened, and files uploaded
//! for the document, which come first. An upload is named by the path as
//! `xfa.missing_images` lists it (pdf.xfapages.localImagePath). The
//! document's bytes stay as they are.

const std = @import("std");
const pdf = @import("pdf");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Uploaded images of a document: as many and as large as a form needs.
pub const max_files = 64;
pub const max_file_bytes: usize = 16 * 1024 * 1024;
pub const max_total_bytes: usize = 64 * 1024 * 1024;

pub const Images = struct {
    /// The real path of the directory of the file serve opened (null: an
    /// uploaded document, which has none).
    base: ?[]u8 = null,
    /// Guards `uploads` (read while documents are drawn unlocked).
    mutex: Io.Mutex = .init,
    uploads: std.ArrayList(Upload) = .empty,

    pub const Upload = struct { path: []u8, bytes: []u8 };
    pub const PutError = error{ TooMany, TooLarge, OutOfMemory };

    /// Relative images are read under the directory `dir` (before the
    /// session is shared): by its real path, so a later change of the
    /// working directory does not matter.
    pub fn setBase(im: *Images, gpa: Allocator, io: Io, dir: []const u8) Allocator.Error!void {
        const real = Io.Dir.cwd().realPathFileAlloc(io, dir, gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer gpa.free(real);
        const owned = try gpa.dupe(u8, real);
        if (im.base) |b| gpa.free(b);
        im.base = owned;
    }

    /// The bytes of the image the form names `name` by (an href as
    /// written, or a path as `xfa.missing_images` lists it), copied with
    /// `a`: an upload, else the file under the base directory (by its
    /// real path, pdf.xfaproto.readUnder). Null when neither has it, or
    /// `name` is not a relative path to a local file.
    pub fn bytesFor(im: *Images, a: Allocator, io: Io, name: []const u8) Allocator.Error!?[]u8 {
        const path = (try pdf.xfapages.localImagePath(a, name)) orelse return null;
        {
            im.mutex.lockUncancelable(io);
            defer im.mutex.unlock(io);
            for (im.uploads.items) |u| if (std.mem.eql(u8, u.path, path)) return try a.dupe(u8, u.bytes);
        }
        var dir = im.openBase(io) orelse return null;
        defer dir.close(io);
        return pdf.xfaproto.readUnder(io, dir, path, a, max_file_bytes) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }

    /// The base directory, opened (the caller closes it); null when there
    /// is none or it is gone.
    pub fn openBase(im: *const Images, io: Io) ?Io.Dir {
        const b = im.base orelse return null;
        return Io.Dir.cwd().openDir(io, b, .{}) catch null;
    }

    /// Keep `bytes` (owned by gpa, also on error) as the image for `path`
    /// (a localImagePath), in place of one for that path.
    pub fn put(im: *Images, gpa: Allocator, io: Io, path: []const u8, bytes: []u8) PutError!void {
        errdefer gpa.free(bytes);
        im.mutex.lockUncancelable(io);
        defer im.mutex.unlock(io);
        var total = bytes.len;
        var same: ?usize = null;
        for (im.uploads.items, 0..) |u, i| {
            if (std.mem.eql(u8, u.path, path)) same = i else total += u.bytes.len;
        }
        if (bytes.len > max_file_bytes or total > max_total_bytes) return error.TooLarge;
        if (same) |i| {
            gpa.free(im.uploads.items[i].bytes);
            im.uploads.items[i].bytes = bytes;
            return;
        }
        if (im.uploads.items.len >= max_files) return error.TooMany;
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        try im.uploads.append(gpa, .{ .path = owned, .bytes = bytes });
    }

    pub fn deinit(im: *Images, gpa: Allocator) void {
        for (im.uploads.items) |u| {
            gpa.free(u.path);
            gpa.free(u.bytes);
        }
        im.uploads.deinit(gpa);
        if (im.base) |b| gpa.free(b);
        im.* = .{};
    }
};

/// The uploads of a session as pdf.xfapages.Images, for one drawing:
/// lives on the caller's stack while the form is drawn.
pub const Source = struct {
    im: *Images,
    io: Io,

    pub fn iface(s: *Source) pdf.xfapages.Images {
        return .{ .ctx = s, .readFn = read, .hasFn = has };
    }

    fn read(ctx: *anyopaque, a: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
        const s: *Source = @ptrCast(@alignCast(ctx));
        s.im.mutex.lockUncancelable(s.io);
        defer s.im.mutex.unlock(s.io);
        for (s.im.uploads.items) |u| {
            if (std.mem.eql(u8, u.path, path)) return try a.dupe(u8, u.bytes);
        }
        return null;
    }

    fn has(ctx: *anyopaque, path: []const u8) bool {
        const s: *Source = @ptrCast(@alignCast(ctx));
        s.im.mutex.lockUncancelable(s.io);
        defer s.im.mutex.unlock(s.io);
        for (s.im.uploads.items) |u| {
            if (std.mem.eql(u8, u.path, path)) return true;
        }
        return false;
    }
};

/// Whether `bytes` start as an image file the forms' images are read in:
/// PNG, JPEG, GIF, BMP or TIFF.
pub fn isImage(bytes: []const u8) bool {
    const sigs = [_][]const u8{ "\x89PNG\r\n\x1a\n", "\xff\xd8\xff", "GIF87a", "GIF89a", "BM", "II*\x00", "MM\x00*" };
    for (sigs) |sig| if (std.mem.startsWith(u8, bytes, sig)) return true;
    return false;
}

test "uploaded images: replaced by path, bounded" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var im: Images = .{};
    defer im.deinit(gpa);
    try im.put(gpa, io, "logo.png", try gpa.dupe(u8, "one"));
    try im.put(gpa, io, "img/b.png", try gpa.dupe(u8, "two"));
    try im.put(gpa, io, "logo.png", try gpa.dupe(u8, "three"));
    try std.testing.expectEqual(@as(usize, 2), im.uploads.items.len);
    var src: Source = .{ .im = &im, .io = io };
    const f = src.iface();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqualStrings("three", (try f.readFn(f.ctx, arena.allocator(), "logo.png")).?);
    try std.testing.expect(f.hasFn(f.ctx, "img/b.png"));
    try std.testing.expect(!f.hasFn(f.ctx, "b.png"));
    const big = try gpa.alloc(u8, max_file_bytes + 1);
    try std.testing.expectError(error.TooLarge, im.put(gpa, io, "big.png", big));
    // By name: an upload, then the base directory, nothing outside it.
    const al = arena.allocator();
    try std.testing.expectEqualStrings("three", (try im.bytesFor(al, io, " .\\logo.png")).?);
    try std.testing.expect(try im.bytesFor(al, io, "none.png") == null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pdfs");
    try tmp.dir.writeFile(io, .{ .sub_path = "pdfs/disk.png", .data = "disk" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.png", .data = "outside" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try im.setBase(gpa, io, try std.fs.path.join(al, &.{ root, "pdfs" }));
    try std.testing.expectEqualStrings("disk", (try im.bytesFor(al, io, "disk.png")).?);
    try std.testing.expectEqualStrings("three", (try im.bytesFor(al, io, "logo.png")).?);
    try std.testing.expect(try im.bytesFor(al, io, "../outside.png") == null);
    try std.testing.expect(try im.bytesFor(al, io, "http://example.org/disk.png") == null);
    try std.testing.expect(isImage("\x89PNG\r\n\x1a\nrest"));
    try std.testing.expect(isImage("GIF89a..."));
    try std.testing.expect(!isImage("<svg/>"));
}
