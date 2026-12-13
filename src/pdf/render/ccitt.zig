//! CCITTFaxDecode (ISO 32000-1 7.4.6): bilevel image decompression for
//! ITU-T T.4 Group 3 (one-dimensional Modified Huffman and mixed one- and
//! two-dimensional coding) and ITU-T T.6 Group 4 (pure two-dimensional
//! coding), the usual compression of scanned PDF pages.
//!
//! Each line is decoded into its changing elements: the columns where the
//! colour flips, starting from white. They are painted into the packed
//! output row and kept as the reference line of the next two-dimensional
//! line. Code lookup is table driven: one 12-bit (white) or 13-bit (black)
//! lookup per run-length code and one 7-bit lookup per mode code.
//!
//! The input is untrusted. Every step either consumes input or ends the
//! image, nothing is indexed out of bounds and the output is capped by
//! `Params.max_pixels`. Corrupt or truncated data yields the rows decoded so
//! far (a broken row keeps what was decoded of it, the rest is white); rows
//! that were never decoded are white. In streams with EOL codes, decoding
//! resynchronises on the next EOL after a corrupt line. Uncompressed mode
//! (a T.4 extension that PDF producers do not use) ends decoding.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidData, ImageTooLarge } || Allocator.Error;

/// The /DecodeParms of a CCITTFaxDecode filter. DamagedRowsBeforeError has
/// no counterpart: damaged rows never make decoding fail.
pub const Params = struct {
    /// < 0: Group 4. 0: Group 3 one-dimensional. > 0: Group 3 with mixed
    /// one- and two-dimensional lines (the tag bit after each EOL decides).
    k: i32 = 0,
    /// Width of the image in pixels.
    columns: u32 = 1728,
    /// Height of the image; 0 decodes until the data or the block ends.
    rows: u32 = 0,
    /// When true black pixels are 1 bits, otherwise 0 bits.
    black_is_1: bool = false,
    /// Each encoded line (or the EOL before it) starts on a byte boundary.
    encoded_byte_align: bool = false,
    /// EOL codes are required before each line. They are accepted either way.
    end_of_line: bool = false,
    /// Stop at an EOFB (Group 4) or RTC (Group 3) code.
    end_of_block: bool = true,
    /// Upper bound on rows × columns, counting each row's padding to a
    /// whole byte. With `rows` = 0, decoding stops at this size.
    max_pixels: u64 = 1 << 28,
};

pub const Result = struct {
    /// Packed rows of `(columns + 7) / 8` bytes, most significant bit first.
    /// Padding bits at the end of a row are white.
    data: []u8,
    rows: u32,
    /// Bit offset in the input just past the decoded data, including an
    /// EOFB code that directly follows the last of `Params.rows` rows (for
    /// JBIG2, whose MMR bitmaps are packed one after another).
    end: u64,
};

/// Widest image accepted, which keeps all column arithmetic far from
/// overflow.
const max_columns = 1 << 30;

/// Decodes a CCITTFaxDecode stream into packed 1-bit rows; the caller frees
/// `data` with `gpa`. The row count is `params.rows` when given (rows past
/// the end of the data are white), otherwise the number of rows decoded.
pub fn decode(gpa: Allocator, data: []const u8, params: Params) Error!Result {
    const columns = params.columns;
    if (columns == 0) return error.InvalidData;
    if (columns > max_columns) return error.ImageTooLarge;
    const row_bytes: usize = (columns + 7) / 8;
    const row_pixels: u64 = @as(u64, row_bytes) * 8;
    if (row_pixels > params.max_pixels) return error.ImageTooLarge;
    const max_rows: u64 = if (params.rows != 0) blk: {
        if (@as(u64, params.rows) * row_pixels > params.max_pixels) return error.ImageTooLarge;
        break :blk params.rows;
    } else @min(params.max_pixels / row_pixels, std.math.maxInt(u32));

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (params.rows != 0) {
        const size = std.math.cast(usize, @as(u64, params.rows) * row_bytes) orelse return error.ImageTooLarge;
        try out.ensureTotalCapacityPrecise(gpa, size);
    }

    // A line has at most one change per column, and every change costs at
    // least one input bit, so neither bound is ever exceeded.
    const max_changes: usize = @intCast(@min(@as(u64, columns), @as(u64, data.len) * 8));
    const lines = try gpa.alloc(u32, 2 * (max_changes + sentinels));
    defer gpa.free(lines);

    var d: Decoder = .{
        .br = .init(data),
        .columns = columns,
        .k = params.k,
        .byte_align = params.encoded_byte_align,
        .end_of_line = params.end_of_line,
        .end_of_block = params.end_of_block,
        .ref = lines[0 .. max_changes + sentinels],
        .cur = lines[max_changes + sentinels ..],
        .max_changes = max_changes,
    };
    // The line above the first one is white.
    @memset(d.ref[0..sentinels], columns);

    var rows: u64 = 0;
    while (rows < max_rows) {
        const two_d = d.lineStart() orelse break;
        // Every line starts after the previous one, so decoding ends.
        const start = d.br.position();
        if (!d.first_line and start <= d.line_start) break;
        d.first_line = false;
        d.line_start = start;
        const status = if (two_d) d.decode2D() else d.decode1D();
        // Keep the decoded part of a broken line, white from where the last
        // decoded black run started.
        if (status != .complete and d.cur_len % 2 == 1) d.cur_len -= 1;
        if (status == .complete or d.line_progress) {
            const row = try out.addManyAsSlice(gpa, row_bytes);
            paintRow(row, d.cur[0..d.cur_len], columns, params.black_is_1);
            d.nextLine();
            rows += 1;
        }
        if (status == .bad) {
            // Without EOL codes there is no telling where the next line
            // starts.
            if (!d.expectEols() or !d.resync()) break;
        }
    }

    if (params.rows != 0 and rows == params.rows and d.k < 0 and d.br.peek(24) == eofb) d.br.consume(24);
    const end = d.br.position();
    if (params.rows != 0) {
        const missing: usize = @intCast((params.rows - rows) * row_bytes);
        @memset(out.addManyAsSliceAssumeCapacity(missing), if (params.black_is_1) 0x00 else 0xFF);
    }
    const n_rows: u32 = if (params.rows != 0) params.rows else @intCast(rows);
    return .{ .data = try out.toOwnedSlice(gpa), .rows = n_rows, .end = end };
}

/// The end-of-facsimile-block code of Group 4: two EOL codes.
const eofb = 0x001001;

/// Copies of the line width stored after a line's changing elements, so the
/// b1/b2 search on the reference line never runs off its end.
const sentinels = 3;

const Status = enum {
    /// The line reached its last column.
    complete,
    /// An EOL code (left unconsumed) came before the end of the line.
    short_eol,
    /// An invalid code, or the data ran out.
    bad,
};

const Decoder = struct {
    br: BitReader,
    columns: u32,
    k: i32,
    byte_align: bool,
    end_of_line: bool,
    end_of_block: bool,
    /// An EOL code has been seen before a line: the stream uses them.
    eols_seen: bool = false,
    /// No line has been started yet.
    first_line: bool = true,
    /// Bit position where the coded data of the last line started.
    line_start: u64 = 0,
    /// Changing elements of the reference (previous) line, followed by
    /// `sentinels` copies of `columns`.
    ref: []u32,
    /// Changing elements of the line being decoded.
    cur: []u32,
    cur_len: usize = 0,
    max_changes: usize,
    /// At least one code of the current line was decoded.
    line_progress: bool = false,

    /// Consumes what precedes a line: fill bits, EOL codes and the Group 3
    /// two-dimensional tag bit. Returns null at the end of the data or at an
    /// end-of-block code, otherwise whether the line is two-dimensional.
    fn lineStart(d: *Decoder) ?bool {
        const r = &d.br;
        var two_d = d.k < 0;
        var eols: u32 = 0;
        const first = d.first_line;
        while (true) {
            // Byte-aligned streams without EOL codes pad lines with zero
            // bits, which together with a line's leading zeros can mimic an
            // EOL. Until EOLs are known to be used, one only counts if it
            // starts on or after the byte boundary.
            const strict = d.byte_align and !d.end_of_line and !d.eols_seen;
            switch (r.findEol(strict)) {
                .end => return null,
                .none => {
                    // When every line starts with an EOL, anything else
                    // before one is junk, such as the rest of a line wider
                    // than Columns. The first line's EOL is optional.
                    if (eols != 0 or first or !d.expectEols()) break;
                    if (!d.resync()) return null;
                },
                .eol => {
                    d.eols_seen = true;
                    eols += 1;
                    if (d.k > 0) two_d = r.readTag() orelse return null;
                    // Two EOLs in a row: EOFB (Group 4) or the start of RTC
                    // (Group 3), as a line is never empty. Some encoders
                    // start the data with two.
                    if (eols >= 2 and d.end_of_block and !first) return null;
                },
            }
        }
        if (eols == 0) {
            if (d.byte_align) r.alignToByte();
            if (d.k > 0) two_d = r.readTag() orelse return null;
        }
        if (r.avail == 0) return null;
        return if (d.k == 0) false else two_d;
    }

    /// Whether lines are preceded by EOL codes: required by EndOfLine, or
    /// seen in a Group 3 stream (where encoders write one before each line
    /// whether or not the flag says so).
    fn expectEols(d: *const Decoder) bool {
        return d.end_of_line or (d.k >= 0 and d.eols_seen);
    }

    /// Moves to the next EOL code, leaving it unconsumed, after a broken or
    /// overlong line. The line's last code may have read into the EOL, but
    /// no code ends in more than three zero bits, so the search starts a
    /// little before the current position (and after the line's start,
    /// so the next line starts after it). Returns false at the end of the
    /// data.
    fn resync(d: *Decoder) bool {
        d.br.seek(@max(d.line_start, d.br.position() -| 16));
        return d.br.skipToEol();
    }

    /// Decodes a Modified Huffman line: alternating white and black runs,
    /// starting with white.
    fn decode1D(d: *Decoder) Status {
        const r = &d.br;
        const columns = d.columns;
        var a0: u32 = 0;
        var white = true;
        d.cur_len = 0;
        d.line_progress = false;
        while (a0 < columns) {
            const run = readRun(r, white) catch |err| return statusOf(err);
            const a1 = @min(a0 + run, columns);
            if (a1 < columns) d.push(a1) catch return .bad;
            a0 = a1;
            white = !white;
            d.line_progress = true;
        }
        return .complete;
    }

    /// Decodes a line coded relative to the reference line (T.4 4.2, T.6).
    fn decode2D(d: *Decoder) Status {
        const r = &d.br;
        const ref = d.ref;
        const columns: i64 = d.columns;
        // a0 starts on an imaginary white pixel just left of the line.
        var a0: i64 = -1;
        var white = true;
        var bi: usize = 0;
        d.cur_len = 0;
        d.line_progress = false;
        while (a0 < columns) {
            // b1: the first change on the reference line right of a0 to the
            // colour opposite a0's. Changes at even indices turn black.
            // The sentinels stop this loop, as a0 < columns.
            while (ref[bi] <= a0) bi += 1;
            if (bi & 1 == @intFromBool(white)) bi += 1;
            const b1: i64 = ref[bi];
            const m = mode_table[r.peek(7)];
            switch (m.mode) {
                .vertical => {
                    r.consume(m.len);
                    // a0 < columns keeps the bounds in order; @min and
                    // @max would not trap even if they were not.
                    const a1 = @min(@max(b1 + m.delta, @max(a0, 0)), columns);
                    if (a1 < columns) d.push(@intCast(a1)) catch return .bad;
                    a0 = a1;
                    white = !white;
                },
                .pass => {
                    r.consume(m.len);
                    a0 = ref[bi + 1];
                },
                .horizontal => {
                    r.consume(m.len);
                    const run1 = readRun(r, white) catch |err| return statusOf(err);
                    const run2 = readRun(r, !white) catch |err| return statusOf(err);
                    const a1 = @min(@max(a0, 0) + run1, columns);
                    const a2 = @min(a1 + run2, columns);
                    if (a1 < columns) d.push(@intCast(a1)) catch return .bad;
                    if (a2 < columns) d.push(@intCast(a2)) catch return .bad;
                    a0 = a2;
                },
                .zeros => return if (r.peek(12) == 1) .short_eol else .bad,
                .invalid => return .bad,
            }
            if (r.overrun) return .bad;
            d.line_progress = true;
            // a0 never moves left, so only the element skipped for its colour
            // can be the next b1 (after a vertical mode to the left of b1).
            bi -|= 1;
        }
        return .complete;
    }

    /// Appends a changing element. Elements arrive in non-decreasing order;
    /// a repeated column means two changes that cancel out.
    fn push(d: *Decoder, x: u32) error{Full}!void {
        if (d.cur_len != 0 and d.cur[d.cur_len - 1] == x) {
            d.cur_len -= 1;
            return;
        }
        if (d.cur_len >= d.max_changes) return error.Full;
        d.cur[d.cur_len] = x;
        d.cur_len += 1;
    }

    /// Makes the line just decoded the reference line.
    fn nextLine(d: *Decoder) void {
        @memset(d.cur[d.cur_len..][0..sentinels], d.columns);
        std.mem.swap([]u32, &d.ref, &d.cur);
        d.cur_len = 0;
    }
};

fn statusOf(err: RunError) Status {
    return switch (err) {
        error.Eol => .short_eol,
        error.Bad => .bad,
    };
}

const RunError = error{ Eol, Bad };

/// Reads one run length: any make-up codes followed by a terminating code.
/// An EOL code is left unconsumed.
fn readRun(r: *BitReader, white: bool) RunError!u32 {
    var run: u32 = 0;
    while (true) {
        const entry = if (white) white_table[r.peek(12)] else black_table[r.peek(13)];
        const len = entry >> 12;
        if (len == 0) return error.Bad;
        const value = entry & 0xFFF;
        if (value == eol_value) return error.Eol;
        r.consume(len);
        if (r.overrun) return error.Bad;
        // Runs past the line end are clipped by the caller; capping here
        // keeps garbage chains of make-up codes from overflowing.
        run = @min(run + value, max_columns);
        if (value < 64) return run;
    }
}

const EolScan = enum { none, eol, end };

/// Reads the input as a bit stream, most significant bit of each byte
/// first. Past the end of the data it yields zero bits and counts them, so
/// lookups never need a bounds check.
const BitReader = struct {
    data: []const u8,
    /// Index of the next byte of `data` to load into `buf`.
    pos: usize = 0,
    /// Upcoming bits, the next one in the most significant position. Bits
    /// beyond `count` are zero.
    buf: u64 = 0,
    count: u32 = 0,
    /// Bits of `data` not consumed yet.
    avail: u64,
    /// A code was read past the end of the data.
    overrun: bool = false,

    fn init(data: []const u8) BitReader {
        return .{ .data = data, .avail = @as(u64, data.len) * 8 };
    }

    /// Offset of the next bit in the data.
    fn position(r: *const BitReader) u64 {
        return @as(u64, r.data.len) * 8 - r.avail;
    }

    /// Moves to a bit offset no further than the end of the data.
    fn seek(r: *BitReader, bit: u64) void {
        const byte: usize = @intCast(@min(bit / 8, r.data.len));
        r.pos = byte;
        r.buf = 0;
        r.count = 0;
        r.avail = (@as(u64, r.data.len) - byte) * 8;
        r.overrun = false;
        r.refill();
        if (bit / 8 < r.data.len) r.consume(@intCast(bit % 8));
    }

    /// Ensures at least 57 bits are buffered.
    fn refill(r: *BitReader) void {
        if (r.count > 56) return;
        if (r.data.len - r.pos >= 8) {
            const v = std.mem.readInt(u64, r.data[r.pos..][0..8], .big);
            // Load as many whole bytes as fit.
            const n = (64 - r.count) / 8;
            const top = if (n == 8) v else v & ~(~@as(u64, 0) >> @intCast(n * 8));
            r.buf |= top >> @intCast(r.count);
            r.pos += n;
            r.count += n * 8;
        } else {
            while (r.count <= 56) : (r.count += 8) {
                if (r.pos < r.data.len) {
                    r.buf |= @as(u64, r.data[r.pos]) << @intCast(56 - r.count);
                    r.pos += 1;
                }
            }
        }
    }

    /// Returns the next `n` bits without consuming them.
    fn peek(r: *BitReader, comptime n: u6) u32 {
        r.refill();
        return @intCast(r.buf >> (64 - @as(u7, n)));
    }

    /// Drops `n` bits, which must be buffered (`n` <= `count`).
    fn consume(r: *BitReader, n: u32) void {
        std.debug.assert(n <= r.count);
        r.buf = if (n >= 64) 0 else r.buf << @intCast(n);
        r.count -= n;
        if (n > r.avail) {
            r.overrun = true;
            r.avail = 0;
        } else {
            r.avail -= n;
        }
    }

    /// Skips to the next byte boundary of the data.
    fn alignToByte(r: *BitReader) void {
        r.refill();
        // The data is whole bytes, so the bits left say how far it is.
        r.consume(@intCast(r.avail % 8));
    }

    /// Reads the Group 3 tag bit: true when the next line is
    /// two-dimensional. Null at the end of the data.
    fn readTag(r: *BitReader) ?bool {
        r.refill();
        if (r.avail == 0) return null;
        const bit = r.peek(1);
        r.consume(1);
        return bit == 0;
    }

    /// Consumes an EOL code (eleven zeros and a one) at the current
    /// position, after any number of zero fill bits. Returns `.none`, having
    /// consumed nothing, when the next bits are something else, and `.end`
    /// when only zero bits remain. When `strict`, the EOL must start at or
    /// after the next byte boundary.
    fn findEol(r: *BitReader, strict: bool) EolScan {
        const pad = r.avail % 8;
        var zeros: u64 = 0;
        while (true) {
            r.refill();
            if (r.avail == 0) return .end;
            const valid: u32 = @intCast(@min(r.count, r.avail));
            const lz: u32 = @clz(r.buf);
            if (lz >= valid) {
                // Nothing but zeros buffered: either the data ends with them
                // or the run is long enough (at least 57) to be fill.
                r.consume(valid);
                zeros += valid;
                continue;
            }
            // Fewer than 57 zeros mean nothing was consumed above.
            const run = zeros + lz;
            if (run < 11) return .none;
            if (strict and run < pad + 11) return .none;
            r.consume(lz + 1);
            return .eol;
        }
    }

    /// Moves to the start of the next EOL code, leaving it unconsumed.
    /// Returns false if the data ends first.
    fn skipToEol(r: *BitReader) bool {
        while (true) {
            r.refill();
            if (r.avail == 0) return false;
            const valid: u32 = @intCast(@min(r.count, r.avail));
            const lz: u32 = @clz(r.buf);
            if (lz >= valid) {
                if (r.avail <= r.count) {
                    r.consume(valid);
                    return false;
                }
                // All of the (at least 57) buffered bits are zero. Keep the
                // last 11, which may begin an EOL.
                r.consume(valid - 11);
                continue;
            }
            if (lz >= 11) {
                r.consume(lz - 11);
                return true;
            }
            r.consume(lz + 1);
        }
    }
};

/// Paints a line from its changing elements. Pixels start white; each pair
/// of changes delimits a black run, and an odd last change runs black to the
/// end of the line.
fn paintRow(row: []u8, changes: []const u32, columns: u32, black_is_1: bool) void {
    @memset(row, if (black_is_1) 0x00 else 0xFF);
    var i: usize = 0;
    while (i < changes.len) : (i += 2) {
        const end = if (i + 1 < changes.len) changes[i + 1] else columns;
        paintBlack(row, changes[i], end, black_is_1);
    }
}

/// Paints the pixels [start, end) black; `end` <= the row's column count.
fn paintBlack(row: []u8, start: u32, end: u32, black_is_1: bool) void {
    if (start >= end) return;
    const first = start / 8;
    const last = (end - 1) / 8;
    const head = @as(u8, 0xFF) >> @intCast(start % 8);
    const tail = @as(u8, 0xFF) << @intCast(7 - (end - 1) % 8);
    if (first == last) {
        setBits(&row[first], head & tail, black_is_1);
        return;
    }
    setBits(&row[first], head, black_is_1);
    @memset(row[first + 1 .. last], if (black_is_1) 0xFF else 0x00);
    setBits(&row[last], tail, black_is_1);
}

fn setBits(byte: *u8, mask: u8, black_is_1: bool) void {
    if (black_is_1) byte.* |= mask else byte.* &= ~mask;
}

// Code tables (ITU-T T.4 tables 1 to 4), written as bit strings.

/// Terminating codes for white runs of 0 to 63 pixels.
const white_terminating = [64][]const u8{
    "00110101", "000111",   "0111",     "1000",     "1011",     "1100",     "1110",     "1111",
    "10011",    "10100",    "00111",    "01000",    "001000",   "000011",   "110100",   "110101",
    "101010",   "101011",   "0100111",  "0001100",  "0001000",  "0010111",  "0000011",  "0000100",
    "0101000",  "0101011",  "0010011",  "0100100",  "0011000",  "00000010", "00000011", "00011010",
    "00011011", "00010010", "00010011", "00010100", "00010101", "00010110", "00010111", "00101000",
    "00101001", "00101010", "00101011", "00101100", "00101101", "00000100", "00000101", "00001010",
    "00001011", "01010010", "01010011", "01010100", "01010101", "00100100", "00100101", "01011000",
    "01011001", "01011010", "01011011", "01001010", "01001011", "00110010", "00110011", "00110100",
};

/// Make-up codes for white runs of 64 to 1728 pixels, in steps of 64.
const white_makeup = [27][]const u8{
    "11011",     "10010",     "010111",    "0110111",   "00110110",  "00110111",  "01100100",
    "01100101",  "01101000",  "01100111",  "011001100", "011001101", "011010010", "011010011",
    "011010100", "011010101", "011010110", "011010111", "011011000", "011011001", "011011010",
    "011011011", "010011000", "010011001", "010011010", "011000",    "010011011",
};

/// Terminating codes for black runs of 0 to 63 pixels.
const black_terminating = [64][]const u8{
    "0000110111",   "010",          "11",           "10",           "011",          "0011",
    "0010",         "00011",        "000101",       "000100",       "0000100",      "0000101",
    "0000111",      "00000100",     "00000111",     "000011000",    "0000010111",   "0000011000",
    "0000001000",   "00001100111",  "00001101000",  "00001101100",  "00000110111",  "00000101000",
    "00000010111",  "00000011000",  "000011001010", "000011001011", "000011001100", "000011001101",
    "000001101000", "000001101001", "000001101010", "000001101011", "000011010010", "000011010011",
    "000011010100", "000011010101", "000011010110", "000011010111", "000001101100", "000001101101",
    "000011011010", "000011011011", "000001010100", "000001010101", "000001010110", "000001010111",
    "000001100100", "000001100101", "000001010010", "000001010011", "000000100100", "000000110111",
    "000000111000", "000000100111", "000000101000", "000001011000", "000001011001", "000000101011",
    "000000101100", "000001011010", "000001100110", "000001100111",
};

/// Make-up codes for black runs of 64 to 1728 pixels, in steps of 64.
const black_makeup = [27][]const u8{
    "0000001111",    "000011001000",  "000011001001",  "000001011011",  "000000110011",
    "000000110100",  "000000110101",  "0000001101100", "0000001101101", "0000001001010",
    "0000001001011", "0000001001100", "0000001001101", "0000001110010", "0000001110011",
    "0000001110100", "0000001110101", "0000001110110", "0000001110111", "0000001010010",
    "0000001010011", "0000001010100", "0000001010101", "0000001011010", "0000001011011",
    "0000001100100", "0000001100101",
};

/// Make-up codes shared by both colours for runs of 1792 to 2560 pixels,
/// in steps of 64.
const extended_makeup = [13][]const u8{
    "00000001000",  "00000001100",  "00000001101",  "000000010010", "000000010011",
    "000000010100", "000000010101", "000000010110", "000000010111", "000000011100",
    "000000011101", "000000011110", "000000011111",
};

const eol_code = [1][]const u8{"000000000001"};

/// Run value stored for the EOL code in the run-length tables.
const eol_value = 0xFFF;

/// Lookup table indexed by the next `width` bits: the code length in the
/// top 4 bits and the run length (or `eol_value`) in the low 12; 0 for
/// invalid bit patterns.
fn RunTable(comptime width: u4) type {
    return [1 << width]u16;
}

fn addCodes(comptime width: u4, table: *RunTable(width), codes: []const []const u8, first: u16, step: u16) void {
    for (codes, 0..) |bits, i| {
        var code: usize = 0;
        for (bits) |c| code = code * 2 + (c - '0');
        const shift = width - bits.len;
        const value: u16 = first + step * i;
        const start = code << shift;
        for (start..start + (1 << shift)) |j| {
            if (table[j] != 0) @compileError("overlapping CCITT codes");
            table[j] = @as(u16, bits.len) << 12 | value;
        }
    }
}

const white_table: RunTable(12) = blk: {
    @setEvalBranchQuota(200_000);
    var t: RunTable(12) = @splat(0);
    addCodes(12, &t, &white_terminating, 0, 1);
    addCodes(12, &t, &white_makeup, 64, 64);
    addCodes(12, &t, &extended_makeup, 1792, 64);
    addCodes(12, &t, &eol_code, eol_value, 0);
    break :blk t;
};

const black_table: RunTable(13) = blk: {
    @setEvalBranchQuota(200_000);
    var t: RunTable(13) = @splat(0);
    addCodes(13, &t, &black_terminating, 0, 1);
    addCodes(13, &t, &black_makeup, 64, 64);
    addCodes(13, &t, &extended_makeup, 1792, 64);
    addCodes(13, &t, &eol_code, eol_value, 0);
    break :blk t;
};

const Mode = enum(u8) {
    invalid,
    pass,
    horizontal,
    vertical,
    /// Seven zero bits: the start of an EOL code, or garbage.
    zeros,
};

const ModeCode = struct { mode: Mode = .invalid, len: u8 = 0, delta: i8 = 0 };

/// Two-dimensional mode codes (T.4 table 4), indexed by the next 7 bits.
/// 0000001 introduces extensions such as uncompressed mode, which are not
/// supported and stay invalid.
const mode_table: [128]ModeCode = blk: {
    const codes = [_]struct { []const u8, ModeCode }{
        .{ "1", .{ .mode = .vertical, .delta = 0 } },
        .{ "011", .{ .mode = .vertical, .delta = 1 } },
        .{ "000011", .{ .mode = .vertical, .delta = 2 } },
        .{ "0000011", .{ .mode = .vertical, .delta = 3 } },
        .{ "010", .{ .mode = .vertical, .delta = -1 } },
        .{ "000010", .{ .mode = .vertical, .delta = -2 } },
        .{ "0000010", .{ .mode = .vertical, .delta = -3 } },
        .{ "0001", .{ .mode = .pass } },
        .{ "001", .{ .mode = .horizontal } },
        .{ "0000000", .{ .mode = .zeros } },
    };
    var t: [128]ModeCode = @splat(.{});
    for (codes) |c| {
        var code: usize = 0;
        for (c[0]) |ch| code = code * 2 + (ch - '0');
        const shift = 7 - c[0].len;
        var entry = c[1];
        entry.len = c[0].len;
        for (code << shift..(code + 1) << shift) |j| {
            if (t[j].mode != .invalid) @compileError("overlapping CCITT mode codes");
            t[j] = entry;
        }
    }
    break :blk t;
};

// Tests

const testing = std.testing;

/// Packs a string of '0' and '1' (spaces ignored) into bytes, zero-padded.
fn bitString(comptime s: []const u8) []const u8 {
    const bytes = comptime blk: {
        var n = 0;
        for (s) |c| n += @intFromBool(c != ' ');
        var out: [(n + 7) / 8]u8 = @splat(0);
        var i = 0;
        for (s) |c| {
            if (c == ' ') continue;
            if (c == '1') out[i / 8] |= 0x80 >> (i % 8);
            i += 1;
        }
        break :blk out;
    };
    return &bytes;
}

fn expectDecoded(data: []const u8, params: Params, want: []const u8) !void {
    const res = try decode(testing.allocator, data, params);
    defer testing.allocator.free(res.data);
    try testing.expectEqualSlices(u8, want, res.data);
}

const eol = "000000000001 ";

test "hand-made streams" {
    // Eight columns: white 3, black 2, white 3 is 1000 11 1000 in one
    // dimension; 0xE7 with black as 0 bits, 0x18 with black as 1 bits.
    const line = "1000 11 1000 ";
    const mh = bitString(line ++ line);
    try expectDecoded(mh, .{ .columns = 8, .black_is_1 = true }, &.{ 0x18, 0x18 });
    try expectDecoded(mh, .{ .columns = 8 }, &.{ 0xE7, 0xE7 });
    // Rows beyond the data are white.
    try expectDecoded(mh, .{ .columns = 8, .rows = 4 }, &.{ 0xE7, 0xE7, 0xFF, 0xFF });
    // Rows past Rows are not decoded.
    try expectDecoded(mh, .{ .columns = 8, .rows = 1 }, &.{0xE7});

    // EOLs; RTC ends the data unless EndOfBlock is false.
    const rtc = eol ++ eol ++ eol ++ eol ++ eol ++ eol;
    const with_rtc = bitString(eol ++ line ++ eol ++ line ++ rtc ++ line);
    try expectDecoded(with_rtc, .{ .columns = 8, .end_of_line = true }, &.{ 0xE7, 0xE7 });
    try expectDecoded(with_rtc, .{ .columns = 8, .end_of_block = false }, &.{ 0xE7, 0xE7, 0xE7 });
    // Two EOLs before the first line do not end the data.
    try expectDecoded(bitString(eol ++ eol ++ line), .{ .columns = 8 }, &.{0xE7});
    // An EOL with fill bits, and the junk after a line too long for Columns
    // (black 2, white 3 again) skipped up to the next EOL.
    try expectDecoded(
        bitString(eol ++ line ++ "11 1000 0000000" ++ eol ++ line),
        .{ .columns = 8 },
        &.{ 0xE7, 0xE7 },
    );

    // Group 3 two-dimensional, the tag bit after each EOL: a 1D line, a 2D
    // line shifted right by one (VR1 VR1 V0: white 4, black 2, white 2),
    // then a white 2D line (pass mode, V0).
    const eol1 = eol ++ "1 ";
    const rtc_2d = eol1 ++ eol1 ++ eol1 ++ eol1 ++ eol1 ++ eol1;
    const g32d = bitString(eol ++ "1 " ++ line ++ eol ++ "0 011 011 1 " ++ eol ++ "0 0001 1 " ++ rtc_2d ++ line);
    try expectDecoded(g32d, .{ .k = 2, .columns = 8 }, &.{ 0xE7, 0xF3, 0xFF });
    // The same lines in Group 4: horizontal mode (001 1000 11) and V0 for
    // the first; then EOFB.
    const g4 = bitString("001 1000 11 1 " ++ "011 011 1 " ++ "0001 1 " ++ eol ++ eol);
    try expectDecoded(g4, .{ .k = -1, .columns = 8 }, &.{ 0xE7, 0xF3, 0xFF });
    try expectDecoded(g4, .{ .k = -1, .columns = 8, .rows = 4 }, &.{ 0xE7, 0xF3, 0xFF, 0xFF });
    // Vertical modes to the left: white 1, black 1, white 6 below
    // white 3, black 2, white 3 (VL2, VL3, V0).
    try expectDecoded(
        bitString("001 1000 11 1 " ++ "000010 0000010 1 " ++ eol ++ eol),
        .{ .k = -1, .columns = 8 },
        &.{ 0xE7, 0xBF },
    );

    // Five columns (not a multiple of 8): white 1, black 3, white 1.
    try expectDecoded(bitString("000111 10 000111"), .{ .columns = 5, .black_is_1 = true }, &.{0x70});
    try expectDecoded(bitString("001 000111 10 1 111"), .{ .k = -1, .columns = 5 }, &.{ 0x8F, 0x8F });

    // Byte-aligned lines in Group 4.
    try expectDecoded(
        bitString("001 1000 11 1 000000 " ++ "1 1 1 00000"),
        .{ .k = -1, .columns = 8, .encoded_byte_align = true },
        &.{ 0xE7, 0xE7 },
    );
    // Six zero bits of padding and a line starting with VR3 (0000011) look
    // like an EOL, but one that starts before the byte boundary. Sixteen
    // columns: white 3, black 2, white 11; then white 6, black 10.
    try expectDecoded(
        bitString("001 1000 11 1 000000 " ++ "0000011 1"),
        .{ .k = -1, .columns = 16, .encoded_byte_align = true },
        &.{ 0xE7, 0xFF, 0xFC, 0x00 },
    );
}

test "the end of the data, past an EOFB after the last row" {
    const gpa = testing.allocator;
    // Two rows of 13 bits, EOFB (24 bits), then other data.
    const data = bitString("001 1000 11 1 111 " ++ eol ++ eol ++ "1111111");
    var res = try decode(gpa, data, .{ .k = -1, .columns = 8, .rows = 2 });
    gpa.free(res.data);
    try testing.expectEqual(@as(u64, 37), res.end);
    // Without Rows the decoder stops at the EOFB, having read it.
    res = try decode(gpa, data, .{ .k = -1, .columns = 8 });
    gpa.free(res.data);
    try testing.expectEqual(@as(u64, 37), res.end);
    // No EOFB: the end of the last row.
    res = try decode(gpa, bitString("001 1000 11 1 111 1111"), .{ .k = -1, .columns = 8, .rows = 2 });
    gpa.free(res.data);
    try testing.expectEqual(@as(u64, 13), res.end);
}

test "parameter checks" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidData, decode(gpa, "", .{ .columns = 0 }));
    try testing.expectError(error.ImageTooLarge, decode(gpa, "", .{ .columns = 1 << 31 }));
    try testing.expectError(error.ImageTooLarge, decode(gpa, "", .{ .columns = 100_000, .rows = 100_000 }));
    try testing.expectError(error.ImageTooLarge, decode(gpa, "", .{ .columns = 64, .rows = 2, .max_pixels = 64 }));
    const empty = try decode(gpa, "", .{});
    defer gpa.free(empty.data);
    try testing.expectEqual(@as(u32, 0), empty.rows);
    const blank = try decode(gpa, "", .{ .columns = 10, .rows = 3, .black_is_1 = true });
    defer gpa.free(blank.data);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0 }, blank.data);
}

/// A P4 bitmap: 1 bits are black.
const Pbm = struct {
    width: u32,
    height: u32,
    bits: []const u8,

    fn parse(bytes: []const u8) !Pbm {
        var it = std.mem.tokenizeAny(u8, bytes, " \t\r\n");
        if (!std.mem.eql(u8, it.next() orelse return error.BadPbm, "P4")) return error.BadPbm;
        const w = try std.fmt.parseInt(u32, it.next() orelse return error.BadPbm, 10);
        const h = try std.fmt.parseInt(u32, it.next() orelse return error.BadPbm, 10);
        // A single whitespace byte separates the header from the raster.
        const start = it.index + 1;
        const size = (w + 7) / 8 * h;
        if (bytes.len < start + size) return error.BadPbm;
        return .{ .width = w, .height = h, .bits = bytes[start..][0..size] };
    }

    fn pixel(p: Pbm, x: usize, y: usize) bool {
        return pixelOf(p.bits, p.width, x, y);
    }
};

fn pixelOf(bits: []const u8, width: u32, x: usize, y: usize) bool {
    const row_bytes = (width + 7) / 8;
    return (bits[y * row_bytes + x / 8] >> @intCast(7 - x % 8)) & 1 == 1;
}

/// Compares row `y` of a decoded image, `width` pixels wide, with the
/// bitmap; pixels right of the bitmap must be white.
fn rowMatches(want: Pbm, got: []const u8, width: u32, y: usize, black_is_1: bool) bool {
    for (0..width) |x| {
        const black = pixelOf(got, width, x, y) == black_is_1;
        if (black != (x < want.width and want.pixel(x, y))) return false;
    }
    return true;
}

/// Checks the first `rows` rows of a decoded image.
fn expectRows(want: Pbm, got: []const u8, width: u32, rows: usize, black_is_1: bool) !void {
    for (0..rows) |y| {
        if (!rowMatches(want, got, width, y, black_is_1)) {
            std.debug.print("row {d} differs\n", .{y});
            return error.TestExpectedEqual;
        }
    }
}

const FixtureCase = struct {
    /// File name suffix after the image name.
    suffix: []const u8,
    k: i32,
    byte_align: bool = false,
    eol: bool = false,
    eob: bool = true,
    /// Lines are coded 1728 pixels wide, the bitmap on their left.
    fax_width: bool = false,

    fn params(c: FixtureCase, want: Pbm) Params {
        return .{
            .k = c.k,
            .columns = if (c.fax_width) 1728 else want.width,
            .encoded_byte_align = c.byte_align,
            .end_of_line = c.eol,
            .end_of_block = c.eob,
        };
    }

    /// ImageMagick's fax encoder only made streams for bitmaps that fit.
    fn appliesTo(c: FixtureCase, want: Pbm) bool {
        return !std.mem.eql(u8, c.suffix, ".im.g3") or want.width <= 1728;
    }
};

/// Encodings of every fixture image; see tests/fixtures/images/ccitt/make.py.
const fixture_cases = [_]FixtureCase{
    // libtiff Group 4, ending with EOFB.
    .{ .suffix = ".g4", .k = -1 },
    .{ .suffix = ".g4", .k = -1, .eob = false },
    // libtiff Group 3 1D with byte-aligned EOLs (TIFF fill bits).
    .{ .suffix = ".fill.g3", .k = 0, .byte_align = true, .eol = true },
    .{ .suffix = ".fill.g3", .k = 0 },
    // ImageMagick's own Group 3 1D encoder: EOLs, RTC, 1728-pixel lines.
    .{ .suffix = ".im.g3", .k = 0, .eol = true, .fax_width = true },
    .{ .suffix = ".im.g3", .k = 0, .eob = false, .fax_width = true },
    // The same with Columns narrower than the coded lines: the rest of
    // each line is skipped up to the next EOL.
    .{ .suffix = ".im.g3", .k = 0, .eol = true },
    .{ .suffix = ".im.g3", .k = 0 },
    // Group 3 2D, K = 4, EOLs, RTC.
    .{ .suffix = ".2d.g3", .k = 4, .eol = true },
    .{ .suffix = ".2d.g3", .k = 1 },
    // Group 3 2D, K = 2, byte-aligned EOLs.
    .{ .suffix = ".2dfill.g3", .k = 2, .byte_align = true, .eol = true },
    .{ .suffix = ".2dfill.g3", .k = 2, .byte_align = true },
    // Group 3 1D without EOLs.
    .{ .suffix = ".mh.g3", .k = 0, .eob = false },
    .{ .suffix = ".mh.g3", .k = 0 },
    // Group 3 1D without EOLs, each line byte-aligned (TIFF CCITT RLE).
    .{ .suffix = ".rle.g3", .k = 0, .byte_align = true },
    // Group 4 with each line byte-aligned, then EOFB.
    .{ .suffix = ".align.g4", .k = -1, .byte_align = true },
};

const fixture_images = [_][]const u8{ "text", "runs", "white", "black", "noise" };

fn readFixture(dir: std.Io.Dir, name: []const u8) ![]u8 {
    return dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
}

test "fixtures (tests/fixtures/images/ccitt)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/images/ccitt", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    for (fixture_images) |image| {
        var name_buf: [64]u8 = undefined;
        const pbm_bytes = try readFixture(dir, try std.fmt.bufPrint(&name_buf, "{s}.pbm", .{image}));
        defer gpa.free(pbm_bytes);
        const want = try Pbm.parse(pbm_bytes);
        for (fixture_cases) |c| {
            if (!c.appliesTo(want)) continue;
            const name = try std.fmt.bufPrint(&name_buf, "{s}{s}", .{ image, c.suffix });
            const stream = try readFixture(dir, name);
            defer gpa.free(stream);
            for ([_]u32{ want.height, 0 }) |rows| {
                for ([_]bool{ false, true }) |black_is_1| {
                    var params = c.params(want);
                    params.rows = rows;
                    params.black_is_1 = black_is_1;
                    const res = try decode(gpa, stream, params);
                    defer gpa.free(res.data);
                    expectRows(want, res.data, params.columns, want.height, black_is_1) catch |err| {
                        std.debug.print("{s} {any}\n", .{ name, params });
                        return err;
                    };
                    try testing.expectEqual(want.height, res.rows);
                    try testing.expectEqual((params.columns + 7) / 8 * want.height, res.data.len);
                }
            }
        }
    }
}

/// Decodes and checks the invariants that hold for any input.
fn decodeAny(data: []const u8, params: Params) !Result {
    const res = try decode(testing.allocator, data, params);
    const row_bytes = (params.columns + 7) / 8;
    if (params.rows != 0) try testing.expectEqual(params.rows, res.rows);
    try testing.expectEqual(@as(usize, res.rows) * row_bytes, res.data.len);
    try testing.expect(@as(u64, res.rows) * row_bytes * 8 <= params.max_pixels);
    return res;
}

test "truncated fixtures decode the complete rows" {
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/images/ccitt", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    const pbm_bytes = try readFixture(dir, "text.pbm");
    defer gpa.free(pbm_bytes);
    const want = try Pbm.parse(pbm_bytes);
    for (fixture_cases) |c| {
        var name_buf: [64]u8 = undefined;
        const stream = try readFixture(dir, try std.fmt.bufPrint(&name_buf, "text{s}", .{c.suffix}));
        defer gpa.free(stream);
        const params = c.params(want);
        const full = try decode(gpa, stream, params);
        defer gpa.free(full.data);
        try expectRows(want, full.data, params.columns, want.height, false);
        const row_bytes = (params.columns + 7) / 8;
        for (0..stream.len + 1) |len| {
            // Every length near the ends, every third one in between.
            if (len > 64 and len + 16 < stream.len and len % 3 != 0) continue;
            const res = try decodeAny(stream[0..len], params);
            defer gpa.free(res.data);
            try testing.expect(res.rows <= want.height);
            // All rows but a cut-off last one are exact.
            const exact = (res.rows -| 1) * row_bytes;
            try testing.expectEqualSlices(u8, full.data[0..exact], res.data[0..exact]);

            var with_rows = params;
            with_rows.rows = want.height;
            const padded = try decodeAny(stream[0..len], with_rows);
            defer gpa.free(padded.data);
        }
    }
}

/// Marks the bytes holding part of a run of 11 or more zero bits: the
/// zeros of the EOL codes and their fill.
fn zeroRunBytes(data: []const u8) ![]bool {
    const marks = try testing.allocator.alloc(bool, data.len);
    @memset(marks, false);
    const bits = data.len * 8;
    var run_start: usize = 0;
    for (0..bits + 1) |i| {
        if (i < bits and (data[i / 8] >> @intCast(7 - i % 8)) & 1 == 0) continue;
        if (i - run_start >= 11) @memset(marks[run_start / 8 .. (i - 1) / 8 + 1], true);
        run_start = i + 1;
    }
    return marks;
}

test "EOL codes resynchronise after a corrupt line" {
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/images/ccitt", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    const pbm_bytes = try readFixture(dir, "text.pbm");
    defer gpa.free(pbm_bytes);
    const want = try Pbm.parse(pbm_bytes);
    const cases = [_]struct { FixtureCase, usize }{
        // One-dimensional lines: only the damaged line is wrong.
        .{ .{ .suffix = ".fill.g3", .k = 0, .byte_align = true, .eol = true }, 1 },
        .{ .{ .suffix = ".im.g3", .k = 0, .eol = true, .fax_width = true }, 1 },
        .{ .{ .suffix = ".im.g3", .k = 0 }, 1 },
        // K = 4: the damage carries on to the next one-dimensional line.
        .{ .{ .suffix = ".2d.g3", .k = 4, .eol = true }, 4 },
    };
    for (cases) |case| {
        const c, const max_bad = case;
        var name_buf: [64]u8 = undefined;
        const stream = try readFixture(dir, try std.fmt.bufPrint(&name_buf, "text{s}", .{c.suffix}));
        defer gpa.free(stream);
        const eol_bytes = try zeroRunBytes(stream);
        defer gpa.free(eol_bytes);
        const copy = try gpa.alloc(u8, stream.len);
        defer gpa.free(copy);
        var params = c.params(want);
        params.rows = want.height;
        for (1..40) |j| {
            // Overwrite a byte of line data with ones: it can neither hide
            // nor fake an EOL.
            var at = stream.len * j / 40;
            while (at < stream.len and eol_bytes[at]) at += 1;
            if (at == stream.len) continue;
            @memcpy(copy, stream);
            copy[at] = 0xFF;
            const res = try decode(gpa, copy, params);
            defer gpa.free(res.data);
            var bad: usize = 0;
            for (0..want.height) |y| {
                bad += @intFromBool(!rowMatches(want, res.data, params.columns, y, false));
            }
            if (bad > max_bad) {
                std.debug.print("text{s}: byte {d} damaged {d} rows\n", .{ c.suffix, at, bad });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "corrupt fixtures terminate with bounded output" {
    const gpa = testing.allocator;
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/images/ccitt", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    var prng: std.Random.DefaultPrng = .init(0xCC177);
    const rand = prng.random();
    for ([_][]const u8{ "text", "noise", "runs" }) |image| {
        var name_buf: [64]u8 = undefined;
        const pbm_bytes = try readFixture(dir, try std.fmt.bufPrint(&name_buf, "{s}.pbm", .{image}));
        defer gpa.free(pbm_bytes);
        const want = try Pbm.parse(pbm_bytes);
        for (fixture_cases) |c| {
            if (!c.appliesTo(want)) continue;
            const stream = try readFixture(dir, try std.fmt.bufPrint(&name_buf, "{s}{s}", .{ image, c.suffix }));
            defer gpa.free(stream);
            const copy = try gpa.dupe(u8, stream);
            defer gpa.free(copy);
            for (0..60) |_| {
                @memcpy(copy, stream);
                const flips = 1 + rand.uintLessThan(usize, 4);
                for (0..flips) |_| {
                    const i = rand.uintLessThan(usize, copy.len);
                    if (rand.boolean()) {
                        copy[i] ^= @as(u8, 1) << rand.int(u3);
                    } else {
                        copy[i] = rand.int(u8);
                    }
                }
                var params = c.params(want);
                params.rows = if (rand.boolean()) want.height else 0;
                params.black_is_1 = rand.boolean();
                const res = try decodeAny(copy, params);
                gpa.free(res.data);
            }
        }
    }
}

test "random data terminates with bounded output" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x6A3B);
    const rand = prng.random();
    var buf: [600]u8 = undefined;
    const widths = [_]u32{ 1, 2, 7, 8, 9, 63, 200, 1728, 2600, 5000 };
    for (0..3000) |iter| {
        const len = rand.uintLessThan(usize, buf.len + 1);
        const data = buf[0..len];
        switch (iter % 4) {
            // Biased towards the bit patterns that exercise EOL handling and
            // long runs of the shortest codes.
            0 => @memset(data, rand.int(u8)),
            1 => for (data) |*b| {
                b.* = rand.int(u8) & rand.int(u8) & rand.int(u8);
            },
            else => rand.bytes(data),
        }
        const ks = [_]i32{ -1, 0, 1, 4 };
        const params: Params = .{
            .k = ks[rand.uintLessThan(usize, ks.len)],
            .columns = widths[rand.uintLessThan(usize, widths.len)],
            .rows = if (rand.boolean()) 0 else rand.uintLessThan(u32, 100),
            .black_is_1 = rand.boolean(),
            .encoded_byte_align = rand.boolean(),
            .end_of_line = rand.boolean(),
            .end_of_block = rand.boolean(),
            .max_pixels = if (rand.uintLessThan(u8, 4) == 0) 1 << 16 else 1 << 28,
        };
        const res = decodeAny(data, params) catch |err| switch (err) {
            error.ImageTooLarge => continue,
            else => return err,
        };
        gpa.free(res.data);
    }
}

test "large adversarial inputs decode in linear time" {
    const gpa = testing.allocator;
    const data = try gpa.alloc(u8, 200_000);
    defer gpa.free(data);
    var prng: std.Random.DefaultPrng = .init(0x11);
    const rand = prng.random();
    for (0..5) |pattern| {
        for (data, 0..) |*b, i| b.* = switch (pattern) {
            0 => 0x00,
            1 => 0xFF,
            // An EOL with fill every 16 bits.
            2 => if (i % 2 == 0) 0x00 else 0x01,
            // EOLs between zero-length runs (white 0, black 0) that never
            // finish a line, and random bytes.
            3 => ([_]u8{ 0x00, 0x13, 0x50, 0xDC, 0x35, 0x0D, 0xC0 })[i % 7],
            else => if (i % 64 < 2) 0x00 else rand.int(u8),
        };
        for ([_]i32{ -1, 0, 2 }) |k| {
            for ([_]bool{ false, true }) |eol_flag| {
                for ([_]u32{ 8, 1728 }) |columns| {
                    const res = try decodeAny(data, .{ .k = k, .columns = columns, .end_of_line = eol_flag });
                    gpa.free(res.data);
                }
            }
        }
    }
}

test "output is capped by max_pixels when rows is 0" {
    const gpa = testing.allocator;
    // Every 1 bit is a complete all-white Group 4 line (V0).
    const ones: [1000]u8 = @splat(0xFF);
    const res = try decode(gpa, &ones, .{ .k = -1, .columns = 8, .max_pixels = 8 * 100 });
    defer gpa.free(res.data);
    try testing.expectEqual(@as(u32, 100), res.rows);
    const all = try decode(gpa, &ones, .{ .k = -1, .columns = 8 });
    defer gpa.free(all.data);
    try testing.expectEqual(@as(u32, 8000), all.rows);
}
