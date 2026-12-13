//! Fonts installed on the system, for characters no font of an XFA form
//! and no bundled font has (xfafont.zig asks here before it draws the
//! missing-glyph box). Nothing happens until such a character comes: the
//! font directories are then listed (TrueType and OpenType files and
//! collections, the first font of a collection), and the files are
//! opened one at a time in path order, reading only their table
//! directory and cmap, until one maps the character. Files, depth, bytes
//! read and time are bounded, so a large font folder costs at most a
//! moment once per document; with no directories (tests, --no-system-fonts
//! or PDFTOOLS_NO_SYSTEM_FONTS) nothing is read.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const truetype = @import("render/truetype.zig");

pub const Limits = struct {
    /// Font files listed, at most.
    max_files: usize = 4000,
    /// Directory levels below each font directory.
    max_depth: u8 = 4,
    /// Table directories and cmaps read, in all.
    max_index_bytes: usize = 48 << 20,
    /// A cmap read, at most.
    max_cmap_bytes: usize = 4 << 20,
    /// A font file loaded to draw with, at most.
    max_font_bytes: usize = 64 << 20,
    /// Font files loaded to draw with, in all.
    max_loaded_bytes: usize = 128 << 20,
    /// Listing and indexing stop after this long (milliseconds).
    max_ms: i64 = 3000,
};

const File = struct {
    path: []const u8,
    /// Its cmap, as a font of that one table (null: not read yet).
    cmap: ?truetype.Font = null,
    /// No outlines (glyf or CFF), bitmap glyphs (sbix, CBDT), no cmap,
    /// a last-resort font (a placeholder for every character) or
    /// unreadable.
    bad: bool = false,
};

pub const Index = struct {
    a: Allocator,
    io: Io,
    dirs: []const []const u8,
    limits: Limits = .{},
    files: std.ArrayList(File) = .empty,
    listed: bool = false,
    read_bytes: usize = 0,
    loaded_bytes: usize = 0,
    started: i64 = 0,
    /// A limit was reached: no more files are read.
    stopped: bool = false,

    /// An index of the fonts in `dirs` (absolute paths); memory belongs
    /// to `a`, an arena.
    pub fn init(a: Allocator, io: Io, dirs: []const []const u8) Index {
        return .{ .a = a, .io = io, .dirs = dirs };
    }

    fn now(ix: *const Index) i64 {
        return Io.Timestamp.now(ix.io, .awake).toMilliseconds();
    }

    fn overTime(ix: *Index) bool {
        if (ix.now() - ix.started > ix.limits.max_ms) ix.stopped = true;
        return ix.stopped;
    }

    /// The first font file at or after `from` (in path order) whose cmap
    /// maps `cp`, as an index for `path` and `load`.
    pub fn find(ix: *Index, cp: u21, from: usize) ?usize {
        if (ix.dirs.len == 0) return null;
        if (!ix.listed) {
            ix.listed = true;
            ix.started = ix.now();
            ix.list() catch return null;
        }
        var i = from;
        while (i < ix.files.items.len) : (i += 1) {
            const f = &ix.files.items[i];
            if (f.bad) continue;
            if (f.cmap == null) {
                if (ix.stopped or ix.overTime()) return null;
                ix.indexFile(f) catch {
                    f.bad = true;
                    continue;
                };
            }
            if (lookup(&f.cmap.?, cp) != null) return i;
        }
        return null;
    }

    pub fn path(ix: *const Index, i: usize) []const u8 {
        return ix.files.items[i].path;
    }

    /// The whole font file `i` (null when unreadable, too large, or past
    /// the budget for loaded fonts).
    pub fn load(ix: *Index, i: usize) ?[]const u8 {
        const left = ix.limits.max_loaded_bytes -| ix.loaded_bytes;
        const bytes = Io.Dir.cwd().readFileAlloc(ix.io, ix.files.items[i].path, ix.a, .limited(@min(left, ix.limits.max_font_bytes))) catch return null;
        ix.loaded_bytes += bytes.len;
        return bytes;
    }

    fn list(ix: *Index) Allocator.Error!void {
        for (ix.dirs) |d| {
            var dir = Io.Dir.cwd().openDir(ix.io, d, .{ .iterate = true }) catch continue;
            defer dir.close(ix.io);
            try ix.walk(dir, d, 0);
        }
        std.mem.sortUnstable(File, ix.files.items, {}, struct {
            fn less(_: void, x: File, y: File) bool {
                return std.mem.order(u8, x.path, y.path) == .lt;
            }
        }.less);
        // The same file under two directories (a link): once.
        var n: usize = 0;
        for (ix.files.items) |f| {
            if (n > 0 and std.mem.eql(u8, ix.files.items[n - 1].path, f.path)) continue;
            ix.files.items[n] = f;
            n += 1;
        }
        ix.files.items.len = n;
    }

    fn walk(ix: *Index, dir: Io.Dir, dir_path: []const u8, depth: u8) Allocator.Error!void {
        var it = dir.iterate();
        while (it.next(ix.io) catch return) |e| {
            if (ix.files.items.len >= ix.limits.max_files or ix.overTime()) return;
            if (e.name.len == 0 or e.name[0] == '.') continue;
            const full = try std.fs.path.join(ix.a, &.{ dir_path, e.name });
            switch (e.kind) {
                .directory => if (depth < ix.limits.max_depth) {
                    var sub = dir.openDir(ix.io, e.name, .{ .iterate = true }) catch continue;
                    defer sub.close(ix.io);
                    try ix.walk(sub, full, depth + 1);
                },
                .file, .sym_link, .unknown => if (isFontName(e.name)) try ix.files.append(ix.a, .{ .path = full }),
                else => {},
            }
        }
    }

    /// Reads the table directory and cmap of a font file (the first font
    /// of a collection).
    fn indexFile(ix: *Index, f: *File) !void {
        if (std.ascii.startsWithIgnoreCase(std.fs.path.basename(f.path), "LastResort")) return error.NotAFont;
        var file = try Io.Dir.cwd().openFile(ix.io, f.path, .{});
        defer file.close(ix.io);
        var head: [12]u8 = undefined;
        try ix.readAt(file, &head, 0);
        var dir_at: u64 = 0;
        if (std.mem.eql(u8, head[0..4], "ttcf")) {
            var off: [4]u8 = undefined;
            try ix.readAt(file, &off, 12);
            dir_at = std.mem.readInt(u32, &off, .big);
            try ix.readAt(file, &head, dir_at);
        }
        const version = std.mem.readInt(u32, head[0..4], .big);
        if (version != 0x00010000 and !std.mem.eql(u8, head[0..4], "true") and !std.mem.eql(u8, head[0..4], "OTTO")) return error.NotAFont;
        const n = std.mem.readInt(u16, head[4..6], .big);
        if (n == 0 or n > 256) return error.NotAFont;
        const records = try ix.a.alloc(u8, 16 * @as(usize, n));
        try ix.readAt(file, records, dir_at + 12);
        var cmap_at: ?u64 = null;
        var cmap_len: usize = 0;
        var outlines = false;
        for (0..n) |k| {
            const r = records[16 * k ..][0..16];
            if (std.mem.eql(u8, r[0..4], "glyf") or std.mem.eql(u8, r[0..4], "CFF ")) outlines = true;
            if (std.mem.eql(u8, r[0..4], "sbix") or std.mem.eql(u8, r[0..4], "CBDT")) return error.NotAFont;
            if (std.mem.eql(u8, r[0..4], "cmap")) {
                cmap_at = std.mem.readInt(u32, r[8..12], .big);
                cmap_len = std.mem.readInt(u32, r[12..16], .big);
            }
        }
        if (!outlines or cmap_at == null or cmap_len < 4 or cmap_len > ix.limits.max_cmap_bytes) return error.NotAFont;
        // An sfnt of the cmap alone, for truetype.zig to read.
        const buf = try ix.a.alloc(u8, 28 + cmap_len);
        @memcpy(buf[0..12], &[_]u8{ 0, 1, 0, 0, 0, 1, 0, 16, 0, 0, 0, 0 });
        @memcpy(buf[12..16], "cmap");
        std.mem.writeInt(u32, buf[16..20], 0, .big);
        std.mem.writeInt(u32, buf[20..24], 28, .big);
        std.mem.writeInt(u32, buf[24..28], @intCast(cmap_len), .big);
        try ix.readAt(file, buf[28..], cmap_at.?);
        f.cmap = try truetype.Font.parse(ix.a, buf);
    }

    fn readAt(ix: *Index, file: Io.File, buf: []u8, at: u64) !void {
        ix.read_bytes += buf.len;
        if (ix.read_bytes > ix.limits.max_index_bytes) {
            ix.stopped = true;
            return error.Limit;
        }
        if (try file.readPositionalAll(ix.io, buf, at) != buf.len) return error.Truncated;
    }
};

fn isFontName(name: []const u8) bool {
    const ext = std.fs.path.extension(name);
    for ([_][]const u8{ ".ttf", ".otf", ".ttc", ".otc" }) |x| {
        if (std.ascii.eqlIgnoreCase(ext, x)) return true;
    }
    return false;
}

/// The glyph of `cp` in a font's Unicode cmaps.
pub fn lookup(t: *const truetype.Font, cp: u21) ?u32 {
    if (t.cmapLookup(3, 10, cp)) |g| if (g != 0) return g;
    if (cp <= 0xFFFF) if (t.cmapLookup(3, 1, cp)) |g| if (g != 0) return g;
    for (t.cmaps()) |id| if (id.platform == 0) {
        if (t.cmapLookup(0, id.encoding, cp)) |g| if (g != 0) return g;
    };
    return null;
}

/// The font directories of this system: macOS /System/Library/Fonts,
/// /Library/Fonts and ~/Library/Fonts; Windows %WINDIR%\Fonts and the
/// user's fonts; elsewhere fontconfig's <dir>s (or /usr/share/fonts,
/// /usr/local/share/fonts, ~/.fonts and ~/.local/share/fonts), and
/// Android's (Termux's) /system/fonts. Memory belongs to `a`.
pub fn defaultDirs(a: Allocator, io: Io, env: *const std.process.Environ.Map) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const home = env.get("HOME") orelse env.get("USERPROFILE");
    switch (builtin.os.tag) {
        .macos, .ios => {
            try out.appendSlice(a, &.{ "/System/Library/Fonts", "/Library/Fonts" });
            if (home) |h| try out.append(a, try std.fs.path.join(a, &.{ h, "Library/Fonts" }));
        },
        .windows => {
            if (env.get("WINDIR") orelse env.get("SystemRoot")) |w| try out.append(a, try std.fs.path.join(a, &.{ w, "Fonts" }));
            if (env.get("LOCALAPPDATA")) |l| try out.append(a, try std.fs.path.join(a, &.{ l, "Microsoft", "Windows", "Fonts" }));
        },
        else => {
            const confs = [_][]const u8{ "/etc/fonts/fonts.conf", "/usr/local/etc/fonts/fonts.conf" };
            for (confs) |c| try fontconfigDirs(a, io, env, c, &out);
            if (env.get("PREFIX")) |p| try fontconfigDirs(a, io, env, try std.fs.path.join(a, &.{ p, "etc/fonts/fonts.conf" }), &out);
            if (out.items.len == 0) {
                try out.appendSlice(a, &.{ "/usr/share/fonts", "/usr/local/share/fonts" });
                if (home) |h| {
                    try out.append(a, try std.fs.path.join(a, &.{ h, ".fonts" }));
                    try out.append(a, try std.fs.path.join(a, &.{ h, ".local/share/fonts" }));
                }
            }
            try out.append(a, "/system/fonts");
        },
    }
    return out.items;
}

/// The <dir> elements of a fontconfig file ("~" and prefix="xdg" as
/// fontconfig reads them; <include>d files are not followed).
fn fontconfigDirs(a: Allocator, io: Io, env: *const std.process.Environ.Map, conf: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    const text = Io.Dir.cwd().readFileAlloc(io, conf, a, .limited(1 << 20)) catch return;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "<dir")) |at| {
        rest = rest[at + 4 ..];
        const close = std.mem.indexOfScalar(u8, rest, '>') orelse return;
        const attrs = rest[0..close];
        if (attrs.len > 0 and attrs[attrs.len - 1] == '/') continue;
        if (attrs.len > 0 and attrs[0] != ' ' and attrs[0] != '\t') continue;
        rest = rest[close + 1 ..];
        const end = std.mem.indexOf(u8, rest, "</dir>") orelse return;
        const d = std.mem.trim(u8, rest[0..end], " \t\r\n");
        rest = rest[end..];
        if (d.len == 0) continue;
        const resolved = if (std.mem.indexOf(u8, attrs, "prefix=\"xdg\"") != null) blk: {
            const base = env.get("XDG_DATA_HOME") orelse (if (env.get("HOME")) |h| try std.fs.path.join(a, &.{ h, ".local/share" }) else continue);
            break :blk try std.fs.path.join(a, &.{ base, d });
        } else if (d[0] == '~') blk: {
            const h = env.get("HOME") orelse continue;
            break :blk try std.fs.path.join(a, &.{ h, d[1..] });
        } else if (std.fs.path.isAbsolute(d)) d else continue;
        for (out.items) |o| {
            if (std.mem.eql(u8, o, resolved)) break;
        } else try out.append(a, resolved);
    }
}

// Tests

const testing = std.testing;

test "fonts in a folder are found by the characters they have" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const font = try Io.Dir.cwd().readFileAlloc(io, "tests/fixtures/cjk/NotoSansJP-subset.ttf", a, .limited(1 << 20));
    try tmp.dir.createDirPath(io, "sub/deeper");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/deeper/Noto.TTF", .data = font });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/a-not-a-font.ttf", .data = "not a font at all" });
    try tmp.dir.writeFile(io, .{ .sub_path = "readme.txt", .data = font });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var ix: Index = .init(a, io, &.{try a.dupe(u8, root)});
    const i = ix.find(0x65E5, 0).?; // 日
    try testing.expect(std.mem.endsWith(u8, ix.path(i), "Noto.TTF"));
    try testing.expectEqual(@as(usize, 2), ix.files.items.len);
    try testing.expect(ix.find('Q', 0) == null);
    try testing.expect(ix.find(0x65E5, i + 1) == null);
    try testing.expect(ix.load(i).?.len == font.len);
    ix.limits.max_loaded_bytes = font.len + 10;
    try testing.expect(ix.load(i) == null);
    // No directories: nothing.
    var none: Index = .init(a, io, &.{});
    try testing.expect(none.find(0x65E5, 0) == null);
    // A byte budget too small for any cmap.
    var tight: Index = .init(a, io, &.{try a.dupe(u8, root)});
    tight.limits.max_index_bytes = 64;
    try testing.expect(tight.find(0x65E5, 0) == null);
    try testing.expect(tight.stopped);
}

test "fontconfig dirs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fonts.conf", .data =
        \\<fontconfig><dir>/usr/share/fonts</dir><dir prefix="xdg">fonts</dir>
        \\<dir>~/.fonts</dir><dir>relative</dir><dir/><cachedir>/var/cache</cachedir>
        \\<dir>/usr/share/fonts</dir></fontconfig>
    });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var env: std.process.Environ.Map = .init(a);
    try env.put("HOME", "/home/u");
    var out: std.ArrayList([]const u8) = .empty;
    try fontconfigDirs(a, io, &env, try std.fs.path.join(a, &.{ root, "fonts.conf" }), &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expectEqualStrings("/usr/share/fonts", out.items[0]);
    try testing.expectEqualStrings("/home/u/.local/share/fonts", out.items[1]);
    try testing.expectEqualStrings("/home/u/.fonts", out.items[2]);
}
