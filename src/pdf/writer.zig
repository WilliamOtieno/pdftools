//! Serializes a Document as a complete, freshly numbered PDF file.
//! Unreachable objects are dropped, references are renumbered densely,
//! streams can be (re)compressed, and output can be encrypted and/or
//! packed into object streams.

const std = @import("std");
const Allocator = std.mem.Allocator;
const obj = @import("object.zig");
const filters = @import("filters.zig");
const crypt = @import("crypt.zig");
const document = @import("document.zig");
const Document = document.Document;
const Object = obj.Object;
const Ref = obj.Ref;
const Dict = obj.Dict;
const Writer = std.Io.Writer;

pub const SaveOptions = struct {
    /// Flate-compress streams that are stored without any filter.
    compress: bool = true,
    /// Decode every stream we can (pdftk "uncompress"). Overrides `compress`.
    uncompress: bool = false,
    /// Pack non-stream objects into object streams + xref stream (PDF 1.5).
    object_streams: bool = false,
    /// Encrypt the output. When null the output is unencrypted.
    encrypt: ?crypt.EncryptOptions = null,
    /// Force a header version.
    version: ?document.Version = null,
    flate_level: filters.FlateLevel = .default,
};

pub const Error = document.Error || Writer.Error;

const RefMap = struct {
    map: []u32,

    fn mapFn(ctx: *anyopaque, r: Ref) ?Ref {
        const self: *RefMap = @ptrCast(@alignCast(ctx));
        if (r.num >= self.map.len) return null;
        const n = self.map[r.num];
        if (n == 0) return null;
        return .{ .num = n };
    }

    fn mapper(self: *RefMap) obj.RefMapper {
        return .{ .ctx = self, .mapFn = mapFn };
    }
};

/// Serialize `doc` and return the file bytes (allocated with `gpa`).
pub fn saveToBytes(doc: *Document, gpa: Allocator, opts: SaveOptions) Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try writeDocument(doc, gpa, &out.writer, opts);
    return out.toOwnedSlice();
}

pub fn save(doc: *Document, gpa: Allocator, w: *Writer, opts: SaveOptions) Error!void {
    const bytes = try saveToBytes(doc, gpa, opts);
    defer gpa.free(bytes);
    try w.writeAll(bytes);
    try w.flush();
}

/// `w` must be the writer of a `Writer.Allocating` that starts empty:
/// `w.end` is used as the byte offset of each object.
fn writeDocument(doc: *Document, gpa: Allocator, w: *Writer, opts: SaveOptions) Error!void {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    // 1. Reachability and renumbering
    const count = doc.objectCount();
    var refmap: RefMap = .{ .map = try scratch.alloc(u32, count) };
    @memset(refmap.map, 0);
    var order: std.ArrayList(u32) = .empty; // old object numbers, in output order
    var queue: std.ArrayList(u32) = .empty;
    // Pages that are not in the page tree any more (deleted) must not be
    // dragged back in through outlines, links or annotation /P entries.
    var gc: Gc = .{ .doc = doc, .scratch = scratch, .refmap = &refmap, .order = &order, .queue = &queue };
    if (doc.pages()) |pages| {
        for (pages) |p| try gc.live_pages.put(scratch, p.num, {});
        gc.filter_pages = true;
    } else |err| if (err == error.OutOfMemory) return err;
    for (doc.trailer.entries.items) |e| {
        if (std.mem.eql(u8, e.key, "Encrypt")) continue;
        try gc.visit(e.value);
    }
    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const o = try doc.get(.{ .num = queue.items[qi] });
        try gc.visit(o);
    }

    // 2. IDs, encryption, version
    const id = try makeId(doc, scratch, order.items.len);
    var security: ?*crypt.Security = null;
    const n_regular: u32 = @intCast(order.items.len);
    var next_num: u32 = n_regular + 1;
    var encrypt_num: u32 = 0;
    if (opts.encrypt) |eo| {
        security = try crypt.Security.create(scratch, eo, id[0]);
        encrypt_num = next_num;
        next_num += 1;
    }

    var version = opts.version orelse doc.version;
    if (opts.object_streams) version = maxVersion(version, .{ .major = 1, .minor = 5 });
    if (opts.encrypt) |eo| version = maxVersion(version, switch (eo.method) {
        .rc4_40 => .{ .major = 1, .minor = 1 },
        .rc4_128 => .{ .major = 1, .minor = 4 },
        .aes_128 => .{ .major = 1, .minor = 6 },
        .aes_256 => .{ .major = 1, .minor = 7 },
    });

    try w.print("%PDF-{d}.{d}\n%\xE2\xE3\xCF\xD3\n", .{ version.major, version.minor });

    // Offsets indexed by output object number; object streams and the
    // xref stream get numbers after the regular objects.
    var offsets: std.ArrayList(u64) = .empty;
    try offsets.appendNTimes(scratch, 0, next_num);
    const Packed = struct { stream: u32, index: u32 };
    var packed_at: std.ArrayList(?Packed) = .empty;
    try packed_at.appendNTimes(scratch, null, next_num);

    const sopts: obj.SerializeOptions = .{ .mapper = refmap.mapper() };

    // 3. Objects
    var packable: std.ArrayList(u32) = .empty;
    for (order.items, 0..) |old, i| {
        const new_num: u32 = @intCast(i + 1);
        const o = try doc.get(.{ .num = old });
        if (opts.object_streams and o != .stream) {
            try packable.append(scratch, new_num);
            continue;
        }
        offsets.items[new_num] = w.end;
        try writeIndirect(doc, scratch, w, .{ .num = new_num }, o, sopts, security, opts);
    }

    if (security) |sec| {
        offsets.items[encrypt_num] = w.end;
        const ed = try sec.toDict(scratch);
        try w.print("{d} 0 obj\n", .{encrypt_num});
        try obj.serializeDict(w, ed, .{});
        try w.writeAll("\nendobj\n");
    }

    // 4. Trailer
    const trailer = try Dict.create(scratch);
    if (doc.trailer.get("Root")) |r| try trailer.put(scratch, "Root", r);
    if (doc.trailer.get("Info")) |r| if (r == .ref) try trailer.put(scratch, "Info", r);
    try trailer.put(scratch, "ID", try Object.newArray(scratch, &.{
        .{ .string = .{ .bytes = id[0], .hex = true } },
        .{ .string = .{ .bytes = id[1], .hex = true } },
    }));
    if (security != null) {
        // The trailer is serialized through the old->new mapper, but /Encrypt
        // already has its output number: map it from a slot past the old objects.
        const m = try scratch.alloc(u32, count + 1);
        @memcpy(m[0..count], refmap.map);
        m[count] = encrypt_num;
        refmap.map = m;
        try trailer.put(scratch, "Encrypt", .{ .ref = .{ .num = count } });
    }

    if (!opts.object_streams) {
        const total = next_num;
        const xref_off = w.end;
        try w.print("xref\n0 {d}\n0000000000 65535 f\r\n", .{total});
        for (offsets.items[1..total]) |off| {
            if (off == 0) {
                try w.writeAll("0000000000 00000 f\r\n");
            } else try w.print("{d:0>10} 00000 n\r\n", .{off});
        }
        try trailer.put(scratch, "Size", Object.int(total));
        try w.writeAll("trailer\n");
        try obj.serializeDict(w, trailer, sopts);
        try w.print("\nstartxref\n{d}\n%%EOF\n", .{xref_off});
        return;
    }

    // 5. Object streams (groups of up to 100) and xref stream
    var gi: usize = 0;
    while (gi < packable.items.len) : (gi += 100) {
        const group = packable.items[gi..@min(gi + 100, packable.items.len)];
        const stm_num: u32 = @intCast(offsets.items.len);
        try offsets.append(scratch, 0);
        try packed_at.append(scratch, null);
        var header: Writer.Allocating = .init(scratch);
        var body: Writer.Allocating = .init(scratch);
        for (group, 0..) |new_num, k| {
            try header.writer.print("{d} {d} ", .{ new_num, body.writer.end });
            const o = try doc.get(.{ .num = order.items[new_num - 1] });
            try obj.serialize(&body.writer, o, sopts);
            try body.writer.writeByte('\n');
            packed_at.items[new_num] = .{ .stream = stm_num, .index = @intCast(k) };
        }
        const first = header.writer.end;
        try header.writer.writeAll(body.written());
        var data: []const u8 = try filters.flateEncode(scratch, header.written(), opts.flate_level);
        const sd = try Dict.create(scratch);
        try sd.put(scratch, "Type", .{ .name = "ObjStm" });
        try sd.put(scratch, "N", Object.int(group.len));
        try sd.put(scratch, "First", Object.int(first));
        try sd.put(scratch, "Filter", .{ .name = "FlateDecode" });
        if (security) |sec| data = try sec.encryptStream(scratch, .{ .num = stm_num }, sd, data);
        try sd.put(scratch, "Length", Object.int(data.len));
        offsets.items[stm_num] = w.end;
        try w.print("{d} 0 obj\n", .{stm_num});
        try obj.serializeDict(w, sd, .{});
        try w.writeAll("\nstream\n");
        try w.writeAll(data);
        try w.writeAll("\nendstream\nendobj\n");
    }

    const xref_num: u32 = @intCast(offsets.items.len);
    try offsets.append(scratch, 0);
    try packed_at.append(scratch, null);
    const size = xref_num + 1;
    const xref_off = w.end;
    offsets.items[xref_num] = xref_off;
    const off_width: u8 = if (xref_off <= 0xFFFF) 2 else if (xref_off <= 0xFFFFFF) 3 else if (xref_off <= 0xFFFFFFFF) 4 else 8;
    var rows: std.ArrayList(u8) = .empty;
    for (0..size) |n| {
        var typ: u8 = 0;
        var f2: u64 = 0;
        var f3: u16 = 0;
        if (n == 0) {
            f3 = 0xFFFF;
        } else if (packed_at.items[n]) |pk| {
            typ = 2;
            f2 = pk.stream;
            f3 = @intCast(pk.index);
        } else if (offsets.items[n] != 0) {
            typ = 1;
            f2 = offsets.items[n];
        }
        try rows.append(scratch, typ);
        var k: u8 = off_width;
        while (k > 0) {
            k -= 1;
            try rows.append(scratch, @truncate(f2 >> @intCast(@as(u32, k) * 8)));
        }
        try rows.append(scratch, @truncate(f3 >> 8));
        try rows.append(scratch, @truncate(f3));
    }
    const xdata = try filters.flateEncode(scratch, rows.items, opts.flate_level);
    try trailer.put(scratch, "Type", .{ .name = "XRef" });
    try trailer.put(scratch, "Size", Object.int(size));
    try trailer.put(scratch, "W", try Object.newArray(scratch, &.{ Object.int(1), Object.int(off_width), Object.int(2) }));
    try trailer.put(scratch, "Filter", .{ .name = "FlateDecode" });
    try trailer.put(scratch, "Length", Object.int(xdata.len));
    try w.print("{d} 0 obj\n", .{xref_num});
    try obj.serializeDict(w, trailer, sopts);
    try w.writeAll("\nstream\n");
    try w.writeAll(xdata);
    try w.print("\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{xref_off});
}

fn maxVersion(a: document.Version, b: document.Version) document.Version {
    return if (a.atLeast(b.major, b.minor)) a else b;
}

pub const IncrementalError = Error || error{DamagedDocument};

/// The file `doc` was opened from, followed by an incremental update
/// (ISO 32000-1 7.5.6) with every object added or changed since: the
/// original bytes stay as they are, so existing signatures remain valid.
/// Objects keep their numbers and generations, and are encrypted like the
/// rest of the file. The update ends with an xref stream when the file's
/// newest cross-reference section is one, a classic table otherwise.
/// Damaged (repaired) files have no reliable cross-reference chain to
/// extend and give error.DamagedDocument.
pub fn saveIncremental(doc: *Document, gpa: Allocator) IncrementalError![]u8 {
    if (doc.repaired) return error.DamagedDocument;
    const prev = doc.startXref() orelse return error.DamagedDocument;
    if (prev >= doc.data.len) return error.DamagedDocument;
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    try raiseCatalogVersion(doc);

    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll(doc.data);
    if (doc.data.len > 0 and doc.data[doc.data.len - 1] != '\n' and doc.data[doc.data.len - 1] != '\r') try w.writeByte('\n');

    const Entry = struct { num: u32, gen: u16, offset: u64 };
    var entries: std.ArrayList(Entry) = .empty;
    const count = doc.objectCount();
    var n: u32 = 1;
    while (n < count) : (n += 1) {
        const v = doc.loaded(n) orelse continue;
        if (doc.encrypt_num == n) continue; // the /Encrypt dictionary is never encrypted, nor changed
        if (doc.inFile(n)) {
            if (try sameObject(scratch, v, try doc.originalObject(n))) continue;
        } else if (v == .null) continue;
        const ref: Ref = .{ .num = n, .gen = doc.generation(n) };
        try entries.append(scratch, .{ .num = n, .gen = ref.gen, .offset = w.end });
        try writeIndirect(doc, scratch, w, ref, v, .{}, doc.security, .{});
    }

    const trailer = try Dict.create(scratch);
    for ([_][]const u8{ "Root", "Info", "Encrypt" }) |k| {
        if (doc.trailer.get(k)) |v| if (v == .ref) try trailer.put(scratch, k, v);
    }
    const id = try makeId(doc, scratch, count);
    try trailer.put(scratch, "ID", try Object.newArray(scratch, &.{
        .{ .string = .{ .bytes = id[0], .hex = true } },
        .{ .string = .{ .bytes = id[1], .hex = true } },
    }));
    try trailer.put(scratch, "Prev", Object.int(prev));
    var size: u64 = count;
    if (doc.trailer.getInt("Size")) |s| if (s > 0) {
        size = @max(size, @as(u64, @intCast(s)));
    };

    var p: usize = prev;
    while (p < doc.data.len and obj.isWhitespace(doc.data[p])) p += 1;
    if (std.mem.startsWith(u8, doc.data[p..], "xref")) {
        const xref_off = w.end;
        try w.writeAll("xref\n");
        var i: usize = 0;
        while (i < entries.items.len) {
            var j = i + 1;
            while (j < entries.items.len and entries.items[j].num == entries.items[j - 1].num + 1) j += 1;
            try w.print("{d} {d}\n", .{ entries.items[i].num, j - i });
            for (entries.items[i..j]) |e| try w.print("{d:0>10} {d:0>5} n\r\n", .{ e.offset, e.gen });
            i = j;
        }
        try trailer.put(scratch, "Size", Object.int(size));
        try w.writeAll("trailer\n");
        try obj.serializeDict(w, trailer, .{});
        try w.print("\nstartxref\n{d}\n%%EOF\n", .{xref_off});
        return out.toOwnedSlice();
    }

    // Cross-reference stream, itself the last object of the update.
    const xref_num: u32 = @intCast(size);
    const xref_off = w.end;
    try entries.append(scratch, .{ .num = xref_num, .gen = 0, .offset = xref_off });
    const off_width: u8 = if (xref_off <= 0xFFFFFF) 3 else if (xref_off <= 0xFFFFFFFF) 4 else 8;
    var rows: std.ArrayList(u8) = .empty;
    const index = try scratch.create(obj.Array);
    index.* = .empty;
    var i: usize = 0;
    while (i < entries.items.len) {
        var j = i + 1;
        while (j < entries.items.len and entries.items[j].num == entries.items[j - 1].num + 1) j += 1;
        try index.append(scratch, Object.int(entries.items[i].num));
        try index.append(scratch, Object.int(j - i));
        for (entries.items[i..j]) |e| {
            try rows.append(scratch, 1);
            var k: u8 = off_width;
            while (k > 0) {
                k -= 1;
                try rows.append(scratch, @truncate(e.offset >> @intCast(@as(u32, k) * 8)));
            }
            try rows.append(scratch, @truncate(e.gen >> 8));
            try rows.append(scratch, @truncate(e.gen));
        }
        i = j;
    }
    const xdata = try filters.flateEncode(scratch, rows.items, .default);
    try trailer.put(scratch, "Type", .{ .name = "XRef" });
    try trailer.put(scratch, "Size", Object.int(xref_num + 1));
    try trailer.put(scratch, "Index", .{ .array = index });
    try trailer.put(scratch, "W", try Object.newArray(scratch, &.{ Object.int(1), Object.int(off_width), Object.int(2) }));
    try trailer.put(scratch, "Filter", .{ .name = "FlateDecode" });
    try trailer.put(scratch, "Length", Object.int(xdata.len));
    try w.print("{d} 0 obj\n", .{xref_num});
    try obj.serializeDict(w, trailer, .{});
    try w.writeAll("\nstream\n");
    try w.writeAll(xdata);
    try w.print("\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{xref_off});
    return out.toOwnedSlice();
}

/// Same serialization and, for streams, the same data.
fn sameObject(scratch: Allocator, a: Object, b: Object) Error!bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    if (a == .stream and !std.mem.eql(u8, a.stream.data, b.stream.data)) return false;
    const sa = try obj.toOwnedString(scratch, a);
    const sb = try obj.toOwnedString(scratch, b);
    return std.mem.eql(u8, sa, sb);
}

/// An update cannot change the header, so a version raised by edits goes
/// into the catalog's /Version.
fn raiseCatalogVersion(doc: *Document) Error!void {
    var file: document.Version = .{ .major = 1, .minor = 0 };
    if (doc.data.len >= 8 and std.ascii.isDigit(doc.data[5]) and std.ascii.isDigit(doc.data[7])) {
        file = .{ .major = doc.data[5] - '0', .minor = doc.data[7] - '0' };
    }
    const cat = try doc.catalog();
    if (cat.getName("Version")) |v| {
        if (v.len >= 3 and std.ascii.isDigit(v[0]) and std.ascii.isDigit(v[2])) file = maxVersion(file, .{ .major = v[0] - '0', .minor = v[2] - '0' });
    }
    if (file.atLeast(doc.version.major, doc.version.minor)) return;
    const a = doc.allocator();
    try cat.put(a, "Version", .{ .name = try std.fmt.allocPrint(a, "{d}.{d}", .{ doc.version.major, doc.version.minor }) });
}

/// Reachability walk that assigns output numbers to referenced objects.
const Gc = struct {
    doc: *Document,
    scratch: Allocator,
    refmap: *RefMap,
    order: *std.ArrayList(u32),
    queue: *std.ArrayList(u32),
    live_pages: std.AutoHashMapUnmanaged(u32, void) = .empty,
    filter_pages: bool = false,

    fn visit(gc: *Gc, o: Object) Error!void {
        switch (o) {
            .ref => |r| {
                if (r.num == 0 or r.num >= gc.refmap.map.len) return;
                if (gc.refmap.map[r.num] != 0) return;
                const target = try gc.doc.get(r);
                if (target == .null) return; // dangling: written as null
                if (gc.filter_pages and !gc.live_pages.contains(r.num)) {
                    if (target.asDict()) |d| if (d.isType("Page")) return;
                }
                try gc.order.append(gc.scratch, r.num);
                gc.refmap.map[r.num] = @intCast(gc.order.items.len);
                try gc.queue.append(gc.scratch, r.num);
            },
            .array => |a| for (a.items) |item| try gc.visit(item),
            .dict => |d| for (d.entries.items) |e| try gc.visit(e.value),
            .stream => |s| for (s.dict.entries.items) |e| try gc.visit(e.value),
            else => {},
        }
    }
};

fn writeIndirect(
    doc: *Document,
    scratch: Allocator,
    w: *Writer,
    ref: Ref,
    o_in: Object,
    sopts: obj.SerializeOptions,
    security: ?*crypt.Security,
    opts: SaveOptions,
) Error!void {
    var o = o_in;
    if (security) |sec| o = try encryptStrings(scratch, sec, ref, o);
    try w.print("{d} {d} obj\n", .{ ref.num, ref.gen });
    switch (o) {
        .stream => |s| {
            var data = s.data;
            const d = try obj.cloneDict(scratch, s.dict);
            const is_meta = d.isType("Metadata");
            const has_filter = d.contains("Filter");
            if (opts.uncompress and has_filter) {
                if (doc.decodeStreamPartial(s)) |res| {
                    if (res.remaining.len == 0) {
                        data = res.data;
                        _ = d.remove("Filter");
                        _ = d.remove("DecodeParms");
                    }
                } else |err| if (err == error.OutOfMemory) return err;
            } else if (opts.compress and !opts.uncompress and !has_filter and !is_meta and data.len > 64) {
                const enc = try filters.flateEncode(scratch, data, opts.flate_level);
                if (enc.len < data.len) {
                    data = enc;
                    try d.put(scratch, "Filter", .{ .name = "FlateDecode" });
                    _ = d.remove("DecodeParms");
                }
            }
            _ = d.remove("DL");
            if (security) |sec| {
                const skip = is_meta and opts.encrypt != null and !opts.encrypt.?.encrypt_metadata;
                if (!skip) data = try sec.encryptStream(scratch, ref, d, data);
            }
            try d.put(scratch, "Length", Object.int(data.len));
            try obj.serializeDict(w, d, sopts);
            try w.writeAll("\nstream\n");
            try w.writeAll(data);
            try w.writeAll("\nendstream\nendobj\n");
        },
        else => {
            try obj.serialize(w, o, sopts);
            try w.writeAll("\nendobj\n");
        },
    }
}

/// Copy `o` with every string encrypted for object `ref`.
fn encryptStrings(scratch: Allocator, sec: *crypt.Security, ref: Ref, o: Object) Error!Object {
    return switch (o) {
        .string => |s| .{ .string = .{ .bytes = try sec.encryptString(scratch, ref, s.bytes), .hex = true } },
        .array => |a| blk: {
            const na = try scratch.create(obj.Array);
            na.* = .empty;
            for (a.items) |item| try na.append(scratch, try encryptStrings(scratch, sec, ref, item));
            break :blk .{ .array = na };
        },
        .dict => |d| .{ .dict = try encryptDictStrings(scratch, sec, ref, d) },
        .stream => |s| blk: {
            const ns = try scratch.create(obj.Stream);
            ns.* = .{ .dict = try encryptDictStrings(scratch, sec, ref, s.dict), .data = s.data };
            break :blk .{ .stream = ns };
        },
        else => o,
    };
}

fn encryptDictStrings(scratch: Allocator, sec: *crypt.Security, ref: Ref, d: *const Dict) Error!*Dict {
    const nd = try Dict.create(scratch);
    const is_sig = d.isType("Sig") or d.contains("ByteRange");
    for (d.entries.items) |e| {
        const v = if (is_sig and std.mem.eql(u8, e.key, "Contents")) e.value else try encryptStrings(scratch, sec, ref, e.value);
        try nd.entries.append(scratch, .{ .key = e.key, .value = v });
    }
    return nd;
}

/// File identifier: keep the permanent part when present, derive the
/// changing part from the document content.
fn makeId(doc: *Document, scratch: Allocator, n_objects: usize) Error![2][]const u8 {
    var h = std.crypto.hash.Md5.init(.{});
    h.update(doc.data[0..@min(doc.data.len, 4096)]);
    var buf: [32]u8 = undefined;
    h.update(std.fmt.bufPrint(&buf, "{d}:{d}", .{ n_objects, doc.data.len }) catch "");
    if (doc.info() catch null) |info| {
        const s = obj.toOwnedString(scratch, .{ .dict = info }) catch "";
        h.update(s);
    }
    var digest: [16]u8 = undefined;
    h.final(&digest);
    const changing = try scratch.dupe(u8, &digest);
    var permanent: []const u8 = changing;
    if (doc.trailer.get("ID")) |idv| if (idv.asArray()) |ida| {
        if (ida.items.len > 0) if (ida.items[0].asString()) |s| {
            if (s.len > 0) permanent = s;
        };
    };
    return .{ permanent, changing };
}

test "incremental update keeps the original bytes" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = try document.buildTestPdf(gpa, 2);
    defer gpa.free(plain);
    // Once as written (classic xref table), once rewritten with an xref stream.
    const doc0 = try Document.open(gpa, plain, .{});
    const packed_bytes = try saveToBytes(doc0, gpa, .{ .object_streams = true });
    doc0.deinit();
    defer gpa.free(packed_bytes);

    for ([_][]const u8{ plain, packed_bytes }, [_]bool{ false, true }) |input, xref_stream| {
        const doc = try Document.open(gpa, input, .{});
        defer doc.deinit();
        const page = try doc.pageDict(1);
        try page.put(doc.allocator(), "Rotate", Object.int(90));
        const note = try doc.add(Object.str("added"));
        try (try doc.catalog()).put(doc.allocator(), "Note", .{ .ref = note });
        // Loaded but unchanged objects are not rewritten.
        _ = try doc.pageDict(0);

        const out = try saveIncremental(doc, gpa);
        defer gpa.free(out);
        try t.expect(std.mem.startsWith(u8, out, input));
        const update = out[input.len..];
        try t.expectEqual(xref_stream, std.mem.indexOf(u8, update, "/Type/XRef") != null);
        try t.expect(std.mem.indexOf(u8, update, "/Prev") != null);
        try t.expectEqual(@as(usize, 3), std.mem.count(u8, update, " obj\n") - @intFromBool(xref_stream));

        const again = try Document.open(gpa, out, .{});
        defer again.deinit();
        try t.expect(!again.repaired);
        try t.expectEqual(@as(i64, 90), try again.pageRotation(try again.pageDict(1)));
        try t.expectEqual(@as(i64, 0), try again.pageRotation(try again.pageDict(0)));
        const cat = try again.catalog();
        try t.expectEqualStrings("added", (try again.getString(cat, "Note")).?);
    }
}
