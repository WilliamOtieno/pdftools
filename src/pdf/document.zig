//! A PDF document: lazy object loading over the cross-reference data, object
//! streams, decryption, repair of damaged files, page tree access, and
//! in-memory modification. Serialization lives in writer.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const obj = @import("object.zig");
const parser_mod = @import("parser.zig");
const lexer = @import("lexer.zig");
const filters = @import("filters.zig");
const crypt = @import("crypt.zig");
const xfaproto = @import("xfaproto.zig");

const Object = obj.Object;
const Ref = obj.Ref;
const Dict = obj.Dict;
const Array = obj.Array;
const Stream = obj.Stream;
const Parser = parser_mod.Parser;

pub const Error = error{
    NoCatalog,
    InvalidXref,
    InvalidPageTree,
    NotAPdf,
    PageOutOfRange,
} || parser_mod.Error || filters.Error || crypt.Error;

pub const XrefEntry = union(enum) {
    free,
    offset: u64,
    compressed: struct { stream: u32, index: u32 },
};

const Slot = struct {
    entry: XrefEntry = .free,
    gen: u16 = 0,
    /// Set once some xref section (newest first) has described this object.
    defined: bool = false,
    value: ?Object = null,
    loading: bool = false,
};

const ObjStm = struct {
    data: []const u8,
    first: usize,
    nums: []u32,
    offsets: []usize,
};

pub const Version = struct {
    major: u8 = 1,
    minor: u8 = 7,

    pub fn atLeast(v: Version, major: u8, minor: u8) bool {
        return v.major > major or (v.major == major and v.minor >= minor);
    }
};

pub const OpenOptions = struct {
    password: []const u8 = "",
    /// Decrypt with this (another revision of the same file, opened
    /// already) instead of deriving the key from `password`. It must
    /// outlive the document.
    security: ?*crypt.Security = null,
    /// Keep a reference to the caller's bytes instead of copying them.
    borrow: bool = false,
};

/// Highest object number we accept from damaged files.
const max_object_number = 8_388_607;

/// Loads nested in one another: an object stream's /Length, /Filter or
/// /DecodeParms, or a stream's indirect /Length, loads another object
/// while loading one. A chain of them deeper than this fails (as a null
/// object) instead of overflowing the stack.
const max_load_depth = 64;

/// Most bytes stream decoding may produce for one document, all streams
/// together (and at least this): max(max_decoded_floor, file size *
/// max_decoded_ratio). Each stream is bounded by filters.chainLimit, but
/// thousands of small compressed streams were not.
const max_decoded_floor: u64 = 512 << 20;
const max_decoded_ratio = 64;

/// Most bytes of decoded content `pageContents` returns for one page, as
/// much as the renderer interprets (interp.max_content_bytes).
pub const max_page_contents = 256 << 20;

pub const Document = struct {
    gpa: Allocator,
    arena_state: std.heap.ArenaAllocator,
    data: []const u8 = "",
    version: Version = .{},
    slots: std.ArrayList(Slot) = .empty,
    trailer: *Dict = undefined,
    security: ?*crypt.Security = null,
    /// Object number of the /Encrypt dictionary (never decrypted).
    encrypt_num: ?u32 = null,
    objstms: std.AutoHashMapUnmanaged(u32, ObjStm) = .empty,
    page_cache: ?[]Ref = null,
    repaired: bool = false,
    /// Offset of the last "num gen obj" header of each object number, for
    /// objects whose xref offset is wrong; built on the first miss.
    headers: ?std.AutoHashMapUnmanaged(u32, usize) = null,
    endstream_cache: parser_mod.EndstreamCache = .{},
    /// Sorted file offsets of the objects in the xref (see `objectEnd`);
    /// rebuilt after the xref changes.
    object_offsets: ?[]u64 = null,
    /// Where the template fragments of its XFA form (`usehref` to other
    /// files) are read from; null: they are left out. The CLI and the
    /// editor set it after opening the document.
    xfa_fragments: ?*const xfaproto.Fragments = null,
    /// Loads in progress, nested (max_load_depth).
    load_depth: u32 = 0,
    /// Bytes stream decoding has produced so far (see decodeBudget).
    decoded_bytes: u64 = 0,

    // Construction

    /// Parse a PDF from memory.
    pub fn open(gpa: Allocator, bytes: []const u8, opts: OpenOptions) Error!*Document {
        const doc = try gpa.create(Document);
        errdefer gpa.destroy(doc);
        doc.* = .{ .gpa = gpa, .arena_state = .init(gpa) };
        errdefer doc.arena_state.deinit();
        const a = doc.allocator();

        const start = std.mem.indexOf(u8, bytes[0..@min(bytes.len, 4096)], "%PDF-") orelse
            (std.mem.indexOf(u8, bytes[0..@min(bytes.len, 4096)], "%FDF-") orelse return error.NotAPdf);
        const body = bytes[start..];
        doc.data = if (opts.borrow) body else try a.dupe(u8, body);
        if (doc.data.len >= 8 and doc.data[5] >= '1' and doc.data[5] <= '9' and doc.data[6] == '.') {
            doc.version = .{ .major = doc.data[5] - '0', .minor = if (doc.data[7] >= '0' and doc.data[7] <= '9') doc.data[7] - '0' else 0 };
        }

        doc.loadXref() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try doc.repair(),
        };

        try doc.setupSecurity(opts.password, opts.security);

        if (!doc.catalogLooksValid()) {
            if (doc.repaired) return error.NoCatalog;
            try doc.repair();
            try doc.setupSecurity(opts.password, opts.security);
            if (!doc.catalogLooksValid()) return error.NoCatalog;
        }
        if (doc.repaired) try doc.registerObjStmMembers();

        // A catalog /Version overrides the header when newer.
        if (doc.catalog() catch null) |cat| {
            if (cat.getName("Version")) |v| {
                if (v.len >= 3 and v[1] == '.' and std.ascii.isDigit(v[0]) and std.ascii.isDigit(v[2])) {
                    const nv: Version = .{ .major = v[0] - '0', .minor = v[2] - '0' };
                    if (nv.atLeast(doc.version.major, doc.version.minor)) doc.version = nv;
                }
            }
        }
        return doc;
    }

    /// A new, empty document with a catalog and an empty page tree.
    pub fn create(gpa: Allocator) Error!*Document {
        const doc = try gpa.create(Document);
        errdefer gpa.destroy(doc);
        doc.* = .{ .gpa = gpa, .arena_state = .init(gpa) };
        errdefer doc.arena_state.deinit();
        const a = doc.allocator();
        doc.trailer = try Dict.create(a);
        try doc.slots.append(a, .{ .defined = true, .gen = 65535 });

        const pages_dict = try Dict.create(a);
        try pages_dict.put(a, "Type", .{ .name = "Pages" });
        try pages_dict.put(a, "Kids", try Object.newArray(a, &.{}));
        try pages_dict.put(a, "Count", Object.int(0));
        const pages_ref = try doc.add(.{ .dict = pages_dict });

        const cat = try Dict.create(a);
        try cat.put(a, "Type", .{ .name = "Catalog" });
        try cat.put(a, "Pages", .{ .ref = pages_ref });
        const cat_ref = try doc.add(.{ .dict = cat });
        try doc.trailer.put(a, "Root", .{ .ref = cat_ref });
        return doc;
    }

    pub fn deinit(doc: *Document) void {
        const gpa = doc.gpa;
        doc.arena_state.deinit();
        gpa.destroy(doc);
    }

    /// The document arena. Everything attached to the document must be
    /// allocated from here.
    pub fn allocator(doc: *Document) Allocator {
        return doc.arena_state.allocator();
    }

    pub fn isEncrypted(doc: *const Document) bool {
        return doc.security != null;
    }

    // Object access

    pub fn objectCount(doc: *const Document) u32 {
        return @intCast(doc.slots.items.len);
    }

    /// Load an indirect object. Missing or free objects are `null`.
    pub fn get(doc: *Document, ref: Ref) Error!Object {
        return doc.load(ref.num);
    }

    pub fn resolve(doc: *Document, o: Object) Error!Object {
        var cur = o;
        var depth: usize = 0;
        while (cur == .ref) : (depth += 1) {
            if (depth > 32) return .null;
            cur = try doc.load(cur.ref.num);
        }
        return cur;
    }

    /// Store a new indirect object and return its reference.
    pub fn add(doc: *Document, o: Object) Error!Ref {
        const a = doc.allocator();
        if (doc.slots.items.len == 0) try doc.slots.append(a, .{ .defined = true, .gen = 65535 });
        const num: u32 = @intCast(doc.slots.items.len);
        try doc.slots.append(a, .{ .defined = true, .value = o, .entry = .free });
        return .{ .num = num };
    }

    /// Replace an indirect object's value.
    pub fn set(doc: *Document, ref: Ref, o: Object) Error!void {
        try doc.ensureSlot(ref.num);
        const slot = &doc.slots.items[ref.num];
        slot.value = o;
        slot.defined = true;
    }

    fn ensureSlot(doc: *Document, num: u32) Allocator.Error!void {
        if (num < doc.slots.items.len) return;
        try doc.slots.appendNTimes(doc.allocator(), .{}, num + 1 - doc.slots.items.len);
    }

    fn load(doc: *Document, num: u32) Error!Object {
        if (num == 0 or num >= doc.slots.items.len) return .null;
        const slot = &doc.slots.items[num];
        if (slot.value) |v| return v;
        if (slot.loading) return .null; // reference cycle through /Length etc.
        // Too deep a chain: null, and not remembered (the object may load
        // when asked for from less deep).
        if (doc.load_depth >= max_load_depth) return .null;
        doc.load_depth += 1;
        defer doc.load_depth -= 1;
        slot.loading = true;
        defer doc.slots.items[num].loading = false;

        const entry = slot.entry;
        const value: Object = switch (entry) {
            .free => .null,
            .offset => |off| doc.loadAtOffset(num, off) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => .null,
            },
            .compressed => |c| doc.loadCompressed(num, c.stream, c.index) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => .null,
            },
        };
        doc.slots.items[num].value = value;
        return value;
    }

    /// Object `num` parsed afresh from the file, ignoring the cached value
    /// (which edits may have changed in place). Null for objects the file
    /// does not define. Used to find what an incremental update must write.
    pub fn originalObject(doc: *Document, num: u32) Error!Object {
        if (num == 0 or num >= doc.slots.items.len) return .null;
        return switch (doc.slots.items[num].entry) {
            .free => .null,
            .offset => |off| doc.loadAtOffset(num, off) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => .null,
            },
            .compressed => |c| doc.loadCompressed(num, c.stream, c.index) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => .null,
            },
        };
    }

    /// Whether the file defines object `num` (as opposed to an object
    /// added since opening, or a free entry).
    pub fn inFile(doc: *const Document, num: u32) bool {
        return num < doc.slots.items.len and doc.slots.items[num].entry != .free;
    }

    /// Generation number of object `num` in the file (0 for new objects).
    pub fn generation(doc: *const Document, num: u32) u16 {
        if (!doc.inFile(num)) return 0;
        return doc.slots.items[num].gen;
    }

    /// The cached value of object `num`, if it was loaded or added.
    pub fn loaded(doc: *const Document, num: u32) ?Object {
        if (num >= doc.slots.items.len) return null;
        return doc.slots.items[num].value;
    }

    /// Offset of the newest cross-reference section ("startxref").
    pub fn startXref(doc: *Document) ?u64 {
        return doc.findStartXref();
    }

    fn lengthResolver(doc: *Document) parser_mod.LengthResolver {
        return .{ .ctx = doc, .resolveFn = resolveLengthCb };
    }

    fn resolveLengthCb(ctx: *anyopaque, r: Ref) ?i64 {
        const doc: *Document = @ptrCast(@alignCast(ctx));
        const v = doc.load(r.num) catch return null;
        return v.asInt();
    }

    fn loadAtOffset(doc: *Document, num: u32, off: u64) Error!Object {
        if (off < doc.data.len) {
            if (doc.parseIndirectAt(@intCast(off))) |io| {
                if (io.ref.num == num) return doc.decryptLoaded(io.ref, io.object);
            } else |err| if (err == error.OutOfMemory) return err;
        }
        // Offset is wrong: look for "num gen obj" in the file.
        const pos = (try doc.findObjectHeader(num)) orelse return .null;
        const io = try doc.parseIndirectAt(pos);
        return doc.decryptLoaded(io.ref, io.object);
    }

    fn parseIndirectAt(doc: *Document, pos: usize) Error!parser_mod.IndirectObject {
        var p = Parser.initAt(doc.allocator(), doc.data, pos);
        p.length_resolver = doc.lengthResolver();
        p.endstream_cache = &doc.endstream_cache;
        p.lex.object_end = try doc.objectEnd(pos);
        return p.parseIndirect();
    }

    /// Where the object at `pos` ends at the latest: the next offset the
    /// xref gives for any object (objects in a file do not overlap).
    fn objectEnd(doc: *Document, pos: usize) Allocator.Error!usize {
        const offsets = doc.object_offsets orelse blk: {
            var list: std.ArrayList(u64) = .empty;
            for (doc.slots.items) |slot| switch (slot.entry) {
                .offset => |o| try list.append(doc.allocator(), o),
                else => {},
            };
            std.mem.sort(u64, list.items, {}, std.sort.asc(u64));
            doc.object_offsets = list.items;
            break :blk list.items;
        };
        const i = std.sort.upperBound(u64, offsets, @as(u64, pos), struct {
            fn order(key: u64, item: u64) std.math.Order {
                return std.math.order(key, item);
            }
        }.order);
        return if (i < offsets.len) @intCast(@min(offsets[i], std.math.maxInt(usize))) else std.math.maxInt(usize);
    }

    /// Find the last "num gen obj" header for `num` (the newest revision).
    /// The whole file is indexed once: searching it again for every
    /// misplaced object took quadratic time.
    fn findObjectHeader(doc: *Document, num: u32) Allocator.Error!?usize {
        if (doc.headers == null) doc.headers = try doc.indexObjectHeaders();
        return doc.headers.?.get(num);
    }

    fn indexObjectHeaders(doc: *Document) Allocator.Error!std.AutoHashMapUnmanaged(u32, usize) {
        const data = doc.data;
        var map: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, data, i, "obj")) |o| : (i = o + 3) {
            // Backwards from "obj": [ws] gen-digits ws+ num-digits.
            var k = o;
            while (k > 0 and obj.isWhitespace(data[k - 1])) k -= 1;
            const gen_end = k;
            while (k > 0 and std.ascii.isDigit(data[k - 1])) k -= 1;
            if (k == gen_end or k == 0 or !obj.isWhitespace(data[k - 1])) continue;
            while (k > 0 and obj.isWhitespace(data[k - 1])) k -= 1;
            const num_end = k;
            while (k > 0 and std.ascii.isDigit(data[k - 1])) k -= 1;
            const digits = data[k..num_end];
            if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) continue;
            const num = std.fmt.parseInt(u32, digits, 10) catch continue;
            try map.put(doc.allocator(), num, k); // later headers win
        }
        return map;
    }

    fn decryptLoaded(doc: *Document, ref: Ref, o: Object) Error!Object {
        const sec = doc.security orelse return o;
        if (doc.encrypt_num) |en| if (en == ref.num) return o;
        try doc.decryptObject(sec, ref, o, 0);
        return o;
    }

    fn decryptObject(doc: *Document, sec: *crypt.Security, ref: Ref, o: Object, depth: usize) Error!void {
        if (depth > 64) return;
        const a = doc.allocator();
        switch (o) {
            .array => |arr| for (arr.items) |*item| {
                if (item.* == .string) {
                    item.string.bytes = try sec.decryptString(a, ref, item.string.bytes);
                } else try doc.decryptObject(sec, ref, item.*, depth + 1);
            },
            .dict => |d| try doc.decryptDict(sec, ref, d, depth),
            .stream => |s| {
                if (s.dict.isType("XRef")) return;
                try doc.decryptDict(sec, ref, s.dict, depth);
                s.data = try sec.decryptStream(a, ref, s.dict, s.data);
            },
            else => {},
        }
    }

    fn decryptDict(doc: *Document, sec: *crypt.Security, ref: Ref, d: *Dict, depth: usize) Error!void {
        const a = doc.allocator();
        const is_sig = d.isType("Sig") or d.isType("DocTimeStamp") or d.contains("ByteRange");
        for (d.entries.items) |*e| {
            if (e.value == .string) {
                if (is_sig and std.mem.eql(u8, e.key, "Contents")) continue;
                e.value.string.bytes = try sec.decryptString(a, ref, e.value.string.bytes);
            } else try doc.decryptObject(sec, ref, e.value, depth + 1);
        }
    }

    fn loadCompressed(doc: *Document, num: u32, stream_num: u32, index: u32) Error!Object {
        const os = try doc.getObjStm(stream_num);
        var off: ?usize = null;
        if (index < os.nums.len and os.nums[index] == num) {
            off = os.offsets[index];
        } else {
            for (os.nums, 0..) |n, i| if (n == num) {
                off = os.offsets[i];
            };
        }
        const o = off orelse return .null;
        if (os.first + o >= os.data.len) return .null;
        var p = Parser.initAt(doc.allocator(), os.data, os.first + o);
        p.length_resolver = doc.lengthResolver();
        return p.parseObject();
    }

    fn getObjStm(doc: *Document, num: u32) Error!*ObjStm {
        if (doc.objstms.getPtr(num)) |p| return p;
        const os = doc.readObjStm(num) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Remembered as empty: each of its objects would otherwise
            // decode it again.
            else => ObjStm{ .data = "", .first = 0, .nums = &.{}, .offsets = &.{} },
        };
        try doc.objstms.put(doc.allocator(), num, os);
        return doc.objstms.getPtr(num).?;
    }

    fn readObjStm(doc: *Document, num: u32) Error!ObjStm {
        const a = doc.allocator();
        const o = try doc.load(num);
        const s = o.asStream() orelse return error.SyntaxError;
        const data = try doc.decodeStream(s);
        const first: usize = @intCast(std.math.clamp(s.dict.getInt("First") orelse 0, 0, @as(i64, @intCast(data.len))));
        // Each entry takes at least four bytes of the header ("1 0 ").
        const n: usize = @min(@as(usize, @intCast(std.math.clamp(s.dict.getInt("N") orelse 0, 0, 1 << 20))), first / 4 + 1);
        var nums = try a.alloc(u32, n);
        var offsets = try a.alloc(usize, n);
        var lx = lexer.Lexer.init(a, data[0..first]);
        var count: usize = 0;
        while (count < n) : (count += 1) {
            const t1 = try lx.next();
            const t2 = try lx.next();
            if (t1 != .integer or t2 != .integer) break;
            nums[count] = @intCast(std.math.clamp(t1.integer, 0, max_object_number));
            offsets[count] = @intCast(std.math.clamp(t2.integer, 0, @as(i64, @intCast(data.len))));
        }
        nums = nums[0..count];
        offsets = offsets[0..count];
        return .{ .data = data, .first = first, .nums = nums, .offsets = offsets };
    }

    // Typed accessors (resolve references)

    /// Resolved value of `d[key]`; null when absent or null.
    pub fn getObj(doc: *Document, d: *const Dict, key: []const u8) Error!?Object {
        const v = d.get(key) orelse return null;
        const r = try doc.resolve(v);
        return if (r == .null) null else r;
    }

    pub fn getDict(doc: *Document, d: *const Dict, key: []const u8) Error!?*Dict {
        const v = (try doc.getObj(d, key)) orelse return null;
        return v.asDict();
    }

    pub fn getArray(doc: *Document, d: *const Dict, key: []const u8) Error!?*Array {
        const v = (try doc.getObj(d, key)) orelse return null;
        return v.asArray();
    }

    pub fn getStream(doc: *Document, d: *const Dict, key: []const u8) Error!?*Stream {
        const v = (try doc.getObj(d, key)) orelse return null;
        return v.asStream();
    }

    pub fn getName(doc: *Document, d: *const Dict, key: []const u8) Error!?[]const u8 {
        const v = (try doc.getObj(d, key)) orelse return null;
        return v.asName();
    }

    pub fn getString(doc: *Document, d: *const Dict, key: []const u8) Error!?[]const u8 {
        const v = (try doc.getObj(d, key)) orelse return null;
        return v.asString();
    }

    pub fn getNumber(doc: *Document, d: *const Dict, key: []const u8) Error!?f64 {
        const v = (try doc.getObj(d, key)) orelse return null;
        return v.asNumber();
    }

    pub fn getInt(doc: *Document, d: *const Dict, key: []const u8) Error!?i64 {
        const v = (try doc.getObj(d, key)) orelse return null;
        return v.asInt();
    }

    pub fn getBool(doc: *Document, d: *const Dict, key: []const u8) Error!?bool {
        const v = (try doc.getObj(d, key)) orelse return null;
        return v.asBool();
    }

    pub fn resolveDict(doc: *Document, o: Object) Error!?*Dict {
        return (try doc.resolve(o)).asDict();
    }

    pub fn resolveArray(doc: *Document, o: Object) Error!?*Array {
        return (try doc.resolve(o)).asArray();
    }

    /// Resolved rectangle `d[key]`, normalized.
    pub fn getRect(doc: *Document, d: *const Dict, key: []const u8) Error!?[4]f64 {
        const arr = (try doc.getArray(d, key)) orelse return null;
        if (arr.items.len < 4) return null;
        var r: [4]f64 = undefined;
        for (0..4) |i| r[i] = (try doc.resolve(arr.items[i])).asNumber() orelse return null;
        return .{ @min(r[0], r[2]), @min(r[1], r[3]), @max(r[0], r[2]), @max(r[1], r[3]) };
    }

    // Streams

    /// Resolved filter chain of a stream.
    pub fn streamFilters(doc: *Document, d: *const Dict) Error![]filters.Spec {
        const a = doc.allocator();
        const fv = (try doc.getObj(d, "Filter")) orelse (try doc.getObj(d, "F")) orelse return &.{};
        const pv = (try doc.getObj(d, "DecodeParms")) orelse (try doc.getObj(d, "DP"));
        var specs: std.ArrayList(filters.Spec) = .empty;
        switch (fv) {
            .name => |n| {
                const f = filters.Filter.fromName(n) orelse return error.UnsupportedFilter;
                try specs.append(a, .{ .filter = f, .parms = if (pv) |p| p.asDict() else null });
            },
            .array => |arr| for (arr.items, 0..) |item, i| {
                const n = (try doc.resolve(item)).asName() orelse continue;
                const f = filters.Filter.fromName(n) orelse return error.UnsupportedFilter;
                var parms: ?*const Dict = null;
                if (pv) |p| if (p.asArray()) |parr| {
                    if (i < parr.items.len) parms = (try doc.resolve(parr.items[i])).asDict();
                };
                try specs.append(a, .{ .filter = f, .parms = parms });
            },
            else => {},
        }
        return specs.toOwnedSlice(a);
    }

    /// Fully decode a stream. Fails with UnsupportedFilter for image codecs.
    pub fn decodeStream(doc: *Document, s: *const Stream) Error![]const u8 {
        return doc.decodeStreamIn(doc.allocator(), s, std.math.maxInt(usize));
    }

    /// Decode as far as possible, stopping before image codecs.
    pub fn decodeStreamPartial(doc: *Document, s: *const Stream) Error!filters.DecodeResult {
        const specs = try doc.streamFilters(s.dict);
        if (specs.len == 0) return .{ .data = s.data, .remaining = &.{} };
        return doc.decodeCharged(doc.allocator(), s.data, specs, std.math.maxInt(usize));
    }

    /// decodeStream into `alloc` (decoding may leave garbage there: use an
    /// arena), failing as corrupt past `limit` bytes.
    pub fn decodeStreamIn(doc: *Document, alloc: Allocator, s: *const Stream, limit: usize) Error![]const u8 {
        const specs = try doc.streamFilters(s.dict);
        if (specs.len == 0) return s.data;
        const res = try doc.decodeCharged(alloc, s.data, specs, limit);
        if (res.remaining.len != 0) return error.UnsupportedFilter;
        return res.data;
    }

    /// Bytes stream decoding may still produce for this document: decoding
    /// fails as corrupt once the budget is spent. Every stream decoded
    /// costs, wherever the result goes (the time is spent all the same).
    pub fn decodeBudget(doc: *const Document) u64 {
        const total = @max(max_decoded_floor, @as(u64, doc.data.len) *| max_decoded_ratio);
        return total -| doc.decoded_bytes;
    }

    fn decodeCharged(doc: *Document, alloc: Allocator, data: []const u8, specs: []const filters.Spec, limit: usize) Error!filters.DecodeResult {
        const left: usize = @intCast(@min(doc.decodeBudget(), limit));
        var spent: usize = 0;
        defer doc.decoded_bytes +|= spent;
        return filters.decodeChainMetered(alloc, data, specs, left, &spent);
    }

    /// Create a new stream object holding `data` (unencoded).
    pub fn addStream(doc: *Document, dict: ?*Dict, data: []const u8) Error!Ref {
        return doc.add(try Object.newStream(doc.allocator(), dict, data));
    }

    // Catalog, info, pages

    pub fn catalog(doc: *Document) Error!*Dict {
        return (try doc.getDict(doc.trailer, "Root")) orelse error.NoCatalog;
    }

    pub fn info(doc: *Document) Error!?*Dict {
        return doc.getDict(doc.trailer, "Info");
    }

    pub fn ensureInfo(doc: *Document) Error!*Dict {
        if (try doc.info()) |d| return d;
        const a = doc.allocator();
        const d = try Dict.create(a);
        const r = try doc.add(.{ .dict = d });
        try doc.trailer.put(a, "Info", .{ .ref = r });
        return d;
    }

    fn catalogLooksValid(doc: *Document) bool {
        const cat = doc.catalog() catch return false;
        const pages_v = doc.getDict(cat, "Pages") catch return false;
        return pages_v != null;
    }

    /// All leaf pages, in order. Cached until `invalidatePages`.
    pub fn pages(doc: *Document) Error![]const Ref {
        if (doc.page_cache) |pc| return pc;
        const a = doc.allocator();
        var out: std.ArrayList(Ref) = .empty;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer seen.deinit(doc.gpa);
        const cat = try doc.catalog();
        const root = cat.get("Pages") orelse return error.InvalidPageTree;
        if (root == .ref) {
            try doc.collectPages(root.ref, &out, &seen, 0);
        }
        doc.page_cache = try out.toOwnedSlice(a);
        return doc.page_cache.?;
    }

    fn collectPages(doc: *Document, ref: Ref, out: *std.ArrayList(Ref), seen: *std.AutoHashMapUnmanaged(u32, void), depth: usize) Error!void {
        if (depth > 128) return;
        const gop = try seen.getOrPut(doc.gpa, ref.num);
        if (gop.found_existing) return;
        const d = (try doc.resolveDict(.{ .ref = ref })) orelse return;
        const t = d.getName("Type");
        const is_node = if (t) |tn| std.mem.eql(u8, tn, "Pages") else d.contains("Kids");
        if (!is_node) {
            try out.append(doc.allocator(), ref);
            return;
        }
        const kids = (try doc.getArray(d, "Kids")) orelse return;
        for (kids.items) |*kid| {
            switch (kid.*) {
                .ref => |kr| try doc.collectPages(kr, out, seen, depth + 1),
                .dict => |kd| {
                    // Direct page dictionaries are illegal; promote them.
                    const nr = try doc.add(.{ .dict = kd });
                    kid.* = .{ .ref = nr };
                    try kd.put(doc.allocator(), "Parent", .{ .ref = ref });
                    try doc.collectPages(nr, out, seen, depth + 1);
                },
                else => {},
            }
        }
    }

    pub fn invalidatePages(doc: *Document) void {
        doc.page_cache = null;
    }

    pub fn pageCount(doc: *Document) Error!usize {
        return (try doc.pages()).len;
    }

    /// Page reference by zero-based index.
    pub fn pageRef(doc: *Document, index: usize) Error!Ref {
        const ps = try doc.pages();
        if (index >= ps.len) return error.PageOutOfRange;
        return ps[index];
    }

    pub fn pageDict(doc: *Document, index: usize) Error!*Dict {
        return (try doc.resolveDict(.{ .ref = try doc.pageRef(index) })) orelse error.InvalidPageTree;
    }

    /// Look up a page attribute, following /Parent for inheritable keys
    /// (Resources, MediaBox, CropBox, Rotate).
    pub fn pageAttr(doc: *Document, page: *const Dict, key: []const u8) Error!?Object {
        var cur: *const Dict = page;
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            if (try doc.getObj(cur, key)) |v| return v;
            cur = (try doc.getDict(cur, "Parent")) orelse return null;
        }
        return null;
    }

    pub fn pageMediaBox(doc: *Document, page: *const Dict) Error![4]f64 {
        if (try doc.pageAttr(page, "MediaBox")) |v| {
            if (v.asArray()) |arr| if (try doc.rectOf(arr)) |r| return r;
        }
        return .{ 0, 0, 612, 792 };
    }

    /// CropBox intersected with MediaBox (defaults to MediaBox).
    pub fn pageCropBox(doc: *Document, page: *const Dict) Error![4]f64 {
        const mb = try doc.pageMediaBox(page);
        if (try doc.pageAttr(page, "CropBox")) |v| {
            if (v.asArray()) |arr| if (try doc.rectOf(arr)) |r| {
                const c: [4]f64 = .{ @max(r[0], mb[0]), @max(r[1], mb[1]), @min(r[2], mb[2]), @min(r[3], mb[3]) };
                if (c[2] > c[0] and c[3] > c[1]) return c;
            };
        }
        return mb;
    }

    /// Page rotation normalized to 0, 90, 180 or 270.
    pub fn pageRotation(doc: *Document, page: *const Dict) Error!i64 {
        const v = (try doc.pageAttr(page, "Rotate")) orelse return 0;
        const r = v.asInt() orelse return 0;
        return @mod(@divTrunc(r, 90) * 90, 360);
    }

    fn rectOf(doc: *Document, arr: *const Array) Error!?[4]f64 {
        if (arr.items.len < 4) return null;
        var r: [4]f64 = undefined;
        for (0..4) |i| r[i] = (try doc.resolve(arr.items[i])).asNumber() orelse return null;
        return .{ @min(r[0], r[2]), @min(r[1], r[3]), @max(r[0], r[2]), @max(r[1], r[3]) };
    }

    /// Copy inherited attributes onto the page itself so it no longer
    /// depends on its ancestors.
    pub fn materializeInherited(doc: *Document, page: *Dict) Error!void {
        const a = doc.allocator();
        for ([_][]const u8{ "Resources", "MediaBox", "CropBox", "Rotate" }) |key| {
            if (page.contains(key)) continue;
            const parent = (try doc.getDict(page, "Parent")) orelse break;
            if (try doc.pageAttr(parent, key)) |v| {
                try page.put(a, key, try obj.clone(a, v));
            }
        }
        if (!page.contains("MediaBox")) try page.put(a, "MediaBox", try Object.rect(a, .{ 0, 0, 612, 792 }));
        if (!page.contains("Resources")) try page.put(a, "Resources", try Object.newDict(a));
    }

    /// Replace the page tree with `page_refs`, in order. Pages must be
    /// indirect objects of this document. Inherited attributes are copied
    /// onto each page first. Builds a balanced tree for large documents.
    pub fn setPages(doc: *Document, page_refs: []const Ref) Error!void {
        const a = doc.allocator();
        for (page_refs) |pr| {
            const pd = (try doc.resolveDict(.{ .ref = pr })) orelse return error.InvalidPageTree;
            try doc.materializeInherited(pd);
            if (!pd.contains("Type")) try pd.put(a, "Type", .{ .name = "Page" });
        }
        const root_ref = try doc.buildPageNode(page_refs, null);
        const cat = try doc.catalog();
        try cat.put(a, "Pages", .{ .ref = root_ref });
        doc.page_cache = try a.dupe(Ref, page_refs);
    }

    const fanout = 32;

    fn buildPageNode(doc: *Document, kids: []const Ref, parent: ?Ref) Error!Ref {
        const a = doc.allocator();
        const node = try Dict.create(a);
        try node.put(a, "Type", .{ .name = "Pages" });
        const node_ref = try doc.add(.{ .dict = node });
        if (parent) |p| try node.put(a, "Parent", .{ .ref = p });
        const kids_arr = try a.create(Array);
        kids_arr.* = .empty;
        if (kids.len <= fanout) {
            for (kids) |k| {
                try kids_arr.append(a, .{ .ref = k });
                const kd = (try doc.resolveDict(.{ .ref = k })).?;
                try kd.put(a, "Parent", .{ .ref = node_ref });
            }
        } else {
            // Split into at most `fanout` children of roughly equal size.
            var chunk: usize = fanout;
            while (kids.len > chunk * fanout) chunk *= fanout;
            var i: usize = 0;
            while (i < kids.len) : (i += chunk) {
                const end = @min(i + chunk, kids.len);
                const child = try doc.buildPageNode(kids[i..end], node_ref);
                try kids_arr.append(a, .{ .ref = child });
            }
        }
        try node.put(a, "Kids", .{ .array = kids_arr });
        try node.put(a, "Count", Object.int(kids.len));
        return node_ref;
    }

    /// Concatenated, decoded content streams of a page (at most
    /// max_page_contents bytes: what follows is left out).
    pub fn pageContents(doc: *Document, page: *const Dict) Error![]const u8 {
        return doc.pageContentsIn(doc.allocator(), page);
    }

    /// pageContents in `alloc` (an arena: decoding may leave garbage).
    pub fn pageContentsIn(doc: *Document, alloc: Allocator, page: *const Dict) Error![]const u8 {
        const c = (try doc.getObj(page, "Contents")) orelse return "";
        switch (c) {
            .stream => |s| return doc.decodeStreamIn(alloc, s, max_page_contents),
            .array => |arr| {
                // Each stream is decoded once, in scratch memory, and
                // copied; a stream listed again is copied from its first
                // copy. Only the result is kept.
                var scratch: std.heap.ArenaAllocator = .init(doc.gpa);
                defer scratch.deinit();
                var placed: std.AutoHashMapUnmanaged(*const Stream, ?[2]usize) = .empty;
                defer placed.deinit(doc.gpa);
                var out: std.ArrayList(u8) = .empty;
                for (arr.items) |item| {
                    const s = (try doc.resolve(item)).asStream() orelse continue;
                    const gop = try placed.getOrPut(doc.gpa, s);
                    if (gop.found_existing) {
                        const at = gop.value_ptr.* orelse continue;
                        // Copies cost like decoding: pages repeating one
                        // big stream must not add up without bound.
                        if (out.items.len + at[1] + 1 > max_page_contents or doc.decodeBudget() < at[1] + 1) break;
                        doc.decoded_bytes += at[1] + 1;
                        try out.ensureUnusedCapacity(alloc, at[1] + 1);
                        out.appendSliceAssumeCapacity(out.items[at[0]..][0..at[1]]);
                        out.appendAssumeCapacity('\n');
                        continue;
                    }
                    gop.value_ptr.* = null;
                    _ = scratch.reset(.retain_capacity);
                    const room = max_page_contents - out.items.len;
                    const data = doc.decodeStreamIn(scratch.allocator(), s, room) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => continue,
                    };
                    if (data.len + 1 > room) break;
                    gop.value_ptr.* = .{ out.items.len, data.len };
                    try out.appendSlice(alloc, data);
                    try out.append(alloc, '\n');
                }
                return out.toOwnedSlice(alloc);
            },
            else => return "",
        }
    }

    // Cross-reference loading

    fn findStartXref(doc: *Document) ?u64 {
        const tail_start = doc.data.len -| 4096;
        const tail = doc.data[tail_start..];
        const idx = std.mem.lastIndexOf(u8, tail, "startxref") orelse return null;
        var lx = lexer.Lexer.init(doc.allocator(), tail[idx + "startxref".len ..]);
        const t = lx.next() catch return null;
        if (t != .integer or t.integer < 0) return null;
        return @intCast(t.integer);
    }

    fn loadXref(doc: *Document) Error!void {
        const a = doc.allocator();
        doc.slots.clearRetainingCapacity();
        doc.object_offsets = null;
        try doc.slots.append(a, .{ .defined = true, .gen = 65535 });
        var offset = doc.findStartXref() orelse return error.InvalidXref;
        var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer visited.deinit(doc.gpa);
        // Hybrid files' /XRefStm streams read already: sections naming the
        // same one again would only decode it again.
        var visited_streams: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer visited_streams.deinit(doc.gpa);
        var first = true;
        while (true) {
            if (offset >= doc.data.len) return error.InvalidXref;
            const gop = try visited.getOrPut(doc.gpa, offset);
            if (gop.found_existing) break;
            const trailer = try doc.parseXrefSection(@intCast(offset), &visited_streams);
            if (first) {
                doc.trailer = trailer;
                first = false;
            } else {
                for ([_][]const u8{ "Root", "Info", "ID", "Encrypt" }) |k| {
                    if (!doc.trailer.contains(k)) if (trailer.get(k)) |v| try doc.trailer.put(a, k, v);
                }
            }
            const prev = trailer.getInt("Prev") orelse break;
            if (prev < 0) break;
            offset = @intCast(prev);
        }
        if (!doc.trailer.contains("Root")) return error.InvalidXref;
    }

    const PendingEntry = struct { num: u32, gen: u16, entry: XrefEntry };

    /// Parse one xref section (table or stream) and return its trailer.
    fn parseXrefSection(doc: *Document, offset: usize, visited_streams: *std.AutoHashMapUnmanaged(u64, void)) Error!*Dict {
        const a = doc.allocator();
        var p = Parser.initAt(a, doc.data, offset);
        p.lex.skipWhitespace();
        if (std.mem.startsWith(u8, doc.data[p.lex.pos..], "xref")) {
            p.lex.pos += 4;
            var pending: std.ArrayList(PendingEntry) = .empty;
            defer pending.deinit(doc.gpa);
            const trailer = try doc.parseXrefTable(&p, &pending);
            // Hybrid file: the XRefStm has priority over free table entries.
            if (trailer.getInt("XRefStm")) |xs| {
                if (xs > 0 and xs < doc.data.len and !(try visited_streams.getOrPut(doc.gpa, @intCast(xs))).found_existing) {
                    _ = doc.parseXrefStream(@intCast(xs)) catch |err| if (err == error.OutOfMemory) return err;
                }
            }
            for (pending.items) |pe| try doc.defineEntry(pe.num, pe.gen, pe.entry);
            return trailer;
        }
        return doc.parseXrefStream(offset);
    }

    /// Highest object number accepted from this file. A file cannot hold
    /// many more objects than it has bytes; numbers beyond that would only
    /// allocate empty slots (8 million of them for one hostile header).
    fn maxObjectNumber(doc: *const Document) u32 {
        return @intCast(@min(max_object_number, @max(1 << 18, doc.data.len)));
    }

    fn defineEntry(doc: *Document, num: u32, gen: u16, entry: XrefEntry) Error!void {
        if (num > doc.maxObjectNumber()) return;
        try doc.ensureSlot(num);
        const slot = &doc.slots.items[num];
        if (slot.defined) return;
        slot.* = .{ .entry = entry, .gen = gen, .defined = true };
        doc.object_offsets = null;
    }

    fn parseXrefTable(doc: *Document, p: *Parser, pending: *std.ArrayList(PendingEntry)) Error!*Dict {
        while (true) {
            const t = try p.lex.next();
            switch (t) {
                .keyword => |k| {
                    if (std.mem.eql(u8, k, "trailer")) {
                        const tr = try p.parseObject();
                        return tr.asDict() orelse error.InvalidXref;
                    }
                    return error.InvalidXref;
                },
                .integer => |start_i| {
                    const ct = try p.lex.next();
                    if (ct != .integer or start_i < 0 or ct.integer < 0) return error.InvalidXref;
                    var start: u64 = @intCast(start_i);
                    const count: u64 = @intCast(ct.integer);
                    var k: u64 = 0;
                    while (k < count) : (k += 1) {
                        const save = p.lex.pos;
                        const o = try p.lex.next();
                        const g = try p.lex.next();
                        const ty = try p.lex.next();
                        if (o != .integer or g != .integer or ty != .keyword) {
                            p.lex.pos = save;
                            break;
                        }
                        // Common bug: subsection declared as starting at 1
                        // but listing the free head of the list first.
                        if (k == 0 and start == 1 and o.integer == 0 and g.integer == 65535 and ty.keyword[0] == 'f') start = 0;
                        const num = start + k;
                        if (num > doc.maxObjectNumber()) continue;
                        const gen: u16 = @intCast(std.math.clamp(g.integer, 0, 65535));
                        const entry: XrefEntry = if (ty.keyword[0] == 'n' and o.integer > 0)
                            .{ .offset = @intCast(o.integer) }
                        else
                            .free;
                        try pending.append(doc.gpa, .{ .num = @intCast(num), .gen = gen, .entry = entry });
                    }
                },
                else => return error.InvalidXref,
            }
        }
    }

    fn parseXrefStream(doc: *Document, offset: usize) Error!*Dict {
        return doc.parseXrefStreamInto(offset, null);
    }

    /// With a `sink`, the entries are put there instead of being defined.
    fn parseXrefStreamInto(doc: *Document, offset: usize, sink: ?*XrefSink) Error!*Dict {
        const a = doc.allocator();
        var p = Parser.initAt(a, doc.data, offset);
        p.length_resolver = doc.lengthResolver();
        const io = try p.parseIndirect();
        if (sink) |sk| sk.end = p.lex.pos;
        const s = io.object.asStream() orelse return error.InvalidXref;
        const d = s.dict;
        const w_arr = (d.get("W") orelse return error.InvalidXref).asArray() orelse return error.InvalidXref;
        if (w_arr.items.len < 3) return error.InvalidXref;
        var w: [3]usize = undefined;
        for (0..3) |i| w[i] = @intCast(std.math.clamp(w_arr.items[i].asInt() orelse 0, 0, 8));
        const row = w[0] + w[1] + w[2];
        if (row == 0) return error.InvalidXref;

        // Xref streams are never encrypted; decode directly, into scratch
        // memory (only the entries are kept).
        var scratch: std.heap.ArenaAllocator = .init(doc.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const specs = try doc.streamFilters(d);
        const res = try doc.decodeCharged(sa, s.data, specs, std.math.maxInt(usize));
        const data = res.data;

        const size = d.getInt("Size") orelse 0;
        var index_buf = [_]i64{ 0, size };
        var index: []const i64 = &index_buf;
        var index_list: std.ArrayList(i64) = .empty;
        if (d.get("Index")) |iv| if (iv.asArray()) |ia| {
            for (ia.items) |item| try index_list.append(sa, item.asInt() orelse 0);
            if (index_list.items.len >= 2) index = index_list.items;
        };

        var pos: usize = 0;
        var pair: usize = 0;
        while (pair + 1 < index.len) : (pair += 2) {
            const start = index[pair];
            const count = index[pair + 1];
            if (start < 0 or count < 0) continue;
            var k: i64 = 0;
            while (k < count) : (k += 1) {
                if (pos + row > data.len) return d;
                const f1 = if (w[0] == 0) 1 else readBE(data[pos .. pos + w[0]]);
                const f2 = readBE(data[pos + w[0] .. pos + w[0] + w[1]]);
                const f3 = readBE(data[pos + w[0] + w[1] .. pos + row]);
                pos += row;
                const num = start +| k; // a hostile start must not overflow
                if (num > doc.maxObjectNumber()) continue;
                const entry: XrefEntry = switch (f1) {
                    0 => .free,
                    1 => .{ .offset = f2 },
                    2 => .{ .compressed = .{ .stream = @intCast(@min(f2, max_object_number)), .index = @intCast(@min(f3, std.math.maxInt(u32))) } },
                    else => .free, // unknown types are treated as null objects
                };
                const gen: u16 = if (f1 == 1) @intCast(@min(f3, 65535)) else 0;
                if (sink) |sk| {
                    try sk.entries.append(doc.gpa, .{ .num = @intCast(num), .gen = gen, .entry = entry });
                } else try doc.defineEntry(@intCast(num), gen, entry);
            }
        }
        return d;
    }

    fn readBE(bytes: []const u8) u64 {
        var v: u64 = 0;
        for (bytes) |b| v = (v << 8) | b;
        return v;
    }

    // Cross-reference sections as written, for signature verification:
    // signature.zig checks that the updates after a signed revision continue
    // it. They are read by the parsers `loadXref` uses, so with the same
    // quirks, recording the entries instead of defining them.

    const XrefSink = struct { entries: std.ArrayList(PendingEntry) = .empty, end: usize = 0 };

    pub const SectionEntry = PendingEntry;

    pub const XrefSection = struct {
        /// The offset the startxref or /Prev gives, and where the section
        /// is in `data`: the "xref" keyword through the trailer
        /// dictionary, or the xref stream object.
        offset: u64,
        start: u64,
        end: u64,
        trailer: *Dict,
        /// Its entries in the order listed (free ones too), objects
        /// numbered beyond what the file can hold left out.
        entries: []const SectionEntry,
        /// A hybrid file's /XRefStm section, read with this one.
        xref_stm: ?*const XrefSection = null,
    };

    /// The sections of the startxref and /Prev chain, newest first, as far
    /// as they can be read. Everything is allocated in `a`.
    pub fn xrefSections(doc: *Document, a: Allocator) Allocator.Error![]XrefSection {
        var out: std.ArrayList(XrefSection) = .empty;
        var offset = doc.findStartXref() orelse return out.items;
        var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
        while (offset < doc.data.len and out.items.len < 4096) {
            if ((try visited.getOrPut(a, offset)).found_existing) break;
            const sec = doc.readXrefSection(a, @intCast(offset)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => break,
            };
            try out.append(a, sec);
            const prev = sec.trailer.getInt("Prev") orelse break;
            if (prev < 0) break;
            offset = @intCast(prev);
        }
        return out.items;
    }

    fn readXrefSection(doc: *Document, a: Allocator, offset: usize) Error!XrefSection {
        var p = Parser.initAt(doc.allocator(), doc.data, offset);
        p.lex.skipWhitespace();
        const start = p.lex.pos;
        if (!std.mem.startsWith(u8, doc.data[start..], "xref")) {
            var sink: XrefSink = .{};
            defer sink.entries.deinit(doc.gpa);
            const trailer = try doc.parseXrefStreamInto(offset, &sink);
            return .{ .offset = offset, .start = start, .end = sink.end, .trailer = trailer, .entries = try a.dupe(SectionEntry, sink.entries.items) };
        }
        p.lex.pos += 4;
        var pending: std.ArrayList(PendingEntry) = .empty;
        defer pending.deinit(doc.gpa);
        const trailer = try doc.parseXrefTable(&p, &pending);
        var sec: XrefSection = .{ .offset = offset, .start = start, .end = p.lex.pos, .trailer = trailer, .entries = try a.dupe(SectionEntry, pending.items) };
        if (trailer.getInt("XRefStm")) |xs| if (xs > 0 and xs < doc.data.len) {
            var sink: XrefSink = .{};
            defer sink.entries.deinit(doc.gpa);
            if (doc.parseXrefStreamInto(@intCast(xs), &sink)) |st_trailer| {
                var sp = Parser.initAt(doc.allocator(), doc.data, @intCast(xs));
                sp.lex.skipWhitespace();
                const stm = try a.create(XrefSection);
                stm.* = .{ .offset = @intCast(xs), .start = sp.lex.pos, .end = sink.end, .trailer = st_trailer, .entries = try a.dupe(SectionEntry, sink.entries.items) };
                sec.xref_stm = stm;
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        };
        return sec;
    }

    // Security

    fn setupSecurity(doc: *Document, password: []const u8, reuse: ?*crypt.Security) Error!void {
        doc.security = null;
        doc.encrypt_num = null;
        const ev = doc.trailer.get("Encrypt") orelse return;
        if (ev == .ref) doc.encrypt_num = ev.ref.num;
        const ed = (try doc.resolve(ev)).asDict() orelse return;
        var id0: []const u8 = "";
        if (doc.trailer.get("ID")) |idv| if (idv.asArray()) |ida| {
            if (ida.items.len > 0) id0 = ida.items[0].asString() orelse "";
        };
        doc.security = reuse orelse try crypt.Security.open(doc.allocator(), ed, id0, password);
        // Anything loaded before we knew the key is still encrypted: drop it.
        for (doc.slots.items, 0..) |*slot, i| {
            if (doc.encrypt_num) |en| if (en == i) continue;
            if (slot.entry != .free) slot.value = null;
        }
        doc.objstms.clearRetainingCapacity();
        doc.page_cache = null;
    }

    // Repair

    /// Rebuild the cross-reference information by scanning the whole file.
    fn repair(doc: *Document) Error!void {
        const a = doc.allocator();
        doc.repaired = true;
        doc.slots.clearRetainingCapacity();
        doc.object_offsets = null;
        try doc.slots.append(a, .{ .defined = true, .gen = 65535 });
        doc.objstms.clearRetainingCapacity();
        doc.page_cache = null;
        const data = doc.data;

        var i: usize = 0;
        while (std.mem.indexOfPos(u8, data, i, "obj")) |idx| {
            i = idx + 3;
            if (idx + 3 < data.len and obj.isRegularChar(data[idx + 3])) continue;
            if (idx == 0 or !obj.isWhitespace(data[idx - 1])) continue;
            var j = idx;
            while (j > 0 and obj.isWhitespace(data[j - 1])) j -= 1;
            const gen_end = j;
            while (j > 0 and std.ascii.isDigit(data[j - 1])) j -= 1;
            if (j == gen_end or gen_end - j > 5) continue;
            const gen_start = j;
            if (j == 0 or !obj.isWhitespace(data[j - 1])) continue;
            while (j > 0 and obj.isWhitespace(data[j - 1])) j -= 1;
            const num_end = j;
            while (j > 0 and std.ascii.isDigit(data[j - 1])) j -= 1;
            if (j == num_end or num_end - j > 10) continue;
            if (j > 0 and obj.isRegularChar(data[j - 1])) continue;
            const num = std.fmt.parseInt(u32, data[j..num_end], 10) catch continue;
            const gen = std.fmt.parseInt(u16, data[gen_start..gen_end], 10) catch continue;
            if (num == 0 or num > doc.maxObjectNumber()) continue;
            try doc.ensureSlot(num);
            // Later definitions (incremental updates) win.
            doc.slots.items[num] = .{ .entry = .{ .offset = j }, .gen = gen, .defined = true };
            doc.object_offsets = null;
        }

        // Trailers: the last one with a /Root wins; merge missing keys.
        var trailer: ?*Dict = null;
        i = 0;
        while (std.mem.indexOfPos(u8, data, i, "trailer")) |idx| {
            i = idx + 7;
            // Parse up to the next "trailer" only: an unterminated string or
            // dictionary after each of many "trailer"s took quadratic time.
            const next = std.mem.indexOfPos(u8, data, i, "trailer") orelse data.len;
            var p = Parser.initAt(a, data[0..next], idx + 7);
            const t = p.parseObject() catch continue;
            const td = t.asDict() orelse continue;
            if (trailer) |prev| {
                if (td.contains("Root")) {
                    for (prev.entries.items) |e| if (!td.contains(e.key)) try td.put(a, e.key, e.value);
                    trailer = td;
                } else {
                    for (td.entries.items) |e| if (!prev.contains(e.key)) try prev.put(a, e.key, e.value);
                }
            } else trailer = td;
        }

        if (trailer == null or !trailer.?.contains("Root")) {
            // Look for xref streams and a catalog among the objects found.
            const t = trailer orelse try Dict.create(a);
            var n: u32 = 1;
            while (n < doc.slots.items.len) : (n += 1) {
                if (doc.slots.items[n].entry != .offset) continue;
                const o = doc.load(n) catch continue;
                const d = o.asDict() orelse continue;
                if (d.isType("XRef")) {
                    for ([_][]const u8{ "Root", "Info", "ID", "Encrypt" }) |k| {
                        if (d.get(k)) |v| try t.put(a, k, v);
                    }
                } else if (d.isType("Catalog") and !t.contains("Root")) {
                    try t.put(a, "Root", .{ .ref = .{ .num = n, .gen = doc.slots.items[n].gen } });
                }
            }
            trailer = t;
        }
        doc.trailer = trailer.?;
        _ = doc.trailer.remove("Prev");
        _ = doc.trailer.remove("XRefStm");
        // Values loaded during the scan are re-read later with decryption.
        for (doc.slots.items) |*slot| slot.value = null;
    }

    /// After repair (and security setup), register objects that live inside
    /// object streams.
    fn registerObjStmMembers(doc: *Document) Error!void {
        var n: u32 = 1;
        const count: u32 = @intCast(doc.slots.items.len);
        while (n < count) : (n += 1) {
            if (doc.slots.items[n].entry != .offset) continue;
            const o = doc.load(n) catch continue;
            const s = o.asStream() orelse continue;
            if (!s.dict.isType("ObjStm")) continue;
            const os = doc.getObjStm(n) catch continue;
            for (os.nums, 0..) |member, idx| {
                if (member == 0 or member > doc.maxObjectNumber()) continue;
                try doc.ensureSlot(member);
                const slot = &doc.slots.items[member];
                if (slot.entry == .free) {
                    slot.* = .{ .entry = .{ .compressed = .{ .stream = n, .index = @intCast(idx) } }, .defined = true };
                }
            }
        }
    }
};

/// A minimal valid PDF with correct xref offsets, built at test time.
pub fn buildTestPdf(alloc: Allocator, page_count: usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    var offsets: std.ArrayList(usize) = .empty;
    defer offsets.deinit(alloc);
    try w.writeAll("%PDF-1.4\n");
    try offsets.append(alloc, w.end);
    try w.writeAll("1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    try offsets.append(alloc, w.end);
    try w.writeAll("2 0 obj\n<< /Type /Pages /MediaBox [0 0 612 792] /Kids [");
    for (0..page_count) |i| try w.print("{d} 0 R ", .{3 + i * 2});
    try w.print("] /Count {d} >>\nendobj\n", .{page_count});
    for (0..page_count) |i| {
        const content = try std.fmt.allocPrint(alloc, "BT /F1 24 Tf 72 700 Td (Page {d}) Tj ET", .{i + 1});
        defer alloc.free(content);
        try offsets.append(alloc, w.end);
        try w.print("{d} 0 obj\n<< /Type /Page /Parent 2 0 R /Contents {d} 0 R /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> >>\nendobj\n", .{ 3 + i * 2, 4 + i * 2 });
        try offsets.append(alloc, w.end);
        try w.print("{d} 0 obj\n<< /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ 4 + i * 2, content.len, content });
    }
    const xref_pos = w.end;
    try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{offsets.items.len + 1});
    for (offsets.items) |o| try w.print("{d:0>10} 00000 n \n", .{o});
    try w.print("trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ offsets.items.len + 1, xref_pos });
    return aw.toOwnedSlice();
}

test "open simple document" {
    const gpa = std.testing.allocator;
    const bytes = try buildTestPdf(gpa, 3);
    defer gpa.free(bytes);
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    try std.testing.expect(!doc.repaired);
    try std.testing.expectEqual(@as(usize, 3), try doc.pageCount());
    const p2 = try doc.pageDict(1);
    const mb = try doc.pageMediaBox(p2);
    try std.testing.expectEqual(@as(f64, 612), mb[2]);
    const content = try doc.pageContents(p2);
    try std.testing.expect(std.mem.indexOf(u8, content, "(Page 2)") != null);
}

test "repair broken xref" {
    const gpa = std.testing.allocator;
    const bytes = try buildTestPdf(gpa, 2);
    defer gpa.free(bytes);
    // Corrupt the startxref offset.
    const idx = std.mem.lastIndexOf(u8, bytes, "startxref\n").? + "startxref\n".len;
    bytes[idx] = '9';
    bytes[idx + 1] = '9';
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 2), try doc.pageCount());
}

test "hostile object numbers, xref indexes and trailers" {
    const gpa = std.testing.allocator;
    // One object numbered near the limit must not allocate 8 million slots.
    const big = "%PDF-1.4\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n2 0 obj << /Type /Pages /Kids [] /Count 0 >> endobj\n8388607 0 obj null endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n";
    const d1 = try Document.open(gpa, big, .{});
    defer d1.deinit();
    try std.testing.expect(d1.slots.items.len <= (1 << 18) + 1);

    // An xref stream /Index start near the i64 limit.
    const xs = "%PDF-1.5\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n2 0 obj << /Type /Pages /Kids [] /Count 0 >> endobj\n" ++
        "3 0 obj << /Type /XRef /W [1 1 1] /Index [9223372036854775807 2 0 3] /Size 3 /Root 1 0 R /Length 15 >>\nstream\n" ++
        "\x01\x00\x00\x01\x00\x00\x00\x00\x00\x01\x09\x00\x01\x3a\x00\nendstream endobj\nstartxref\n110\n%%EOF\n";
    const d2 = try Document.open(gpa, xs, .{});
    defer d2.deinit();
    try std.testing.expect(!d2.repaired);
    try std.testing.expectEqual(@as(usize, 0), try d2.pageCount());

    // Many "trailer(" (each starting an unterminated string) and
    // misplaced objects: both used to take quadratic time.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "%PDF-1.4\n");
    for (0..200_000) |_| try buf.appendSlice(gpa, "trailer(");
    try std.testing.expectError(error.NoCatalog, Document.open(gpa, buf.items, .{}));
}

test "create and set pages" {
    const gpa = std.testing.allocator;
    const doc = try Document.create(gpa);
    defer doc.deinit();
    const a = doc.allocator();
    var refs: [70]Ref = undefined;
    for (&refs) |*r| {
        const pd = try Dict.create(a);
        try pd.put(a, "Type", .{ .name = "Page" });
        r.* = try doc.add(.{ .dict = pd });
    }
    try doc.setPages(&refs);
    doc.invalidatePages();
    const ps = try doc.pages();
    try std.testing.expectEqual(@as(usize, 70), ps.len);
    try std.testing.expectEqual(refs[69].num, ps[69].num);
}

/// A PDF of `objs` (object i+1 is objs[i]) with a correct xref table.
fn testPdfOf(alloc: Allocator, objs: []const []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    var offsets: std.ArrayList(usize) = .empty;
    defer offsets.deinit(alloc);
    try w.writeAll("%PDF-1.7\n");
    for (objs, 1..) |o, i| {
        try offsets.append(alloc, w.end);
        try w.print("{d} 0 obj\n{s}\nendobj\n", .{ i, o });
    }
    const xref_pos = w.end;
    try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{objs.len + 1});
    for (offsets.items) |o| try w.print("{d:0>10} 00000 n \n", .{o});
    try w.print("trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ objs.len + 1, xref_pos });
    return aw.toOwnedSlice();
}

test "chains of object streams and /Length references do not overflow the stack" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 20_000;

    // Object k is compressed in object stream k+1 (itself compressed in
    // k+2...): loading object 3 used to recurse n deep.
    {
        var aw: std.Io.Writer.Allocating = .init(a);
        const w = &aw.writer;
        try w.writeAll("%PDF-1.5\n");
        const o1 = w.end;
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        const o2 = w.end;
        try w.writeAll("2 0 obj << /Type /Pages /Kids [] /Count 0 >> endobj\n");
        var rows: std.ArrayList(u8) = .empty;
        try rows.appendSlice(a, &.{ 0, 0, 0, 0, 0, 0xff, 0xff });
        for (1..n + 1) |k| {
            const f2: u32 = if (k == 1) @intCast(o1) else if (k == 2) @intCast(o2) else @intCast(k + 1);
            try rows.append(a, if (k <= 2) 1 else 2);
            try rows.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, f2)));
            try rows.appendSlice(a, &.{ 0, 0 });
        }
        const z = try filters.flateEncode(a, rows.items, .best);
        const xref_pos = w.end;
        try w.print("{d} 0 obj\n<< /Type /XRef /W [1 4 2] /Size {d} /Root 1 0 R /Filter /FlateDecode /Length {d} >>\nstream\n", .{ n + 2, n + 1, z.len });
        try w.writeAll(z);
        try w.print("\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{xref_pos});
        const doc = try Document.open(gpa, aw.written(), .{});
        defer doc.deinit();
        try std.testing.expect(!doc.repaired);
        try std.testing.expectEqual(Object.null, try doc.get(.{ .num = 3 }));
        try std.testing.expectEqual(Object.null, try doc.get(.{ .num = n / 2 }));
        try std.testing.expectEqual(@as(u32, 0), doc.load_depth);
    }

    // Stream k's /Length is "k+1 0 R", another stream.
    {
        var aw: std.Io.Writer.Allocating = .init(a);
        const w = &aw.writer;
        var offsets: std.ArrayList(usize) = .empty;
        try w.writeAll("%PDF-1.4\n");
        try offsets.append(a, w.end);
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try offsets.append(a, w.end);
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n");
        try offsets.append(a, w.end);
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj\n");
        for (4..4 + n) |k| {
            try offsets.append(a, w.end);
            try w.print("{d} 0 obj<</Length {d} 0 R>>stream\nq\nendstream endobj\n", .{ k, k + 1 });
        }
        const xref_pos = w.end;
        try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{offsets.items.len + 1});
        for (offsets.items) |o| try w.print("{d:0>10} 00000 n \n", .{o});
        try w.print("trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ offsets.items.len + 1, xref_pos });
        const doc = try Document.open(gpa, aw.written(), .{});
        defer doc.deinit();
        // Too deep a /Length is found by scanning for endstream instead.
        try std.testing.expectEqualStrings("q", try doc.pageContents(try doc.pageDict(0)));
        try std.testing.expectEqual(@as(u32, 0), doc.load_depth);
    }
}

test "an object stream that fails to load is not decoded again for each object" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // /N claims a million objects in a header of a few bytes.
    const bytes = try testPdfOf(a, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
        "<< /Type /ObjStm /N 1000000 /First 8 /Length 11 >>\nstream\n5 0 6 2 1 2\nendstream",
    });
    const doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const os = try doc.getObjStm(3);
    try std.testing.expect(os.nums.len <= 3);
    // A failure is remembered (as an object stream without objects).
    const broken = try doc.getObjStm(1);
    try std.testing.expectEqual(@as(usize, 0), broken.nums.len);
    try std.testing.expectEqual(broken, try doc.getObjStm(1));
}

test "an /XRefStm named by many sections is decoded once" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll("%PDF-1.5\n");
    const o1 = w.end;
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    const o2 = w.end;
    try w.writeAll("2 0 obj << /Type /Pages /Kids [] /Count 0 >> endobj\n");
    var rows: std.ArrayList(u8) = .empty;
    for (0..1000) |k| {
        const off: u32 = if (k == 1) @intCast(o1) else if (k == 2) @intCast(o2) else 0;
        try rows.append(a, if (k == 1 or k == 2) 1 else 0);
        try rows.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, off)));
        try rows.appendSlice(a, &.{ 0, 0 });
    }
    const z = try filters.flateEncode(a, rows.items, .best);
    const xs = w.end;
    try w.print("3 0 obj << /Type /XRef /W [1 4 2] /Size 1000 /Root 1 0 R /Filter /FlateDecode /Length {d} >>\nstream\n", .{z.len});
    try w.writeAll(z);
    try w.writeAll("\nendstream endobj\n");
    var prev: ?usize = null;
    for (0..200) |_| {
        const off = w.end;
        try w.writeAll("xref\n0 0\ntrailer\n<< /Size 3 /Root 1 0 R ");
        if (prev) |p| try w.print("/Prev {d} ", .{p});
        try w.print("/XRefStm {d} >>\n", .{xs});
        prev = off;
    }
    try w.print("startxref\n{d}\n%%EOF\n", .{prev.?});
    const doc = try Document.open(gpa, aw.written(), .{});
    defer doc.deinit();
    try std.testing.expect(!doc.repaired);
    try std.testing.expectEqual(@as(usize, 0), try doc.pageCount());
    try std.testing.expectEqual(@as(u64, rows.items.len), doc.decoded_bytes);
}

test "decoding stops at the document's budget" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Distinct content streams of Flate applied twice to 1 MiB of spaces:
    // a few dozen bytes each used to make a megabyte each (the 1 MiB floor
    // of filter chains).
    const spaces = try a.alloc(u8, 1 << 20);
    @memset(spaces, ' ');
    const blob = try filters.flateEncode(a, try filters.flateEncode(a, spaces, .best), .best);
    var objs: std.ArrayList([]const u8) = .empty;
    try objs.append(a, "<< /Type /Catalog /Pages 2 0 R >>");
    try objs.append(a, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
    var contents: std.ArrayList(u8) = .empty;
    try contents.appendSlice(a, "<< /Type /Page /Parent 2 0 R /Contents [");
    const n = 300;
    for (0..n) |i| try contents.print(a, "{d} 0 R ", .{4 + i});
    try contents.appendSlice(a, "] >>");
    try objs.append(a, contents.items);
    const stream = try std.fmt.allocPrint(a, "<< /Filter [/FlateDecode /FlateDecode] /Length {d} >>\nstream\n{s}\nendstream", .{ blob.len, blob });
    for (0..n) |_| try objs.append(a, stream);
    const doc = try Document.open(gpa, try testPdfOf(a, objs.items), .{});
    defer doc.deinit();
    try std.testing.expectEqualStrings("", try doc.pageContents(try doc.pageDict(0)));
    try std.testing.expect(doc.decoded_bytes < n * blob.len * 4096 + n * (64 << 10));

    // Once the budget is spent, streams fail to decode.
    const one = try testPdfOf(a, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents [4 0 R 4 0 R 4 0 R] >>",
        "<< /Filter /ASCIIHexDecode /Length 11 >>\nstream\n3120302067>\nendstream",
    });
    const d2 = try Document.open(gpa, one, .{});
    defer d2.deinit();
    try std.testing.expectEqualStrings("1 0 g\n1 0 g\n1 0 g\n", try d2.pageContents(try d2.pageDict(0)));
    d2.decoded_bytes = d2.decodeBudget() + d2.decoded_bytes - 6;
    try std.testing.expectEqualStrings("1 0 g\n", try d2.pageContents(try d2.pageDict(0)));
    try std.testing.expectEqual(@as(u64, 1), d2.decodeBudget());
    try std.testing.expectEqualStrings("", try d2.pageContentsIn(a, try d2.pageDict(0)));
    const s4 = (try d2.get(.{ .num = 4 })).asStream().?;
    try std.testing.expectError(error.CorruptStream, d2.decodeStream(s4));
}
