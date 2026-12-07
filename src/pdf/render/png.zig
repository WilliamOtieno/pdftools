//! PNG encoder for rendered pages: 8-bit gray, RGB or RGBA, one IDAT
//! stream compressed with std.compress.flate, per-row adaptive filtering
//! (the minimum-sum-of-absolute-differences heuristic), and an optional
//! pHYs chunk carrying the resolution.
const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const ColorType = enum(u8) {
    gray = 0,
    rgb = 2,
    rgba = 6,

    pub fn channels(c: ColorType) usize {
        return switch (c) {
            .gray => 1,
            .rgb => 3,
            .rgba => 4,
        };
    }
};

pub const Options = struct {
    /// Pixels per inch, written as a pHYs chunk.
    dpi: ?f64 = null,
    /// Compression effort: 0 = fastest .. 9 = best (approximate).
    level: u4 = 6,
};

/// Encode `pixels` (rows top to bottom, `width * channels` bytes per row).
/// Caller frees the result.
pub fn encode(gpa: Allocator, pixels: []const u8, width: u32, height: u32, color: ColorType, opts: Options) Allocator.Error![]u8 {
    const ch = color.channels();
    const stride = @as(usize, width) * ch;
    std.debug.assert(pixels.len >= stride * height);

    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, stride * height / 3 + 1024);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll("\x89PNG\r\n\x1a\n") catch return error.OutOfMemory;

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = @backingInt(color);
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(w, "IHDR", &ihdr);

    if (opts.dpi) |dpi| {
        if (dpi > 0 and std.math.isFinite(dpi)) {
            const ppm: u32 = @intFromFloat(@min(4e9, @round(dpi / 0.0254)));
            var phys: [9]u8 = undefined;
            std.mem.writeInt(u32, phys[0..4], ppm, .big);
            std.mem.writeInt(u32, phys[4..8], ppm, .big);
            phys[8] = 1;
            try chunk(w, "pHYs", &phys);
        }
    }

    // Filter rows into one buffer, then deflate it.
    const filtered = try gpa.alloc(u8, (stride + 1) * height);
    defer gpa.free(filtered);
    const zero_row = try gpa.alloc(u8, stride);
    defer gpa.free(zero_row);
    @memset(zero_row, 0);
    const trial = try gpa.alloc(u8, stride);
    defer gpa.free(trial);
    for (0..height) |y| {
        const row = pixels[y * stride ..][0..stride];
        const prev = if (y == 0) zero_row else pixels[(y - 1) * stride ..][0..stride];
        const dst = filtered[y * (stride + 1) ..][0 .. stride + 1];
        var best_sum: u64 = std.math.maxInt(u64);
        for (0..5) |f| {
            const ft: u8 = @intCast(f);
            filterRow(ft, row, prev, ch, trial);
            var sum: u64 = 0;
            for (trial) |b| sum += @abs(@as(i8, @bitCast(b)));
            if (sum < best_sum) {
                best_sum = sum;
                dst[0] = ft;
                @memcpy(dst[1..], trial);
            }
        }
    }

    var z: std.Io.Writer.Allocating = try .initCapacity(gpa, filtered.len / 4 + 64);
    defer z.deinit();
    {
        const window = try gpa.alloc(u8, flate.max_window_len);
        defer gpa.free(window);
        const copts: flate.Compress.Options = if (opts.level <= 2) .fastest else if (opts.level >= 8) .best else .default;
        var c = flate.Compress.init(&z.writer, window, .zlib, copts) catch return error.OutOfMemory;
        c.writer.writeAll(filtered) catch return error.OutOfMemory;
        c.finish() catch return error.OutOfMemory;
    }
    try chunk(w, "IDAT", z.written());
    try chunk(w, "IEND", "");
    return out.toOwnedSlice();
}

fn chunk(w: *std.Io.Writer, typ: *const [4]u8, body: []const u8) Allocator.Error!void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(body.len), .big);
    var crc = std.hash.Crc32.init();
    crc.update(typ);
    crc.update(body);
    var crc_b: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_b, crc.final(), .big);
    w.writeAll(&len) catch return error.OutOfMemory;
    w.writeAll(typ) catch return error.OutOfMemory;
    w.writeAll(body) catch return error.OutOfMemory;
    w.writeAll(&crc_b) catch return error.OutOfMemory;
}

fn filterRow(ft: u8, row: []const u8, prev: []const u8, bpp: usize, out: []u8) void {
    switch (ft) {
        0 => @memcpy(out, row),
        1 => for (row, 0..) |b, i| {
            out[i] = b -% (if (i >= bpp) row[i - bpp] else 0);
        },
        2 => for (row, prev, 0..) |b, p, i| {
            out[i] = b -% p;
        },
        3 => for (row, 0..) |b, i| {
            const left: u16 = if (i >= bpp) row[i - bpp] else 0;
            out[i] = b -% @as(u8, @intCast((left + prev[i]) / 2));
        },
        else => for (row, 0..) |b, i| {
            const a: i16 = if (i >= bpp) row[i - bpp] else 0;
            const c: i16 = if (i >= bpp) prev[i - bpp] else 0;
            out[i] = b -% paeth(a, prev[i], c);
        },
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

test "encode and decode back" {
    const gpa = std.testing.allocator;
    const filters = @import("../filters.zig");
    var px: [5 * 3 * 3]u8 = undefined;
    for (&px, 0..) |*b, i| b.* = @truncate(i * 37);
    const png = try encode(gpa, &px, 5, 3, .rgb, .{ .dpi = 150 });
    defer gpa.free(png);
    try std.testing.expect(std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n"));
    try std.testing.expectEqual(@as(u32, 5), std.mem.readInt(u32, png[16..20], .big));
    // IDAT: inflate and unfilter.
    const idat = std.mem.indexOf(u8, png, "IDAT").?;
    const len = std.mem.readInt(u32, png[idat - 4 ..][0..4], .big);
    const raw = try filters.flateDecode(gpa, png[idat + 4 ..][0..len]);
    defer gpa.free(raw);
    const stride = 15;
    var prev: [stride]u8 = @splat(0);
    for (0..3) |y| {
        var row: [stride]u8 = undefined;
        @memcpy(&row, raw[y * (stride + 1) + 1 ..][0..stride]);
        filters.unfilterRow(raw[y * (stride + 1)], &row, &prev, 3);
        try std.testing.expectEqualSlices(u8, px[y * stride ..][0..stride], &row);
        prev = row;
    }
}
