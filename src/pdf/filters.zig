//! Stream filters (ISO 32000 7.4). Decoding is lenient: a corrupt stream
//! yields whatever could be recovered rather than failing outright.

const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const obj = @import("object.zig");

pub const Error = error{ UnsupportedFilter, CorruptStream } || Allocator.Error;
/// Internally, output past a limit is told apart from other damage (it
/// cost the work of making the limit's bytes); callers see CorruptStream.
const LimitError = Error || error{TooLong};

fn publicError(err: LimitError) Error {
    return switch (err) {
        error.TooLong => error.CorruptStream,
        else => |e| e,
    };
}

pub const Filter = enum {
    flate,
    lzw,
    ascii_hex,
    ascii85,
    run_length,
    crypt,
    // Image codecs: never decoded here, passed through as-is.
    dct,
    jpx,
    ccitt,
    jbig2,

    pub fn fromName(n: []const u8) ?Filter {
        const map = .{
            .{ "FlateDecode", .flate },          .{ "Fl", .flate },
            .{ "LZWDecode", .lzw },              .{ "LZW", .lzw },
            .{ "ASCIIHexDecode", .ascii_hex },   .{ "AHx", .ascii_hex },
            .{ "ASCII85Decode", .ascii85 },      .{ "A85", .ascii85 },
            .{ "RunLengthDecode", .run_length }, .{ "RL", .run_length },
            .{ "Crypt", .crypt },                .{ "DCTDecode", .dct },
            .{ "DCT", .dct },                    .{ "JPXDecode", .jpx },
            .{ "CCITTFaxDecode", .ccitt },       .{ "CCF", .ccitt },
            .{ "JBIG2Decode", .jbig2 },
        };
        inline for (map) |m| {
            if (std.mem.eql(u8, n, m[0])) return m[1];
        }
        return null;
    }

    pub fn isImageCodec(f: Filter) bool {
        return switch (f) {
            .dct, .jpx, .ccitt, .jbig2 => true,
            else => false,
        };
    }
};

pub const Spec = struct {
    filter: Filter,
    /// Already-resolved /DecodeParms dictionary for this filter, if any.
    parms: ?*const obj.Dict = null,
};

pub const DecodeResult = struct {
    data: []const u8,
    /// Filters still applied to `data` (image codecs we do not decode).
    remaining: []const Spec,
};

/// Apply `specs` in order. Stops at the first image codec and reports the
/// filters left over, so callers can still get at e.g. raw JPEG bytes.
pub fn decodeChain(alloc: Allocator, data: []const u8, specs: []const Spec) Error!DecodeResult {
    var spent: usize = 0;
    return decodeChainMetered(alloc, data, specs, std.math.maxInt(usize), &spent);
}

/// decodeChain, failing as corrupt once the stages together produce more
/// than `max_total` bytes (a caller's budget) as well as past
/// `chainLimit`. Adds what the stages produced to `spent`, also when they
/// fail (intermediate results too: an arena keeps them).
pub fn decodeChainMetered(alloc: Allocator, data: []const u8, specs: []const Spec, max_total: usize, spent: *usize) Error!DecodeResult {
    var stages: usize = 0;
    for (specs) |s| {
        if (s.filter.isImageCodec()) break;
        if (s.filter != .crypt) stages += 1;
    }
    const limit = chainLimit(data.len, stages);
    var left = max_total;
    var cur = data;
    for (specs, 0..) |s, i| {
        if (s.filter.isImageCodec()) return .{ .data = cur, .remaining = specs[i..] };
        const stage_limit = @min(limit, left);
        const out = decodeOneLimited(alloc, cur, s, stage_limit) catch |err| {
            if (err == error.TooLong) spent.* +|= stage_limit;
            return publicError(err);
        };
        if (out.ptr != cur.ptr) {
            spent.* +|= out.len;
            // The ASCII filters only shrink their input: past a budget
            // they are cut off here.
            if (out.len > stage_limit) return error.CorruptStream;
            left -= out.len;
        }
        cur = out;
    }
    return .{ .data = cur, .remaining = &.{} };
}

/// The most a chain of `stages` filters may produce from `len` encoded
/// bytes. A single Flate stage cannot expand more than 1032:1 nor LZW
/// 4096:1, so only a decompression bomb (such as Flate applied twice) gets
/// past this. One stage may always make 1 MiB; a chain may not, or a
/// hundred bytes of Flate applied twice would make a megabyte.
pub fn chainLimit(len: usize, stages: usize) usize {
    return if (stages <= 1) @max(1 << 20, len *| 4096) else len *| 4096;
}

pub fn decodeOne(alloc: Allocator, data: []const u8, s: Spec) Error![]const u8 {
    return decodeOneLimited(alloc, data, s, std.math.maxInt(usize)) catch |err| publicError(err);
}

/// Decode one filter; output beyond `limit` bytes fails as TooLong.
fn decodeOneLimited(alloc: Allocator, data: []const u8, s: Spec, limit: usize) LimitError![]const u8 {
    const out = switch (s.filter) {
        .flate => try flateInner(alloc, data, limit),
        .lzw => try lzwDecodeLimited(alloc, data, earlyChange(s.parms), limit),
        .ascii_hex => try asciiHexDecode(alloc, data),
        .ascii85 => try ascii85Decode(alloc, data),
        .run_length => try runLengthDecodeLimited(alloc, data, limit),
        .crypt => data, // Identity crypt filter; real decryption happens at load time.
        else => return error.UnsupportedFilter,
    };
    if (s.filter == .flate or s.filter == .lzw) {
        if (s.parms) |p| return applyPredictor(alloc, out, p);
    }
    return out;
}

fn earlyChange(parms: ?*const obj.Dict) bool {
    const p = parms orelse return true;
    return (p.getInt("EarlyChange") orelse 1) != 0;
}

// Flate

pub fn flateDecode(alloc: Allocator, data: []const u8) Error![]u8 {
    return flateDecodeLimited(alloc, data, std.math.maxInt(usize));
}

/// flateDecode, failing as corrupt past `limit` bytes of output.
pub fn flateDecodeLimited(alloc: Allocator, data: []const u8, limit: usize) Error![]u8 {
    return flateInner(alloc, data, limit) catch |err| publicError(err);
}

fn flateInner(alloc: Allocator, data: []const u8, limit: usize) LimitError![]u8 {
    const zlib_try = try inflate(alloc, data, .zlib, limit);
    if (zlib_try.ok or zlib_try.out.len > 0) return zlib_try.out;
    alloc.free(zlib_try.out);
    // Some producers emit raw deflate data without the zlib header.
    const raw_try = try inflate(alloc, data, .raw, limit);
    if (raw_try.ok or raw_try.out.len > 0) return raw_try.out;
    alloc.free(raw_try.out);
    return error.CorruptStream;
}

const InflateResult = struct { out: []u8, ok: bool };

fn inflate(alloc: Allocator, data: []const u8, container: flate.Container, limit: usize) LimitError!InflateResult {
    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, @min(limit, @max(64, data.len * 3)));
    errdefer aw.deinit();
    var in: std.Io.Reader = .fixed(data);
    var dec: flate.Decompress = .init(&in, container, &.{});
    var ok = true;
    var left = limit +| 1; // one byte more than allowed means too long
    while (left > 0) {
        left -= dec.reader.stream(&aw.writer, .limited(left)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => {
                ok = false;
                break;
            },
        };
    } else return error.TooLong;
    return .{ .out = try aw.toOwnedSlice(), .ok = ok };
}

pub const FlateLevel = enum { fastest, default, best };

pub fn flateEncode(alloc: Allocator, data: []const u8, level: FlateLevel) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, @max(256, data.len / 2 + 64));
    errdefer aw.deinit();
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    const opts: flate.Compress.Options = switch (level) {
        .fastest => .fastest,
        .default => .default,
        .best => .best,
    };
    var c = flate.Compress.init(&aw.writer, window, .zlib, opts) catch return error.OutOfMemory;
    c.writer.writeAll(data) catch return error.OutOfMemory;
    c.finish() catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

// Predictors (PNG and TIFF), used by Flate and LZW

pub fn applyPredictor(alloc: Allocator, data: []const u8, parms: *const obj.Dict) Error![]const u8 {
    const predictor = parms.getInt("Predictor") orelse 1;
    if (predictor <= 1) return data;
    const colors: usize = @intCast(std.math.clamp(parms.getInt("Colors") orelse 1, 1, 32));
    const bpc: usize = @intCast(std.math.clamp(parms.getInt("BitsPerComponent") orelse 8, 1, 16));
    // TIFF differencing is defined for the depths PDF allows only; other
    // depths (samples across byte boundaries) mean no predictor.
    if (predictor == 2 and !validDepth(bpc)) return data;
    const columns: usize = @intCast(std.math.clamp(parms.getInt("Columns") orelse 1, 1, 1 << 24));
    // A row longer than all the data would be zero padding only: cap it, so
    // a hostile /Columns cannot turn a few bytes into gigabytes.
    const max_columns = data.len * 8 / (colors * bpc) + 1;
    return unpredict(alloc, data, predictor, colors, bpc, @min(columns, max_columns));
}

fn validDepth(bpc: usize) bool {
    return switch (bpc) {
        1, 2, 4, 8, 16 => true,
        else => false,
    };
}

pub fn unpredict(alloc: Allocator, data: []const u8, predictor: i64, colors: usize, bpc: usize, columns: usize) Error![]u8 {
    const bpp = @max(1, (colors * bpc + 7) / 8); // bytes per pixel, rounded up
    const row_len = (colors * bpc * columns + 7) / 8;
    if (predictor == 2) {
        // TIFF predictor 2: horizontal differencing.
        const out = try alloc.dupe(u8, data);
        if (!validDepth(bpc)) return out;
        var row: usize = 0;
        while (row * row_len < out.len) : (row += 1) {
            const start = row * row_len;
            const end = @min(start + row_len, out.len);
            if (bpc == 8) {
                var i = start + colors;
                while (i < end) : (i += 1) out[i] +%= out[i - colors];
                continue;
            }
            // Other depths: add samples of bpc bits (big-endian packing).
            const line = out[start..end];
            const samples = @min(columns * colors, line.len * 8 / bpc);
            const mask: u32 = (@as(u32, 1) << @intCast(bpc)) - 1;
            var s = colors;
            while (s < samples) : (s += 1) {
                const v = (getSample(line, s, bpc) + getSample(line, s - colors, bpc)) & mask;
                setSample(line, s, bpc, v);
            }
        }
        return out;
    }
    // PNG predictors (10..15): each row is prefixed with a filter-type byte.
    const stride = row_len + 1;
    const rows = (data.len + stride - 1) / stride;
    const out = try alloc.alloc(u8, rows * row_len);
    const prev = try alloc.alloc(u8, row_len);
    defer alloc.free(prev);
    @memset(prev, 0);
    var r: usize = 0;
    while (r < rows) : (r += 1) {
        const src_start = r * stride;
        if (src_start >= data.len) break;
        const ftype = data[src_start];
        const src = data[src_start + 1 .. @min(src_start + stride, data.len)];
        const dst = out[r * row_len .. (r + 1) * row_len];
        @memset(dst, 0);
        @memcpy(dst[0..src.len], src);
        unfilterRow(ftype, dst, prev, bpp);
        @memcpy(prev, dst);
    }
    return out;
}

fn getSample(line: []const u8, i: usize, bpc: usize) u32 {
    if (bpc == 16) return (@as(u32, line[2 * i]) << 8) | line[2 * i + 1];
    const bit = i * bpc;
    const shift: u3 = @intCast(8 - bpc - bit % 8);
    return (line[bit / 8] >> shift) & @as(u8, @intCast((@as(u32, 1) << @intCast(bpc)) - 1));
}

fn setSample(line: []u8, i: usize, bpc: usize, v: u32) void {
    if (bpc == 16) {
        line[2 * i] = @intCast(v >> 8);
        line[2 * i + 1] = @intCast(v & 0xff);
        return;
    }
    const bit = i * bpc;
    const shift: u3 = @intCast(8 - bpc - bit % 8);
    const m: u8 = @intCast(((@as(u32, 1) << @intCast(bpc)) - 1) << shift);
    line[bit / 8] = (line[bit / 8] & ~m) | (@as(u8, @intCast(v << shift)) & m);
}

/// Reverse one PNG scanline filter in place. `prev` is the previous
/// reconstructed row (all zeros for the first row).
pub fn unfilterRow(ftype: u8, row: []u8, prev: []const u8, bpp: usize) void {
    switch (ftype) {
        0 => {},
        1 => {
            var i: usize = bpp;
            while (i < row.len) : (i += 1) row[i] +%= row[i - bpp];
        },
        2 => for (row, 0..) |*b, i| {
            b.* +%= prev[i];
        },
        3 => for (row, 0..) |*b, i| {
            const left: u16 = if (i >= bpp) row[i - bpp] else 0;
            b.* +%= @intCast((left + prev[i]) / 2);
        },
        4 => for (row, 0..) |*b, i| {
            const a: i16 = if (i >= bpp) row[i - bpp] else 0;
            const bb: i16 = prev[i];
            const c: i16 = if (i >= bpp) prev[i - bpp] else 0;
            b.* +%= paeth(a, bb, c);
        },
        else => {},
    }
}

fn paeth(a: i16, b: i16, c: i16) u8 {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return @intCast(a);
    if (pb <= pc) return @intCast(b);
    return @intCast(c);
}

// LZW

pub fn lzwDecode(alloc: Allocator, data: []const u8, early_change: bool) Error![]u8 {
    return lzwDecodeLimited(alloc, data, early_change, std.math.maxInt(usize)) catch |err| publicError(err);
}

fn lzwDecodeLimited(alloc: Allocator, data: []const u8, early_change: bool, limit: usize) LimitError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    // Dictionary entries are (prefix index, last byte, length) to avoid copies.
    const Entry = struct { prefix: u16, byte: u8, len: u16 };
    var table: [4096]Entry = undefined;
    for (0..256) |i| table[i] = .{ .prefix = 0xFFFF, .byte = @intCast(i), .len = 1 };
    var next_code: u16 = 258;
    var code_len: u4 = 9;
    var prev: ?u16 = null;
    var bitbuf: u32 = 0;
    var bitcount: u5 = 0;
    var pos: usize = 0;
    var scratch: [4096]u8 = undefined;

    while (true) {
        while (bitcount < code_len) {
            if (pos >= data.len) return out.toOwnedSlice(alloc);
            bitbuf = (bitbuf << 8) | data[pos];
            pos += 1;
            bitcount += 8;
        }
        const code: u16 = @intCast((bitbuf >> (bitcount - code_len)) & ((@as(u32, 1) << code_len) - 1));
        bitcount -= code_len;
        if (code == 256) {
            next_code = 258;
            code_len = 9;
            prev = null;
            continue;
        }
        if (code == 257) break;

        var emit_code = code;
        var extra: ?u8 = null;
        if (code >= next_code) {
            // KwKwK case: the code about to be added. Codes beyond it are
            // corrupt: their table entries have not been written.
            if (code > next_code) break;
            const p = prev orelse break;
            emit_code = p;
            extra = firstByte(&table, p);
        }
        // Expand emit_code into scratch (back to front).
        const len = table[emit_code].len;
        if (len > scratch.len) break;
        var c = emit_code;
        var i: usize = len;
        while (i > 0) {
            i -= 1;
            scratch[i] = table[c].byte;
            c = table[c].prefix;
        }
        try out.appendSlice(alloc, scratch[0..len]);
        if (extra) |e| try out.append(alloc, e);
        if (out.items.len > limit) return error.TooLong;

        if (prev) |p| {
            if (next_code < 4096) {
                table[next_code] = .{ .prefix = p, .byte = scratch[0], .len = table[p].len + 1 };
                next_code += 1;
            }
        }
        prev = code;
        const threshold: u16 = if (early_change) 1 else 0;
        if (next_code + threshold >= (@as(u16, 1) << code_len) and code_len < 12) code_len += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn firstByte(table: anytype, code: u16) u8 {
    var c = code;
    while (table[c].prefix != 0xFFFF) c = table[c].prefix;
    return table[c].byte;
}

// ASCII filters, RunLength

pub fn asciiHexDecode(alloc: Allocator, data: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var hi: ?u8 = null;
    for (data) |c| {
        if (c == '>') break;
        const v: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => continue,
        };
        if (hi) |h| {
            try out.append(alloc, (h << 4) | v);
            hi = null;
        } else hi = v;
    }
    if (hi) |h| try out.append(alloc, h << 4);
    return out.toOwnedSlice(alloc);
}

pub fn asciiHexEncode(alloc: Allocator, data: []const u8) Allocator.Error![]u8 {
    const hex = "0123456789ABCDEF";
    var out = try alloc.alloc(u8, data.len * 2 + 1);
    for (data, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0xF];
    }
    out[data.len * 2] = '>';
    return out;
}

pub fn ascii85Decode(alloc: Allocator, data_in: []const u8) Error![]u8 {
    var data = data_in;
    if (std.mem.startsWith(u8, data, "<~")) data = data[2..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var group: [5]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (c == '~') break;
        if (obj.isWhitespace(c)) continue;
        if (c == 'z' and n == 0) {
            try out.appendSlice(alloc, &.{ 0, 0, 0, 0 });
            continue;
        }
        if (c < '!' or c > 'u') continue;
        group[n] = c - '!';
        n += 1;
        if (n == 5) {
            var v: u64 = 0;
            for (group) |g| v = v * 85 + g;
            const w: u32 = @truncate(v);
            try out.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToBig(u32, w)));
            n = 0;
        }
    }
    if (n > 1) {
        for (n..5) |k| group[k] = 84;
        var v: u64 = 0;
        for (group) |g| v = v * 85 + g;
        const w: u32 = @truncate(v);
        const bytes = std.mem.toBytes(std.mem.nativeToBig(u32, w));
        try out.appendSlice(alloc, bytes[0 .. n - 1]);
    }
    return out.toOwnedSlice(alloc);
}

pub fn runLengthDecode(alloc: Allocator, data: []const u8) Error![]u8 {
    return runLengthDecodeLimited(alloc, data, std.math.maxInt(usize)) catch |err| publicError(err);
}

fn runLengthDecodeLimited(alloc: Allocator, data: []const u8, limit: usize) LimitError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < data.len) {
        if (out.items.len > limit) return error.TooLong;
        const len = data[i];
        i += 1;
        if (len == 128) break;
        if (len < 128) {
            const n = @as(usize, len) + 1;
            const end = @min(i + n, data.len);
            try out.appendSlice(alloc, data[i..end]);
            i = end;
        } else {
            if (i >= data.len) break;
            try out.appendNTimes(alloc, data[i], 257 - @as(usize, len));
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

test "flate round trip" {
    const a = std.testing.allocator;
    var input_list: std.ArrayList(u8) = .empty;
    defer input_list.deinit(a);
    for (0..20) |_| try input_list.appendSlice(a, "BT /F1 12 Tf 72 712 Td (Hello, world) Tj ET\n");
    const input = input_list.items;
    const enc = try flateEncode(a, input, .default);
    defer a.free(enc);
    try std.testing.expect(enc.len < input.len);
    const dec = try flateDecode(a, enc);
    defer a.free(dec);
    try std.testing.expectEqualStrings(input, dec);
}

test "ascii85 and hex" {
    const a = std.testing.allocator;
    const d = try ascii85Decode(a, "<~87cURD]i,\"Ebo80~>");
    defer a.free(d);
    try std.testing.expectEqualStrings("Hello World!", d);
    const h = try asciiHexDecode(a, "48 65 6C6C 6F7>");
    defer a.free(h);
    try std.testing.expectEqualStrings("Hellop", h);
}

test "lzw decode" {
    // "-----A---B" from the PDF spec example (EarlyChange 1).
    const a = std.testing.allocator;
    const enc = [_]u8{ 0x80, 0x0B, 0x60, 0x50, 0x22, 0x0C, 0x0C, 0x85, 0x01 };
    const dec = try lzwDecode(a, &enc, true);
    defer a.free(dec);
    try std.testing.expectEqualStrings("-----A---B", dec);
}

test "lzw codes past the next table entry end the data" {
    const a = std.testing.allocator;
    // 9-bit codes 65 ('A'), 300 (not defined yet), 259, 257 (end of data).
    const enc = [_]u8{ 0x20, 0xCB, 0x20, 0x70, 0x10 };
    const dec = try lzwDecode(a, &enc, true);
    defer a.free(dec);
    try std.testing.expectEqualStrings("A", dec);
    // Random data never reaches table entries that were not written.
    var prng = std.Random.DefaultPrng.init(1);
    var buf: [512]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&buf);
        const out = lzwDecode(a, &buf, prng.random().boolean()) catch continue;
        a.free(out);
    }
}

test "nested flate bombs are cut off" {
    const a = std.testing.allocator;
    const zeros = try a.alloc(u8, 8 << 20);
    defer a.free(zeros);
    @memset(zeros, 0);
    const once = try flateEncode(a, zeros, .best);
    defer a.free(once);
    const twice = try flateEncode(a, once, .best);
    defer a.free(twice);
    // Chains decode into an arena (intermediate stages are not freed).
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const specs = [_]Spec{ .{ .filter = .flate }, .{ .filter = .flate } };
    try std.testing.expectError(error.CorruptStream, decodeChain(arena.allocator(), twice, &specs));
    // A single stage at its natural ratio is fine.
    const one = try decodeChain(arena.allocator(), once, specs[0..1]);
    try std.testing.expectEqual(zeros.len, one.data.len);
}

test "predictor rows are capped by the data size" {
    const a = std.testing.allocator;
    var parms: obj.Dict = .{};
    defer parms.entries.deinit(a);
    try parms.put(a, "Predictor", obj.Object.int(12));
    try parms.put(a, "Columns", obj.Object.int(1 << 24));
    try parms.put(a, "Colors", obj.Object.int(32));
    try parms.put(a, "BitsPerComponent", obj.Object.int(16));
    const in: [100]u8 = @splat(2);
    const out = try applyPredictor(a, &in, &parms);
    defer a.free(out);
    try std.testing.expect(out.len < 1024);
}

test "TIFF predictor with a depth PDF does not allow" {
    const a = std.testing.allocator;
    const data = [_]u8{ 0xff, 0x13, 0x57, 0x9b, 0xdf, 0x02 };
    for ([_]usize{ 3, 5, 6, 7, 9, 12, 15 }) |bpc| {
        // Used to underflow computing the bit shift of a sample.
        const out = try unpredict(a, &data, 2, 1, bpc, 4);
        defer a.free(out);
        try std.testing.expectEqualSlices(u8, &data, out);
        var parms: obj.Dict = .{};
        defer parms.entries.deinit(a);
        try parms.put(a, "Predictor", obj.Object.int(2));
        try parms.put(a, "BitsPerComponent", obj.Object.int(@as(i64, @intCast(bpc))));
        try parms.put(a, "Columns", obj.Object.int(3));
        try std.testing.expectEqual(@as([]const u8, &data), try applyPredictor(a, &data, &parms));
    }
    // Allowed depths still difference.
    const out = try unpredict(a, &[_]u8{ 0x11, 0x11 }, 2, 1, 4, 4);
    defer a.free(out);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34 }, out);
}

test "a chain of stages has no 1 MiB floor" {
    const a = std.testing.allocator;
    const zeros = try a.alloc(u8, 1 << 20);
    defer a.free(zeros);
    @memset(zeros, 0);
    const once = try flateEncode(a, zeros, .best);
    defer a.free(once);
    const twice = try flateEncode(a, once, .best);
    defer a.free(twice);
    try std.testing.expect(twice.len < 200);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const specs = [_]Spec{ .{ .filter = .flate }, .{ .filter = .flate } };
    // A few dozen bytes may not make a megabyte through two stages...
    try std.testing.expectError(error.CorruptStream, decodeChain(arena.allocator(), twice, &specs));
    // ...but one stage keeps the floor.
    try std.testing.expectEqual(zeros.len, (try decodeChain(arena.allocator(), once, specs[0..1])).data.len);
    // A caller's budget counts every stage, failed ones too.
    var spent: usize = 0;
    try std.testing.expectError(error.CorruptStream, decodeChainMetered(arena.allocator(), once, specs[0..1], 1000, &spent));
    try std.testing.expectEqual(@as(usize, 1000), spent);
    spent = 0;
    _ = try decodeChainMetered(arena.allocator(), once, specs[0..1], 2 << 20, &spent);
    try std.testing.expectEqual(@as(usize, 1 << 20), spent);
}

test "png predictor up" {
    const a = std.testing.allocator;
    // 2 rows of 3 bytes, filter type 2 (Up)
    const data = [_]u8{ 2, 1, 2, 3, 2, 1, 1, 1 };
    const out = try unpredict(a, &data, 12, 1, 8, 3);
    defer a.free(out);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 2, 3, 4 }, out);
}
