//! Fonts installed on the system, for characters no font of an XFA form
//! and no bundled font has (xfafont.zig asks here before it draws the
//! missing-glyph box). Nothing happens until such a character comes: the
//! font directories are then listed (TrueType and OpenType files and
//! collections, the first font of a collection), and the files are
//! opened one at a time in path order, reading only their table
//! directory and cmap, until one maps the character. Files, depth, bytes
//! read, memory and time are bounded; with no directories (tests,
//! --no-system-fonts or PDFTOOLS_NO_SYSTEM_FONTS) nothing is read.
//!
//! A Cache holds the index and the font files read to draw with for a
//! whole process (every document, every thread of the server): the index
//! is built again only when the mtime of a folder it listed changes, and
//! the files stay in a least-recently-used list bounded by memory.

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
    /// Folders whose mtime is watched, at most.
    max_folders: usize = 1024,
    /// Table directories and cmaps read, in all.
    max_index_bytes: usize = 48 << 20,
    /// A cmap read, at most.
    max_cmap_bytes: usize = 4 << 20,
    /// Memory the index holds (paths, cmaps), in all.
    max_index_memory: usize = 64 << 20,
    /// A font file loaded to draw with, at most.
    max_font_bytes: usize = 64 << 20,
    /// Font files loaded to draw with, in all (Cache).
    max_loaded_bytes: usize = 128 << 20,
    /// Listing and indexing stop after this much time spent (ms).
    max_ms: i64 = 3000,
    /// The folders' mtimes are compared at most this often (ms).
    recheck_ms: i64 = 2000,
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

/// A folder listed, and its mtime then (null: it could not be opened).
const Folder = struct {
    path: []const u8,
    mtime: ?i96,
};

pub const Index = struct {
    a: Allocator,
    io: Io,
    dirs: []const []const u8,
    limits: Limits = .{},
    files: std.ArrayList(File) = .empty,
    /// The folders listed: installing or removing a font changes the
    /// mtime of one.
    folders: std.ArrayList(Folder) = .empty,
    listed: bool = false,
    read_bytes: usize = 0,
    /// Time spent listing and indexing before this call, and when this
    /// call started (ms).
    spent: i64 = 0,
    call_start: i64 = 0,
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
        if (ix.spent + (ix.now() - ix.call_start) > ix.limits.max_ms) ix.stopped = true;
        return ix.stopped;
    }

    /// The first font file after `after` (a path from `path`; null: from
    /// the first), in path order, whose cmap maps `cp`, as an index for
    /// `path`.
    pub fn find(ix: *Index, cp: u21, after: ?[]const u8) ?usize {
        if (ix.dirs.len == 0) return null;
        ix.call_start = ix.now();
        defer ix.spent += ix.now() - ix.call_start;
        if (!ix.listed) {
            ix.listed = true;
            ix.list();
        }
        var i: usize = 0;
        if (after) |p| {
            var hi = ix.files.items.len;
            while (i < hi) {
                const mid = i + (hi - i) / 2;
                if (std.mem.order(u8, ix.files.items[mid].path, p) == .gt) hi = mid else i = mid + 1;
            }
        }
        while (i < ix.files.items.len) : (i += 1) {
            const f = &ix.files.items[i];
            if (f.bad) continue;
            if (f.cmap == null) {
                if (ix.stopped or ix.overTime()) return null;
                ix.indexFile(f) catch |e| {
                    // The memory bound.
                    if (e == error.OutOfMemory) ix.stopped = true;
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

    /// Whether a folder listed changed (its mtime) since.
    pub fn changed(ix: *const Index) bool {
        for (ix.folders.items) |f| {
            const now_mtime: ?i96 = if (Io.Dir.cwd().statFile(ix.io, f.path, .{})) |st| st.mtime.nanoseconds else |_| null;
            if (now_mtime != f.mtime) return true;
        }
        return false;
    }

    fn list(ix: *Index) void {
        for (ix.dirs) |d| {
            var dir = Io.Dir.cwd().openDir(ix.io, d, .{ .iterate = true }) catch {
                // A font folder made later is noticed.
                ix.folders.append(ix.a, .{ .path = d, .mtime = null }) catch {};
                continue;
            };
            defer dir.close(ix.io);
            ix.walk(dir, d, 0) catch {
                ix.stopped = true;
                break;
            };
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
        if (ix.folders.items.len < ix.limits.max_folders) {
            const mtime: ?i96 = if (dir.stat(ix.io)) |st| st.mtime.nanoseconds else |_| null;
            try ix.folders.append(ix.a, .{ .path = dir_path, .mtime = mtime });
        }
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
        var records_buf: [16 * 256]u8 = undefined;
        const records = records_buf[0 .. 16 * @as(usize, n)];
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

/// A font file read to draw with: held by the documents drawing with it
/// (acquire, release).
pub const Font = struct {
    path: []const u8,
    bytes: []const u8,
    refs: usize = 0,
    /// Read before its folder changed: freed once released.
    stale: bool = false,
};

/// The system fonts of a process, for every document and thread: the
/// index, built when a character first needs it and built again only
/// when the mtime of a folder it listed changes (compared at most every
/// limits.recheck_ms), and the font files read to draw with, kept for
/// later documents in a least-recently-used list of at most
/// limits.max_loaded_bytes.
pub const Cache = struct {
    /// Thread-safe.
    gpa: Allocator,
    io: Io,
    dirs: []const []const u8,
    limits: Limits = .{},
    mutex: Io.Mutex = .init,
    built: ?*Built = null,
    /// When the folders were last compared (ms).
    checked: i64 = 0,
    /// Times the index was built.
    builds: usize = 0,
    /// The least recently used first.
    fonts: std.ArrayList(*Font) = .empty,
    loaded_bytes: usize = 0,

    const Built = struct {
        arena: std.heap.ArenaAllocator,
        budget: Budget,
        index: Index,
    };

    /// Fonts of `dirs` (absolute paths, which must outlive the cache).
    pub fn init(gpa: Allocator, io: Io, dirs: []const []const u8) Cache {
        return .{ .gpa = gpa, .io = io, .dirs = dirs };
    }

    pub fn deinit(c: *Cache) void {
        c.drop();
        for (c.fonts.items) |f| c.free(f);
        c.fonts.deinit(c.gpa);
        c.* = undefined;
    }

    /// The path of the first font file after `after` (a path it gave;
    /// null: from the first), in path order, whose cmap maps `cp`; the
    /// path is copied with `a`.
    pub fn find(c: *Cache, a: Allocator, cp: u21, after: ?[]const u8) Allocator.Error!?[]const u8 {
        if (c.dirs.len == 0) return null;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        const ix = c.index() orelse return null;
        const i = ix.find(cp, after) orelse return null;
        return try a.dupe(u8, ix.path(i));
    }

    /// The index, built again when a folder changed.
    fn index(c: *Cache) ?*Index {
        const now = Io.Timestamp.now(c.io, .awake).toMilliseconds();
        if (c.built) |b| if (now - c.checked >= c.limits.recheck_ms) {
            c.checked = now;
            if (b.index.listed and b.index.changed()) c.drop();
        };
        if (c.built == null) {
            const b = c.gpa.create(Built) catch return null;
            b.arena = .init(c.gpa);
            b.budget = .{ .child = b.arena.allocator(), .max = c.limits.max_index_memory };
            b.index = .init(b.budget.allocator(), c.io, c.dirs);
            b.index.limits = c.limits;
            c.built = b;
            c.checked = now;
            c.builds += 1;
        }
        return &c.built.?.index;
    }

    /// Forget the index; font files read before stay only while held.
    fn drop(c: *Cache) void {
        if (c.built) |b| {
            b.arena.deinit();
            c.gpa.destroy(b);
            c.built = null;
        }
        var n: usize = 0;
        for (c.fonts.items) |f| {
            if (f.refs == 0) {
                c.free(f);
                continue;
            }
            f.stale = true;
            c.fonts.items[n] = f;
            n += 1;
        }
        c.fonts.items.len = n;
    }

    /// The font file at `path` (one `find` gave), read now or kept from
    /// before, for the caller to hold until `release`. Null when
    /// unreadable, larger than limits.max_font_bytes, or when it does not
    /// fit in limits.max_loaded_bytes beside the files held (the least
    /// recently used of the others are let go first).
    pub fn acquire(c: *Cache, path: []const u8) ?*Font {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (c.fonts.items, 0..) |f, k| if (!f.stale and std.mem.eql(u8, f.path, path)) {
            // Now the most recently used.
            std.mem.copyForwards(*Font, c.fonts.items[k .. c.fonts.items.len - 1], c.fonts.items[k + 1 ..]);
            c.fonts.items[c.fonts.items.len - 1] = f;
            f.refs += 1;
            return f;
        };
        const size = (Io.Dir.cwd().statFile(c.io, path, .{}) catch return null).size;
        const max = @min(c.limits.max_font_bytes, c.limits.max_loaded_bytes);
        if (size > max) return null;
        var k: usize = 0;
        while (c.loaded_bytes + size > c.limits.max_loaded_bytes and k < c.fonts.items.len) {
            const f = c.fonts.items[k];
            if (f.refs > 0) {
                k += 1;
                continue;
            }
            _ = c.fonts.orderedRemove(k);
            c.free(f);
        }
        if (c.loaded_bytes + size > c.limits.max_loaded_bytes) return null;
        const left = @min(max, c.limits.max_loaded_bytes - c.loaded_bytes);
        const bytes = Io.Dir.cwd().readFileAlloc(c.io, path, c.gpa, .limited(left)) catch return null;
        const f = c.newFont(path, bytes) catch {
            c.gpa.free(bytes);
            return null;
        };
        c.loaded_bytes += bytes.len;
        return f;
    }

    fn newFont(c: *Cache, path: []const u8, bytes: []const u8) Allocator.Error!*Font {
        try c.fonts.ensureUnusedCapacity(c.gpa, 1);
        const f = try c.gpa.create(Font);
        errdefer c.gpa.destroy(f);
        f.* = .{ .path = try c.gpa.dupe(u8, path), .bytes = bytes, .refs = 1 };
        c.fonts.appendAssumeCapacity(f);
        return f;
    }

    /// Done with a font `acquire` gave.
    pub fn release(c: *Cache, f: *Font) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        f.refs -= 1;
        if (f.refs == 0 and f.stale) {
            if (std.mem.indexOfScalar(*Font, c.fonts.items, f)) |k| _ = c.fonts.orderedRemove(k);
            c.free(f);
        }
    }

    fn free(c: *Cache, f: *Font) void {
        c.loaded_bytes -= f.bytes.len;
        c.gpa.free(f.bytes);
        c.gpa.free(f.path);
        c.gpa.destroy(f);
    }
};

/// An allocator that fails once `max` bytes are in use.
const Budget = struct {
    child: Allocator,
    max: usize,
    used: usize = 0,

    fn allocator(b: *Budget) Allocator {
        return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        if (len > b.max -| b.used) return null;
        const p = b.child.rawAlloc(len, al, ra) orelse return null;
        b.used += len;
        return p;
    }

    fn resize(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len and new_len - mem.len > b.max -| b.used) return false;
        if (!b.child.rawResize(mem, al, new_len, ra)) return false;
        b.used = b.used - mem.len + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len and new_len - mem.len > b.max -| b.used) return null;
        const p = b.child.rawRemap(mem, al, new_len, ra) orelse return null;
        b.used = b.used - mem.len + new_len;
        return p;
    }

    fn free(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, ra: usize) void {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        b.child.rawFree(mem, al, ra);
        b.used -= mem.len;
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
            const base = env.get("XDG_DATA_HOME") orelse (if (env.get("HOME")) |h| try joinPosix(a, h, ".local/share") else continue);
            break :blk try joinPosix(a, base, d);
        } else if (d[0] == '~') blk: {
            const h = env.get("HOME") orelse continue;
            break :blk try joinPosix(a, h, d[1..]);
        } else if (std.fs.path.isAbsolutePosix(d)) d else continue;
        for (out.items) |o| {
            if (std.mem.eql(u8, o, resolved)) break;
        } else try out.append(a, resolved);
    }
}

/// `base` and `rest` joined by one '/': fontconfig's paths are POSIX paths
/// whatever system the code was built for.
fn joinPosix(a: Allocator, base: []const u8, rest: []const u8) Allocator.Error![]const u8 {
    const b = std.mem.trimEnd(u8, base, "/");
    const r = std.mem.trimStart(u8, rest, "/");
    if (r.len == 0) return a.dupe(u8, if (b.len == 0) "/" else b);
    return std.mem.concat(a, u8, &.{ b, "/", r });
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
    const i = ix.find(0x65E5, null).?; // 日
    try testing.expect(std.mem.endsWith(u8, ix.path(i), "Noto.TTF"));
    try testing.expectEqual(@as(usize, 2), ix.files.items.len);
    try testing.expectEqual(@as(usize, 3), ix.folders.items.len);
    try testing.expect(ix.find('Q', null) == null);
    try testing.expect(ix.find(0x65E5, ix.path(i)) == null);
    try testing.expect(!ix.changed());
    // No directories: nothing.
    var none: Index = .init(a, io, &.{});
    try testing.expect(none.find(0x65E5, null) == null);
    // A byte budget too small for any cmap.
    var tight: Index = .init(a, io, &.{try a.dupe(u8, root)});
    tight.limits.max_index_bytes = 64;
    try testing.expect(tight.find(0x65E5, null) == null);
    try testing.expect(tight.stopped);
}

test "the cache: one index while the folders stay the same, fonts bounded by memory" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const noto = try Io.Dir.cwd().readFileAlloc(io, "tests/fixtures/cjk/NotoSansJP-subset.ttf", gpa, .limited(1 << 20));
    defer gpa.free(noto);
    const sans = try Io.Dir.cwd().readFileAlloc(io, "src/server/assets/pdfjs/standard_fonts/LiberationSans-Regular.ttf", gpa, .limited(1 << 20));
    defer gpa.free(sans);
    try tmp.dir.writeFile(io, .{ .sub_path = "a-noto.ttf", .data = noto });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var c: Cache = .init(gpa, io, &.{root});
    defer c.deinit();
    c.limits.recheck_ms = 0;
    c.limits.max_loaded_bytes = sans.len + noto.len / 2;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const p_noto = (try c.find(a, 0x65E5, null)).?;
    try testing.expect(try c.find(a, 'Q', null) == null);
    try testing.expectEqual(@as(usize, 1), c.builds);
    // A font installed: the folder's mtime changes, the index is built
    // again.
    try changeFolder(io, tmp.dir, "b-sans.ttf", sans, 1);
    const p_sans = (try c.find(a, 'Q', null)).?;
    try testing.expect(std.mem.endsWith(u8, p_sans, "b-sans.ttf"));
    try testing.expectEqual(@as(usize, 2), c.builds);
    try testing.expect(try c.find(a, 'Q', p_sans) == null);
    _ = try c.find(a, 'R', null);
    try testing.expectEqual(@as(usize, 2), c.builds);

    // One reading, shared.
    const f1 = c.acquire(p_noto).?;
    const f2 = c.acquire(p_noto).?;
    try testing.expectEqual(f1, f2);
    try testing.expectEqual(@as(usize, 2), f1.refs);
    try testing.expectEqualSlices(u8, noto, f1.bytes);
    // Both do not fit: while Noto is held, Liberation Sans is not read.
    try testing.expect(c.acquire(p_sans) == null);
    c.release(f1);
    c.release(f2);
    try testing.expectEqual(@as(usize, 1), c.fonts.items.len);
    // Released, Noto is let go for it.
    const f3 = c.acquire(p_sans).?;
    try testing.expectEqual(@as(usize, 1), c.fonts.items.len);
    try testing.expectEqual(sans.len, c.loaded_bytes);
    try testing.expect(c.loaded_bytes <= c.limits.max_loaded_bytes);
    // A folder changing while a font is held: it lasts until released.
    try changeFolder(io, tmp.dir, "c-notes.txt", "", 2);
    _ = try c.find(a, 'Q', null);
    try testing.expectEqual(@as(usize, 3), c.builds);
    try testing.expect(f3.stale);
    try testing.expectEqual(sans.len, c.loaded_bytes);
    c.release(f3);
    try testing.expectEqual(@as(usize, 0), c.fonts.items.len);
    try testing.expectEqual(@as(usize, 0), c.loaded_bytes);
    // A file larger than the bound is never read.
    c.limits.max_loaded_bytes = sans.len - 1;
    try testing.expect(c.acquire(p_sans) == null);
    try testing.expectEqual(@as(usize, 0), c.loaded_bytes);

    // The index's memory bound: too small for the listing.
    var small: Cache = .init(gpa, io, &.{root});
    defer small.deinit();
    small.limits.max_index_memory = 64;
    try testing.expect(try small.find(a, 0x65E5, null) == null);
    try testing.expect(small.built.?.budget.used <= 64);
}

/// Writes a file into `dir` so that its mtime changes. Where it can, the
/// mtime is then set to `seconds`, for file systems whose mtimes are
/// coarse. Zig cannot set a folder's times on Windows, whose clock ticks
/// every 15.6 ms or so, so there it waits past a tick before writing.
fn changeFolder(io: Io, dir: Io.Dir, name: []const u8, data: []const u8, seconds: i96) !void {
    if (builtin.os.tag == .windows) try io.sleep(.fromMilliseconds(50), .awake);
    try dir.writeFile(io, .{ .sub_path = name, .data = data });
    if (builtin.os.tag != .windows)
        try dir.setTimestamps(io, ".", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = seconds * std.time.ns_per_s } } });
}

test "the cache is shared by threads" {
    const gpa = testing.allocator;
    const io = testing.io;
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const noto = try Io.Dir.cwd().readFileAlloc(io, "tests/fixtures/cjk/NotoSansJP-subset.ttf", gpa, .limited(1 << 20));
    defer gpa.free(noto);
    try tmp.dir.writeFile(io, .{ .sub_path = "noto.ttf", .data = noto });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var c: Cache = .init(gpa, io, &.{root});
    defer c.deinit();
    const Work = struct {
        fn run(cache: *Cache, ok: *std.atomic.Value(usize)) void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            for (0..50) |_| {
                const p = (cache.find(arena.allocator(), 0x65E5, null) catch return) orelse return;
                const f = cache.acquire(p) orelse return;
                defer cache.release(f);
                if (f.bytes.len > 1000) _ = ok.fetchAdd(1, .monotonic);
            }
        }
    };
    var ok: std.atomic.Value(usize) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Work.run, .{ &c, &ok });
    for (threads) |t| t.join();
    try testing.expectEqual(@as(usize, 200), ok.load(.monotonic));
    try testing.expectEqual(@as(usize, 1), c.builds);
    try testing.expectEqual(@as(usize, 1), c.fonts.items.len);
    try testing.expectEqual(@as(usize, 0), c.fonts.items[0].refs);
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
    try testing.expectEqualStrings("/a/b", try joinPosix(a, "/a/", "/b"));
    try testing.expectEqualStrings("/", try joinPosix(a, "/", ""));
}
