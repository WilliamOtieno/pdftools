//! Document metadata: Info dictionary, outlines (bookmarks), page labels,
//! and pdftk-compatible `dump_data` / `update_info`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const obj = @import("object.zig");
const document = @import("document.zig");
const textstr = @import("textstr.zig");
const nametree = @import("nametree.zig");
const Document = document.Document;
const Object = obj.Object;
const Dict = obj.Dict;
const Ref = obj.Ref;

pub const Error = document.Error || Writer.Error;

// Info dictionary

pub const InfoEntry = struct { key: []const u8, value: []const u8 };

/// Info dictionary entries with string values decoded to UTF-8.
pub fn getInfo(doc: *Document, alloc: Allocator) Error![]InfoEntry {
    var out: std.ArrayList(InfoEntry) = .empty;
    const info = (try doc.info()) orelse return out.toOwnedSlice(alloc);
    for (info.entries.items) |e| {
        const v = try doc.resolve(e.value);
        const s: []const u8 = switch (v) {
            .string => |str| try textstr.toUtf8(alloc, str.bytes),
            .name => |n| try alloc.dupe(u8, n),
            .boolean => |b| if (b) "true" else "false",
            else => continue,
        };
        try out.append(alloc, .{ .key = e.key, .value = s });
    }
    return out.toOwnedSlice(alloc);
}

/// Set (or with null, remove) an Info entry. `value` is UTF-8.
pub fn setInfo(doc: *Document, key: []const u8, value: ?[]const u8) Error!void {
    const a = doc.allocator();
    if (value) |v| {
        const info = try doc.ensureInfo();
        const encoded = try textstr.fromUtf8(a, v);
        try info.put(a, try a.dupe(u8, key), .{ .string = .{ .bytes = encoded } });
    } else if (try doc.info()) |info| {
        _ = info.remove(key);
    }
}

/// Current time as a PDF date string ("D:YYYYMMDDHHmmSSZ").
pub fn pdfDate(alloc: Allocator, unix_seconds: i64) ![]u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, unix_seconds)) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(alloc, "D:{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{
        yd.year, md.month.numeric(), @as(u32, md.day_index) + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

// Destinations

/// Maps page object numbers to zero-based indices.
pub const PageIndex = struct {
    map: std.AutoHashMapUnmanaged(u32, u32) = .empty,

    pub fn init(doc: *Document, alloc: Allocator) Error!PageIndex {
        var pi: PageIndex = .{};
        for (try doc.pages(), 0..) |p, i| try pi.map.put(alloc, p.num, @intCast(i));
        return pi;
    }

    pub fn deinit(pi: *PageIndex, alloc: Allocator) void {
        pi.map.deinit(alloc);
    }
};

/// Zero-based page index a destination points at (explicit array, named
/// destination, or GoTo action), if any.
pub fn destPage(doc: *Document, dest_in: Object, pi: *const PageIndex) Error!?u32 {
    var dest = try doc.resolve(dest_in);
    var depth: usize = 0;
    while (depth < 4) : (depth += 1) {
        switch (dest) {
            .array => |arr| {
                if (arr.items.len == 0) return null;
                return switch (arr.items[0]) {
                    .ref => |r| pi.map.get(r.num),
                    .integer => |i| if (i >= 0) @intCast(i) else null,
                    else => null,
                };
            },
            .name => |n| {
                const cat = try doc.catalog();
                const dests = (try doc.getDict(cat, "Dests")) orelse return null;
                dest = (try doc.getObj(dests, n)) orelse return null;
            },
            .string => |s| {
                const cat = try doc.catalog();
                const names = (try doc.getDict(cat, "Names")) orelse return null;
                const tree = (try doc.getDict(names, "Dests")) orelse return null;
                dest = try doc.resolve((try nametree.lookupName(doc, tree, s.bytes)) orelse return null);
            },
            .dict => |d| {
                // Dests entries may be dictionaries with /D.
                dest = (try doc.getObj(d, "D")) orelse return null;
            },
            else => return null,
        }
    }
    return null;
}

fn itemPage(doc: *Document, item: *const Dict, pi: *const PageIndex) Error!?u32 {
    if (item.get("Dest")) |d| return destPage(doc, d, pi);
    if (try doc.getDict(item, "A")) |action| {
        const s = (try doc.getName(action, "S")) orelse return null;
        if (std.mem.eql(u8, s, "GoTo")) {
            if (action.get("D")) |d| return destPage(doc, d, pi);
        }
    }
    return null;
}

// Outlines

pub const OutlineItem = struct {
    title: []const u8,
    /// 1 = top level.
    level: u32,
    /// Zero-based destination page, if resolvable.
    page: ?u32,
    open: bool = false,
};

pub fn outline(doc: *Document, alloc: Allocator) Error![]OutlineItem {
    var out: std.ArrayList(OutlineItem) = .empty;
    const cat = try doc.catalog();
    const root = (try doc.getDict(cat, "Outlines")) orelse return out.toOwnedSlice(alloc);
    var pi = try PageIndex.init(doc, alloc);
    defer pi.deinit(alloc);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(alloc);
    try walkOutline(doc, alloc, root, 1, &pi, &out, &seen);
    return out.toOwnedSlice(alloc);
}

fn walkOutline(doc: *Document, alloc: Allocator, parent: *const Dict, level: u32, pi: *const PageIndex, out: *std.ArrayList(OutlineItem), seen: *std.AutoHashMapUnmanaged(u32, void)) Error!void {
    if (level > 64) return;
    var cur = parent.get("First");
    var guard: usize = 0;
    while (cur) |c| : (guard += 1) {
        if (guard > 100_000) break;
        if (c == .ref) {
            const gop = try seen.getOrPut(alloc, c.ref.num);
            if (gop.found_existing) break;
        }
        const item = (try doc.resolveDict(c)) orelse break;
        const title_raw = (try doc.getString(item, "Title")) orelse "";
        const title = try textstr.toUtf8(alloc, title_raw);
        const count = (try doc.getInt(item, "Count")) orelse 0;
        try out.append(alloc, .{ .title = title, .level = level, .page = try itemPage(doc, item, pi), .open = count > 0 });
        try walkOutline(doc, alloc, item, level + 1, pi, out, seen);
        cur = item.get("Next");
    }
}

/// Replace the document outline with `items` (levels must start at 1 and
/// increase by at most one between consecutive items).
pub fn setOutline(doc: *Document, items: []const OutlineItem) Error!void {
    const a = doc.allocator();
    const cat = try doc.catalog();
    if (items.len == 0) {
        _ = cat.remove("Outlines");
        return;
    }
    const pages = try doc.pages();
    const root = try Dict.create(a);
    try root.put(a, "Type", .{ .name = "Outlines" });
    const root_ref = try doc.add(.{ .dict = root });

    // Stack of open parents: (ref, dict, last child ref).
    const Frame = struct { ref: Ref, dict: *Dict, last: ?Ref = null, first: ?Ref = null, count: i64 = 0 };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(doc.gpa);
    try stack.append(doc.gpa, .{ .ref = root_ref, .dict = root });

    for (items) |it| {
        const level = @max(1, it.level);
        while (stack.items.len > level) {
            const f = stack.pop().?;
            try finishFrame(a, f.dict, f.first, f.last, f.count, f.ref.num == root_ref.num);
            stack.items[stack.items.len - 1].count += f.count;
        }
        const d = try Dict.create(a);
        try d.put(a, "Title", .{ .string = .{ .bytes = try textstr.fromUtf8(a, it.title) } });
        if (it.page) |p| if (p < pages.len) {
            try d.put(a, "Dest", try Object.newArray(a, &.{ .{ .ref = pages[p] }, .{ .name = "XYZ" }, .null, .null, .null }));
        };
        const r = try doc.add(.{ .dict = d });
        var parent = &stack.items[stack.items.len - 1];
        try d.put(a, "Parent", .{ .ref = parent.ref });
        if (parent.last) |prev| {
            const pd = (try doc.resolveDict(.{ .ref = prev })).?;
            try pd.put(a, "Next", .{ .ref = r });
            try d.put(a, "Prev", .{ .ref = prev });
        } else parent.first = r;
        parent.last = r;
        parent.count += 1;
        // Deeper items become this item's children.
        if (stack.items.len <= level) try stack.append(doc.gpa, .{ .ref = r, .dict = d });
    }
    while (stack.items.len > 0) {
        const f = stack.pop().?;
        try finishFrame(a, f.dict, f.first, f.last, f.count, f.ref.num == root_ref.num);
        if (stack.items.len > 0) stack.items[stack.items.len - 1].count += f.count;
    }
    try cat.put(a, "Outlines", .{ .ref = root_ref });
}

fn finishFrame(a: Allocator, d: *Dict, first: ?Ref, last: ?Ref, count: i64, is_root: bool) !void {
    if (first) |f| try d.put(a, "First", .{ .ref = f });
    if (last) |l| try d.put(a, "Last", .{ .ref = l });
    if (count > 0) {
        // Root: total visible items. Items: closed (negative) by default.
        try d.put(a, "Count", Object.int(if (is_root) count else -count));
    }
}

// Page labels

pub const LabelStyle = enum {
    none,
    decimal,
    upper_roman,
    lower_roman,
    upper_letters,
    lower_letters,

    pub fn pdftkName(s: LabelStyle) []const u8 {
        return switch (s) {
            .none => "NoNumber",
            .decimal => "DecimalArabicNumerals",
            .upper_roman => "UppercaseRomanNumerals",
            .lower_roman => "LowercaseRomanNumerals",
            .upper_letters => "UppercaseLetters",
            .lower_letters => "LowercaseLetters",
        };
    }

    fn fromPdftk(n: []const u8) LabelStyle {
        for ([_]LabelStyle{ .none, .decimal, .upper_roman, .lower_roman, .upper_letters, .lower_letters }) |s| {
            if (std.mem.eql(u8, n, s.pdftkName())) return s;
        }
        return .decimal;
    }

    fn pdfName(s: LabelStyle) ?[]const u8 {
        return switch (s) {
            .none => null,
            .decimal => "D",
            .upper_roman => "R",
            .lower_roman => "r",
            .upper_letters => "A",
            .lower_letters => "a",
        };
    }

    fn fromPdf(n: ?[]const u8) LabelStyle {
        const v = n orelse return .none;
        if (v.len != 1) return .none;
        return switch (v[0]) {
            'D' => .decimal,
            'R' => .upper_roman,
            'r' => .lower_roman,
            'A' => .upper_letters,
            'a' => .lower_letters,
            else => .none,
        };
    }
};

pub const PageLabel = struct {
    /// Zero-based first page of the range.
    page: u32,
    style: LabelStyle = .decimal,
    prefix: []const u8 = "",
    start: i64 = 1,
};

pub fn pageLabels(doc: *Document, alloc: Allocator) Error![]PageLabel {
    var out: std.ArrayList(PageLabel) = .empty;
    const cat = try doc.catalog();
    const tree = (try doc.getDict(cat, "PageLabels")) orelse return out.toOwnedSlice(alloc);
    const entries = try nametree.flattenNumbers(doc, alloc, tree);
    for (entries) |e| {
        const d = (try doc.resolveDict(e.value)) orelse continue;
        const prefix = if (try doc.getString(d, "P")) |p| try textstr.toUtf8(alloc, p) else "";
        try out.append(alloc, .{
            .page = @intCast(@max(0, e.key)),
            .style = LabelStyle.fromPdf(try doc.getName(d, "S")),
            .prefix = prefix,
            .start = (try doc.getInt(d, "St")) orelse 1,
        });
    }
    return out.toOwnedSlice(alloc);
}

pub fn setPageLabels(doc: *Document, labels: []const PageLabel) Error!void {
    const a = doc.allocator();
    const cat = try doc.catalog();
    if (labels.len == 0) {
        _ = cat.remove("PageLabels");
        return;
    }
    var entries: std.ArrayList(nametree.NumberEntry) = .empty;
    for (labels) |l| {
        const d = try Dict.create(a);
        if (l.style.pdfName()) |s| try d.put(a, "S", .{ .name = s });
        if (l.prefix.len > 0) try d.put(a, "P", .{ .string = .{ .bytes = try textstr.fromUtf8(a, l.prefix) } });
        if (l.start != 1) try d.put(a, "St", Object.int(l.start));
        try entries.append(a, .{ .key = l.page, .value = .{ .dict = d } });
    }
    std.mem.sort(nametree.NumberEntry, entries.items, {}, struct {
        fn lt(_: void, x: nametree.NumberEntry, y: nametree.NumberEntry) bool {
            return x.key < y.key;
        }
    }.lt);
    try cat.put(a, "PageLabels", .{ .dict = try nametree.buildNumbers(doc, entries.items) });
}

// pdftk dump_data / update_info

/// Write `s` (UTF-8) as pdftk does: raw in UTF-8 mode, otherwise
/// XML-escaped with non-ASCII as numeric entities.
pub fn writeDumpValue(w: *Writer, s: []const u8, utf8: bool) Writer.Error!void {
    if (utf8) {
        // Newlines would break the line-oriented format.
        for (s) |c| try w.writeByte(if (c == '\n' or c == '\r') ' ' else c);
        return;
    }
    const view = std.unicode.Utf8View.init(s) catch {
        for (s) |c| {
            if (c < 0x80) try writeEscapedAscii(w, c) else try w.print("&#{d};", .{c});
        }
        return;
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x80) {
            try writeEscapedAscii(w, @intCast(cp));
        } else try w.print("&#{d};", .{cp});
    }
}

fn writeEscapedAscii(w: *Writer, c: u8) Writer.Error!void {
    switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&apos;"),
        '\n', '\r' => try w.writeAll("&#10;"),
        else => try w.writeByte(c),
    }
}

fn writeHex(w: *Writer, bytes: []const u8) Writer.Error!void {
    for (bytes) |b| try w.print("{x:0>2}", .{b});
}

/// iText's PdfName.hashCode: Java String-style hash over the encoded name
/// bytes, including the leading '/'.
fn pdfNameHash(key: []const u8) u32 {
    var h: u32 = '/';
    for (key) |c| {
        const regular = c > 32 and c < 127 and std.mem.indexOfScalar(u8, "#()<>[]{}/%", c) == null;
        if (regular) {
            h = h *% 31 +% c;
        } else {
            const hex = "0123456789abcdef";
            for ([_]u8{ '#', hex[c >> 4], hex[c & 15] }) |b| h = h *% 31 +% b;
        }
    }
    return h;
}

/// Iteration order of a java.util.HashMap filled with the dictionary's keys
/// in file order: by bucket (spread hash & (capacity-1)), then insertion.
fn javaHashMapOrder(alloc: Allocator, d: *const Dict) Error![]usize {
    const n = d.entries.items.len;
    var cap: usize = 16;
    while (@as(f64, @floatFromInt(n)) > @as(f64, @floatFromInt(cap)) * 0.75) cap *= 2;
    const Item = struct { bucket: u32, idx: usize };
    const items = try alloc.alloc(Item, n);
    for (d.entries.items, 0..) |e, i| {
        const h = pdfNameHash(e.key);
        items[i] = .{ .bucket = (h ^ (h >> 16)) & @as(u32, @intCast(cap - 1)), .idx = i };
    }
    std.sort.insertion(Item, items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            return x.bucket < y.bucket or (x.bucket == y.bucket and x.idx < y.idx);
        }
    }.lt);
    const out = try alloc.alloc(usize, n);
    for (items, out) |it, *o| o.* = it.idx;
    return out;
}

test "java HashMap order matches pdftk" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try Dict.create(a);
    for ([_][]const u8{ "CreationDate", "Creator", "ModDate", "Producer", "Trapped" }) |k| try d.put(a, k, .null);
    const order = try javaHashMapOrder(a, d);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 4, 0, 3 }, order);
}

pub fn dumpData(doc: *Document, gpa: Allocator, w: *Writer, utf8: bool) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (try doc.info()) |info| {
        // pdftk prints string-valued entries in Java HashMap order (iText's
        // PdfDictionary).
        const order = try javaHashMapOrder(arena, info);
        for (order) |idx| {
            const e = info.entries.items[idx];
            const str = (try doc.resolve(e.value)).asString() orelse continue;
            try w.writeAll("InfoBegin\nInfoKey: ");
            try writeDumpValue(w, e.key, utf8);
            try w.writeAll("\nInfoValue: ");
            try writeDumpValue(w, try textstr.toUtf8(arena, str), utf8);
            try w.writeByte('\n');
        }
    }
    if (doc.trailer.get("ID")) |idv| if (idv.asArray()) |ida| {
        for (ida.items, 0..) |item, i| {
            if (i > 1) break;
            const s = (try doc.resolve(item)).asString() orelse continue;
            try w.print("PdfID{d}: ", .{i});
            try writeHex(w, s);
            try w.writeByte('\n');
        }
    };
    const pages = try doc.pages();
    try w.print("NumberOfPages: {d}\n", .{pages.len});

    for (try outline(doc, arena)) |it| {
        try w.writeAll("BookmarkBegin\nBookmarkTitle: ");
        try writeDumpValue(w, it.title, utf8);
        try w.print("\nBookmarkLevel: {d}\nBookmarkPageNumber: {d}\n", .{ it.level, if (it.page) |p| p + 1 else 0 });
    }

    for (pages, 0..) |_, i| {
        const pd = try doc.pageDict(i);
        const mb = try doc.pageMediaBox(pd);
        const rot = try doc.pageRotation(pd);
        try w.print("PageMediaBegin\nPageMediaNumber: {d}\nPageMediaRotation: {d}\nPageMediaRect: ", .{ i + 1, rot });
        try writeNums(w, &mb);
        try w.writeAll("\nPageMediaDimensions: ");
        try writeNums(w, &boxDims(mb));
        try w.writeByte('\n');
        if (try doc.pageAttr(pd, "CropBox")) |_| {
            const cb = try doc.pageCropBox(pd);
            if (!std.mem.eql(f64, &cb, &mb)) {
                try w.writeAll("PageMediaCropRect: ");
                try writeNums(w, &cb);
                try w.writeByte('\n');
            }
        }
    }

    for (try pageLabels(doc, arena)) |l| {
        try w.print("PageLabelBegin\nPageLabelNewIndex: {d}\nPageLabelStart: {d}\n", .{ l.page + 1, l.start });
        if (l.prefix.len > 0) {
            try w.writeAll("PageLabelPrefix: ");
            try writeDumpValue(w, l.prefix, utf8);
            try w.writeByte('\n');
        }
        try w.print("PageLabelNumStyle: {s}\n", .{l.style.pdftkName()});
    }
}

/// pdftk (iText) holds page boxes as 32-bit floats and prints the shortest
/// decimal that round-trips, e.g. 38.400002 -> "38.4".
fn writeNums(w: *Writer, nums: []const f64) Writer.Error!void {
    for (nums, 0..) |n, i| {
        if (i > 0) try w.writeByte(' ');
        const f: f32 = @floatCast(n);
        if (f == @trunc(f) and @abs(f) < 1e9) {
            try w.print("{d}", .{@as(i64, @intFromFloat(f))});
        } else try w.print("{d}", .{f});
    }
}

/// Box width/height computed in f32 as pdftk does.
fn boxDims(b: [4]f64) [2]f64 {
    const x0: f32 = @floatCast(b[0]);
    const y0: f32 = @floatCast(b[1]);
    const x1: f32 = @floatCast(b[2]);
    const y1: f32 = @floatCast(b[3]);
    return .{ @abs(x1 - x0), @abs(y1 - y0) };
}

/// Decode pdftk's XML entities (&#NNN; &amp; ...) into UTF-8. In non-UTF-8
/// mode other bytes are Latin-1.
fn decodeDumpValue(alloc: Allocator, s: []const u8, utf8: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, s, i, ';')) |semi| {
                const ent = s[i + 1 .. semi];
                var cp: ?u21 = null;
                if (ent.len > 1 and ent[0] == '#') {
                    cp = if (ent[1] == 'x' or ent[1] == 'X')
                        std.fmt.parseInt(u21, ent[2..], 16) catch null
                    else
                        std.fmt.parseInt(u21, ent[1..], 10) catch null;
                } else if (std.mem.eql(u8, ent, "amp")) cp = '&' else if (std.mem.eql(u8, ent, "lt")) cp = '<' else if (std.mem.eql(u8, ent, "gt")) cp = '>' else if (std.mem.eql(u8, ent, "quot")) cp = '"' else if (std.mem.eql(u8, ent, "apos")) cp = '\'';
                if (cp) |c| {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(c, &buf) catch 0;
                    try out.appendSlice(alloc, buf[0..n]);
                    i = semi + 1;
                    continue;
                }
            }
        }
        if (!utf8 and s[i] >= 0x80) {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(s[i], &buf) catch 0;
            try out.appendSlice(alloc, buf[0..n]);
        } else try out.append(alloc, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// Apply pdftk `update_info` data: Info entries, bookmarks (replace the
/// outline when present), page labels (replace when present), page
/// rotation and media boxes.
pub fn updateInfo(doc: *Document, gpa: Allocator, data: []const u8, utf8: bool) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const da = doc.allocator();

    var info_key: ?[]const u8 = null;
    var bookmarks: std.ArrayList(OutlineItem) = .empty;
    var labels: std.ArrayList(PageLabel) = .empty;
    var media_page: ?usize = null;
    const pages = try doc.pages();

    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const colon = std.mem.indexOf(u8, line, ": ");
        const key = if (colon) |c| line[0..c] else std.mem.trim(u8, line, " \t");
        const val_raw = if (colon) |c| line[c + 2 ..] else "";
        const val = try decodeDumpValue(arena, val_raw, utf8);

        if (std.mem.eql(u8, key, "InfoBegin")) {
            info_key = null;
        } else if (std.mem.eql(u8, key, "InfoKey")) {
            info_key = try da.dupe(u8, val);
        } else if (std.mem.eql(u8, key, "InfoValue")) {
            if (info_key) |k| try setInfo(doc, k, if (val.len == 0) null else val);
        } else if (std.mem.eql(u8, key, "BookmarkBegin")) {
            try bookmarks.append(arena, .{ .title = "", .level = 1, .page = null });
        } else if (std.mem.eql(u8, key, "BookmarkTitle")) {
            if (bookmarks.items.len > 0) bookmarks.items[bookmarks.items.len - 1].title = val;
        } else if (std.mem.eql(u8, key, "BookmarkLevel")) {
            if (bookmarks.items.len > 0) bookmarks.items[bookmarks.items.len - 1].level = std.fmt.parseInt(u32, val, 10) catch 1;
        } else if (std.mem.eql(u8, key, "BookmarkPageNumber")) {
            const n = std.fmt.parseInt(u32, val, 10) catch 0;
            if (bookmarks.items.len > 0) bookmarks.items[bookmarks.items.len - 1].page = if (n > 0) n - 1 else null;
        } else if (std.mem.eql(u8, key, "PageLabelBegin")) {
            try labels.append(arena, .{ .page = 0 });
        } else if (std.mem.eql(u8, key, "PageLabelNewIndex")) {
            const n = std.fmt.parseInt(u32, val, 10) catch 1;
            if (labels.items.len > 0) labels.items[labels.items.len - 1].page = if (n > 0) n - 1 else 0;
        } else if (std.mem.eql(u8, key, "PageLabelStart")) {
            if (labels.items.len > 0) labels.items[labels.items.len - 1].start = std.fmt.parseInt(i64, val, 10) catch 1;
        } else if (std.mem.eql(u8, key, "PageLabelPrefix")) {
            if (labels.items.len > 0) labels.items[labels.items.len - 1].prefix = val;
        } else if (std.mem.eql(u8, key, "PageLabelNumStyle")) {
            if (labels.items.len > 0) labels.items[labels.items.len - 1].style = LabelStyle.fromPdftk(val);
        } else if (std.mem.eql(u8, key, "PageMediaBegin")) {
            media_page = null;
        } else if (std.mem.eql(u8, key, "PageMediaNumber")) {
            const n = std.fmt.parseInt(usize, val, 10) catch 0;
            media_page = if (n >= 1 and n <= pages.len) n - 1 else null;
        } else if (std.mem.eql(u8, key, "PageMediaRotation")) {
            if (media_page) |p| {
                const r = std.fmt.parseInt(i64, val, 10) catch 0;
                const pd = try doc.pageDict(p);
                try pd.put(da, "Rotate", Object.int(@mod(r, 360)));
            }
        } else if (std.mem.eql(u8, key, "PageMediaRect") or std.mem.eql(u8, key, "PageMediaCropRect")) {
            if (media_page) |p| if (parseRect(val)) |r| {
                const pd = try doc.pageDict(p);
                const k = if (std.mem.eql(u8, key, "PageMediaRect")) "MediaBox" else "CropBox";
                try pd.put(da, k, try Object.rect(da, r));
            };
        }
    }
    if (bookmarks.items.len > 0) {
        for (bookmarks.items) |*b| b.title = try da.dupe(u8, b.title);
        try setOutline(doc, bookmarks.items);
    }
    if (labels.items.len > 0) {
        for (labels.items) |*l| l.prefix = try da.dupe(u8, l.prefix);
        try setPageLabels(doc, labels.items);
    }
}

fn parseRect(s: []const u8) ?[4]f64 {
    var it = std.mem.tokenizeAny(u8, s, " \t");
    var r: [4]f64 = undefined;
    for (0..4) |i| r[i] = std.fmt.parseFloat(f64, it.next() orelse return null) catch return null;
    return r;
}

test "outline round trip and dump_data" {
    const gpa = std.testing.allocator;
    const bytes = try document.buildTestPdf(gpa, 3);
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();

    try setInfo(doc, "Title", "Café & “Co”");
    try setOutline(doc, &.{
        .{ .title = "Intro", .level = 1, .page = 0 },
        .{ .title = "Details", .level = 2, .page = 1 },
        .{ .title = "End", .level = 1, .page = 2 },
    });
    try setPageLabels(doc, &.{ .{ .page = 0, .style = .lower_roman }, .{ .page = 1, .style = .decimal, .prefix = "A-" } });

    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try dumpData(doc, gpa, &aw.writer, false);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "InfoValue: Caf&#233; &amp; &#8220;Co&#8221;\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "BookmarkTitle: Details\nBookmarkLevel: 2\nBookmarkPageNumber: 2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "PageLabelNewIndex: 2\nPageLabelStart: 1\nPageLabelPrefix: A-\nPageLabelNumStyle: DecimalArabicNumerals\n") != null);

    // update_info applies the same data back.
    try updateInfo(doc, gpa, "InfoBegin\nInfoKey: Author\nInfoValue: J&#252;rgen\nBookmarkBegin\nBookmarkTitle: Only\nBookmarkLevel: 1\nBookmarkPageNumber: 3\n", false);
    const items = try outline(doc, doc.allocator());
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqual(@as(?u32, 2), items[0].page);
    const info = try getInfo(doc, doc.allocator());
    var found = false;
    for (info) |e| if (std.mem.eql(u8, e.key, "Author")) {
        try std.testing.expectEqualStrings("Jürgen", e.value);
        found = true;
    };
    try std.testing.expect(found);
}
