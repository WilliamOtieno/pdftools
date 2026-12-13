//! MaxiCode (ISO/IEC 16023): 33 rows of 30 hexagonal modules (29 in odd
//! rows, offset half a module) around a bullseye, 144 six-bit codewords.
//! The shortest encodation (a dynamic programme over the five code sets)
//! and the tables follow libzint's backend (see LICENSE beside this file).

const std = @import("std");

pub const columns = 30;
pub const rows = 33;

pub const Error = error{ InvalidData, TooLong };

/// The symbol's modules, row by row, true for a dark one (row r's last
/// module unused when r is odd).
pub const Modules = [rows * columns]bool;

const set_a: u8 = 0x01;
const set_b: u8 = 0x02;
const set_e: u8 = 0x04;
const set_c: u8 = 0x08;
const set_d: u8 = 0x10;

/// Code set states, those with a pad character (A, B, E) first.
const State = enum(u3) { a, b, e, c, d };
const states = 5;

/// Codewords latching from a prior state (column) to a later one (row).
const latch_seq = [states][states][]const u8{
    .{ &.{}, &.{63}, &.{58}, &.{58}, &.{58} },
    .{ &.{63}, &.{}, &.{63}, &.{63}, &.{63} },
    .{ &.{ 62, 62 }, &.{ 62, 62 }, &.{}, &.{ 62, 62 }, &.{ 62, 62 } },
    .{ &.{ 60, 60 }, &.{ 60, 60 }, &.{ 60, 60 }, &.{}, &.{ 60, 60 } },
    .{ &.{ 61, 61 }, &.{ 61, 61 }, &.{ 61, 61 }, &.{ 61, 61 }, &.{} },
};

fn latchLen(later: usize, prior: usize) u32 {
    return @intCast(latch_seq[later][prior].len);
}

/// Ways of encoding characters: nine digits as NS and five codewords, a
/// character in a code set (latched to), or shifted to, or two or three
/// code set A characters after a 2SHA or 3SHA.
const Op = enum(u4) { digits, set_a, set_b, set_e, set_c, set_d, sh_a, sh2_a, sh3_a, sh_b, sh_e, sh_c, sh_d };

fn intake(op: Op) usize {
    return switch (op) {
        .digits => 9,
        .sh2_a => 2,
        .sh3_a => 3,
        else => 1,
    };
}

/// The code set an op's characters come from.
fn opSet(op: Op) u8 {
    return switch (op) {
        .digits => 0,
        .set_a, .sh_a, .sh2_a, .sh3_a => set_a,
        .set_b, .sh_b => set_b,
        .set_e, .sh_e => set_e,
        .set_c, .sh_c => set_c,
        .set_d, .sh_d => set_d,
    };
}

fn isShift(op: Op) bool {
    return @backingInt(op) >= @backingInt(Op.sh_a);
}

/// The ops open in each state (digits apart).
const state_ops = [states][]const Op{
    &.{ .set_a, .sh_b, .sh_e, .sh_c, .sh_d },
    &.{ .set_b, .sh_a, .sh2_a, .sh3_a, .sh_e, .sh_c, .sh_d },
    &.{ .set_e, .sh_c, .sh_d },
    &.{ .set_c, .sh_e, .sh_d },
    &.{ .set_d, .sh_e, .sh_c },
};

fn can(op: Op, ch: u8, run_a: usize) bool {
    return switch (op) {
        .sh2_a => run_a >= 2,
        .sh3_a => run_a >= 3,
        else => code_sets[ch] & opSet(op) != 0,
    };
}

/// A character's value in the code set of `op`, for characters in more
/// than one set.
fn symbolValue(op: Op, ch: u8) u8 {
    const set = opSet(op);
    if (code_sets[ch] == set or set == set_a) return symbol_values[ch];
    if (set == set_b) if (std.mem.indexOfScalar(u8, " ,./:", ch)) |p| return @intCast(47 + p);
    if (set == set_e and ch >= 28 and ch <= 30) return ch + 4;
    return if (ch == ' ') 59 else ch;
}

/// Writes the codewords of `op` for the characters at `src[i..]`, back
/// from `ci`; returns the new `ci`.
fn put(cw: *[144]u8, ci0: usize, src: []const u8, i: usize, op: Op) usize {
    var ci = ci0;
    switch (op) {
        .digits => {
            var v: u32 = 0;
            for (src[i..][0..9]) |c| v = v * 10 + (c - '0');
            var k: usize = 0;
            while (k < 5) : (k += 1) {
                ci -= 1;
                cw[ci] = @intCast(v >> @intCast(6 * k) & 0x3F);
            }
            ci -= 1;
            cw[ci] = 31; // NS
        },
        .sh2_a, .sh3_a => {
            const n = intake(op);
            var k = n;
            while (k > 0) {
                k -= 1;
                ci -= 1;
                cw[ci] = symbolValue(op, src[i + k]);
            }
            ci -= 1;
            cw[ci] = if (n == 2) 56 else 57;
        },
        else => {
            ci -= 1;
            cw[ci] = symbolValue(op, src[i]);
            if (isShift(op)) {
                ci -= 1;
                cw[ci] = switch (op) {
                    .sh_c => 60,
                    .sh_d => 61,
                    .sh_e => 62,
                    else => 59,
                };
            }
        },
    }
    return ci;
}

/// The data codewords of `src` from `cw[start]` up to `cw[end]`, the
/// fewest the code sets allow, then pads.
fn text(a: std.mem.Allocator, cw: *[144]u8, start: usize, end: usize, src: []const u8) (Error || error{OutOfMemory})!void {
    // Ring buffers of the shortest lengths ending in each state, ten
    // characters back at most.
    var best_len: [16][states]u32 = @splat(@splat(0));
    var best_org: [16][states]u8 = @splat(@splat(0));
    const prior = try a.alloc([states]u8, src.len);
    const ops = try a.alloc([states]Op, src.len);
    var run_digits: usize = 0;
    var run_a: usize = 0;
    for (src, 0..) |ch, i| {
        run_digits = if (std.ascii.isDigit(ch)) run_digits + 1 else 0;
        run_a = if (code_sets[ch] & set_a != 0) run_a + 1 else 0;
        const row = &best_len[i & 15];
        for (0..states) |s| {
            var min: u32 = 999999;
            if (run_digits >= 9) {
                // Nothing beats digits.
                const m = (i -% 9) & 15;
                const org = best_org[m][s];
                min = best_len[m][org] + latchLen(s, org) + 6;
                ops[i][s] = .digits;
                prior[i][s] = org;
            } else for (state_ops[s]) |op| {
                if (!can(op, ch, run_a)) continue;
                const m = (i -% intake(op)) & 15;
                const org = best_org[m][s];
                const len = best_len[m][org] + latchLen(s, org) + @as(u32, @intCast(intake(op))) + @intFromBool(isShift(op));
                if (len < min) {
                    min = len;
                    ops[i][s] = op;
                    prior[i][s] = org;
                }
            }
            row[s] = min;
        }
        for (0..states) |s| {
            var org: u8 = 0;
            var org_len = row[0] + latchLen(s, 0);
            for (1..states) |o| {
                const len = row[o] + latchLen(s, o);
                if (len < org_len) {
                    org = @intCast(o);
                    org_len = len;
                }
            }
            best_org[i & 15][s] = org;
        }
    }
    var state: usize = 0;
    var min: u32 = 0;
    if (src.len > 0) {
        const row = best_len[(src.len - 1) & 15];
        min = row[0];
        for (1..states) |s| if (row[s] < min) {
            min = row[s];
            state = s;
        };
    }
    if (start + min > end) return error.TooLong;
    const top = start + min;
    var ci = top;
    const final = state;
    var i = src.len;
    while (i > 0) {
        const pcs = prior[i - 1][state];
        const op = ops[i - 1][state];
        i -= intake(op);
        ci = put(cw, ci, src, i, op);
        if (state != pcs) {
            const seq = latch_seq[state][pcs];
            for (seq) |c| {
                ci -= 1;
                cw[ci] = c;
            }
            state = pcs;
        }
    }
    std.debug.assert(ci == start);
    var p = top;
    // Ending in code set C or D: latch to A for the pads.
    if (p < end and (final == @backingInt(State.c) or final == @backingInt(State.d))) {
        cw[p] = 58;
        p += 1;
    }
    @memset(cw[p..end], if (final == @backingInt(State.e)) 28 else 33);
}

/// The primary message of modes 2 and 3 (a postcode, a country and a
/// class of service) into its ten codewords.
fn primary(cw: *[144]u8, postcode: []const u8, country: u32, service: u32) Error!void {
    var numeric = postcode.len <= 9;
    for (postcode) |c| numeric = numeric and std.ascii.isDigit(c);
    if (numeric) {
        var buf: [9]u8 = @splat('0');
        @memcpy(buf[0..postcode.len], postcode);
        // Annex B: a five-digit United States ZIP code with no "+4" gets
        // zeros for it.
        const pc = buf[0..if (country == 840 and postcode.len == 5) 9 else postcode.len];
        var v: u32 = 0;
        for (pc) |c| v = v * 10 + (c - '0');
        const len: u32 = @intCast(pc.len);
        cw[0] = @intCast((v & 0x03) << 4 | 2);
        cw[1] = @intCast((v & 0xFC) >> 2);
        cw[2] = @intCast((v & 0x3F00) >> 8);
        cw[3] = @intCast((v & 0xFC000) >> 14);
        cw[4] = @intCast((v & 0x3F00000) >> 20);
        cw[5] = @intCast((v & 0x3C000000) >> 26 | (len & 0x03) << 4);
        cw[6] = @intCast((len & 0x3C) >> 2 | (country & 0x03) << 4);
    } else {
        // Six code set A characters, truncated or space-padded.
        var p: [6]u8 = @splat(symbol_values[' ']);
        for (postcode[0..@min(6, postcode.len)], 0..) |c, k| {
            const u = std.ascii.toUpper(c);
            if (u < ' ' or code_sets[u] & set_a == 0) return error.InvalidData;
            p[k] = symbol_values[u];
        }
        cw[0] = (p[5] & 0x03) << 4 | 3;
        cw[1] = (p[4] & 0x03) << 4 | (p[5] & 0x3C) >> 2;
        cw[2] = (p[3] & 0x03) << 4 | (p[4] & 0x3C) >> 2;
        cw[3] = (p[2] & 0x03) << 4 | (p[3] & 0x3C) >> 2;
        cw[4] = (p[1] & 0x03) << 4 | (p[2] & 0x3C) >> 2;
        cw[5] = (p[0] & 0x03) << 4 | (p[1] & 0x3C) >> 2;
        cw[6] = @intCast((p[0] & 0x3C) >> 2 | (country & 0x03) << 4);
    }
    cw[7] = @intCast((country & 0xFC) >> 2);
    cw[8] = @intCast((country & 0x300) >> 8 | (service & 0x0F) << 2);
    cw[9] = @intCast((service & 0x3F0) >> 4);
}

/// A structured carrier message (ISO/IEC 15434 and ANSI MH10.8.3, as UPS
/// labels carry): "[)>" RS "01" GS, a two-digit version, then the
/// postcode, the country and the class of service, each ended by GS.
const Carrier = struct { postcode: []const u8, country: u32, service: u32, rest: []const u8 };

fn carrier(data: []const u8) ?Carrier {
    const head = "[)>\x1e01\x1d";
    if (data.len < head.len + 2 or !std.mem.startsWith(u8, data, head)) return null;
    if (!std.ascii.isDigit(data[7]) or !std.ascii.isDigit(data[8])) return null;
    var it = std.mem.splitScalar(u8, data[9..], 0x1d);
    const postcode = it.next() orelse return null;
    const country = it.next() orelse return null;
    const service = it.next() orelse return null;
    if (postcode.len == 0 or postcode.len > 9 or country.len != 3 or service.len != 3) return null;
    for (country) |c| if (!std.ascii.isDigit(c)) return null;
    for (service) |c| if (!std.ascii.isDigit(c)) return null;
    return .{
        .postcode = postcode,
        .country = std.fmt.parseInt(u32, country, 10) catch return null,
        .service = std.fmt.parseInt(u32, service, 10) catch return null,
        .rest = it.rest(),
    };
}

/// How to encode: `auto` a structured carrier message in mode 2 or 3
/// and anything else in mode 4; `carrier` the same (UPS usCarrier and
/// internationalCarrier); `standard` mode 4; `secure` mode 5 (enhanced
/// error correction).
pub const Mode = enum { auto, carrier, standard, secure };

/// The modules of `data` (bytes, ISO/IEC 8859-1).
pub fn encode(a: std.mem.Allocator, data: []const u8, mode: Mode) (Error || error{OutOfMemory})!*Modules {
    var cw: [144]u8 = @splat(0);
    const secure = mode == .secure;
    // Secondary data codewords: 84 with standard error correction, 68
    // with enhanced.
    const data_len: usize = if (secure) 68 else 84;
    const structured = if (mode == .auto or mode == .carrier) carrier(data) else null;
    if (structured) |m| {
        try primary(&cw, m.postcode, m.country, m.service);
        // The secondary message: the header, then what follows the
        // primary message's fields.
        const sec = try std.mem.concat(a, u8, &.{ data[0..9], m.rest });
        try text(a, &cw, 20, 20 + data_len, sec);
    } else {
        cw[0] = if (secure) 5 else 4;
        try text(a, &cw, 11, 20 + data_len, data);
        // The first nine data codewords end the primary message.
        std.mem.copyForwards(u8, cw[1..10], cw[11..20]);
    }
    // Primary: 10 data and 10 check codewords. Secondary: the data and
    // its check codewords, even and odd ones apart.
    rsCheck(cw[0..10], cw[10..20], 1);
    const ec_len = (124 - data_len) / 2;
    for (0..2) |half| {
        var d: [42]u8 = undefined;
        for (d[0 .. data_len / 2], 0..) |*x, j| x.* = cw[20 + 2 * j + half];
        var e: [28]u8 = undefined;
        rsCheck(d[0 .. data_len / 2], e[0..ec_len], 1);
        for (e[0..ec_len], 0..) |x, j| cw[20 + data_len + 2 * j + half] = x;
    }
    const m = try a.create(Modules);
    for (0..rows) |r| for (0..columns) |c| {
        const seq = @as(usize, grid[r * columns + c]) + 5;
        const block = seq / 6;
        m[r * columns + c] = block != 0 and (cw[block - 1] >> @intCast(5 - seq % 6)) & 1 == 1;
    };
    // Orientation modules.
    for ([_][2]u8{ .{ 0, 28 }, .{ 0, 29 }, .{ 9, 10 }, .{ 9, 11 }, .{ 10, 11 }, .{ 15, 7 }, .{ 16, 8 }, .{ 16, 20 }, .{ 17, 20 }, .{ 22, 10 }, .{ 23, 10 }, .{ 22, 17 }, .{ 23, 17 } }) |rc| {
        m[@as(usize, rc[0]) * columns + rc[1]] = true;
    }
    return m;
}

/// Reed-Solomon check codewords over GF(64) (x^6 + x + 1), the
/// generator's roots a^first .. a^(first + n - 1).
fn rsCheck(data: []const u8, out: []u8, first: u32) void {
    const t = comptime blk: {
        var exp: [126]u8 = undefined;
        var log: [64]u8 = @splat(0);
        var x: u32 = 1;
        for (0..63) |i| {
            exp[i] = x;
            exp[i + 63] = x;
            log[x] = i;
            x <<= 1;
            if (x & 64 != 0) x ^= 0x43;
        }
        break :blk .{ .exp = exp, .log = log };
    };
    const mul = struct {
        fn f(x: u8, y: u8) u8 {
            if (x == 0 or y == 0) return 0;
            return t.exp[@as(usize, t.log[x]) + t.log[y]];
        }
    }.f;
    const n = out.len;
    // The generator, highest degree first after its leading 1.
    var g: [28]u8 = @splat(0);
    g[n - 1] = 1;
    var root: u8 = t.exp[first];
    for (0..n) |_| {
        for (0..n) |j| {
            g[j] = mul(g[j], root);
            if (j + 1 < n) g[j] ^= g[j + 1];
        }
        root = mul(root, 2);
    }
    @memset(out, 0);
    for (data) |b| {
        const f = b ^ out[0];
        std.mem.copyForwards(u8, out[0 .. n - 1], out[1..n]);
        out[n - 1] = 0;
        for (g[0..n], 0..) |c, i| out[i] ^= mul(c, f);
    }
}

/// Per module, row by row (33 rows of 30), the bit of the symbol it
/// shows: codeword (n + 5) / 6 - 1, bit 5 - (n + 5) % 6 from the right;
/// 0 for the bullseye and orientation modules (ISO/IEC 16023 figure 5).
const grid = [990]u16{
    122, 121, 128, 127, 134, 133, 140, 139, 146, 145, 152, 151, 158, 157, 164,
    163, 170, 169, 176, 175, 182, 181, 188, 187, 194, 193, 200, 199, 0,   0,
    124, 123, 130, 129, 136, 135, 142, 141, 148, 147, 154, 153, 160, 159, 166,
    165, 172, 171, 178, 177, 184, 183, 190, 189, 196, 195, 202, 201, 817, 0,
    126, 125, 132, 131, 138, 137, 144, 143, 150, 149, 156, 155, 162, 161, 168,
    167, 174, 173, 180, 179, 186, 185, 192, 191, 198, 197, 204, 203, 819, 818,
    284, 283, 278, 277, 272, 271, 266, 265, 260, 259, 254, 253, 248, 247, 242,
    241, 236, 235, 230, 229, 224, 223, 218, 217, 212, 211, 206, 205, 820, 0,
    286, 285, 280, 279, 274, 273, 268, 267, 262, 261, 256, 255, 250, 249, 244,
    243, 238, 237, 232, 231, 226, 225, 220, 219, 214, 213, 208, 207, 822, 821,
    288, 287, 282, 281, 276, 275, 270, 269, 264, 263, 258, 257, 252, 251, 246,
    245, 240, 239, 234, 233, 228, 227, 222, 221, 216, 215, 210, 209, 823, 0,
    290, 289, 296, 295, 302, 301, 308, 307, 314, 313, 320, 319, 326, 325, 332,
    331, 338, 337, 344, 343, 350, 349, 356, 355, 362, 361, 368, 367, 825, 824,
    292, 291, 298, 297, 304, 303, 310, 309, 316, 315, 322, 321, 328, 327, 334,
    333, 340, 339, 346, 345, 352, 351, 358, 357, 364, 363, 370, 369, 826, 0,
    294, 293, 300, 299, 306, 305, 312, 311, 318, 317, 324, 323, 330, 329, 336,
    335, 342, 341, 348, 347, 354, 353, 360, 359, 366, 365, 372, 371, 828, 827,
    410, 409, 404, 403, 398, 397, 392, 391, 80,  79,  0,   0,   14,  13,  38,
    37,  3,   0,   45,  44,  110, 109, 386, 385, 380, 379, 374, 373, 829, 0,
    412, 411, 406, 405, 400, 399, 394, 393, 82,  81,  41,  0,   16,  15,  40,
    39,  4,   0,   0,   46,  112, 111, 388, 387, 382, 381, 376, 375, 831, 830,
    414, 413, 408, 407, 402, 401, 396, 395, 84,  83,  42,  0,   0,   0,   0,
    0,   6,   5,   48,  47,  114, 113, 390, 389, 384, 383, 378, 377, 832, 0,
    416, 415, 422, 421, 428, 427, 104, 103, 56,  55,  17,  0,   0,   0,   0,
    0,   0,   0,   21,  20,  86,  85,  434, 433, 440, 439, 446, 445, 834, 833,
    418, 417, 424, 423, 430, 429, 106, 105, 58,  57,  0,   0,   0,   0,   0,
    0,   0,   0,   23,  22,  88,  87,  436, 435, 442, 441, 448, 447, 835, 0,
    420, 419, 426, 425, 432, 431, 108, 107, 60,  59,  0,   0,   0,   0,   0,
    0,   0,   0,   0,   24,  90,  89,  438, 437, 444, 443, 450, 449, 837, 836,
    482, 481, 476, 475, 470, 469, 49,  0,   31,  0,   0,   0,   0,   0,   0,
    0,   0,   0,   0,   1,   54,  53,  464, 463, 458, 457, 452, 451, 838, 0,
    484, 483, 478, 477, 472, 471, 50,  0,   0,   0,   0,   0,   0,   0,   0,
    0,   0,   0,   0,   0,   0,   0,   466, 465, 460, 459, 454, 453, 840, 839,
    486, 485, 480, 479, 474, 473, 52,  51,  32,  0,   0,   0,   0,   0,   0,
    0,   0,   0,   0,   2,   0,   43,  468, 467, 462, 461, 456, 455, 841, 0,
    488, 487, 494, 493, 500, 499, 98,  97,  62,  61,  0,   0,   0,   0,   0,
    0,   0,   0,   0,   27,  92,  91,  506, 505, 512, 511, 518, 517, 843, 842,
    490, 489, 496, 495, 502, 501, 100, 99,  64,  63,  0,   0,   0,   0,   0,
    0,   0,   0,   29,  28,  94,  93,  508, 507, 514, 513, 520, 519, 844, 0,
    492, 491, 498, 497, 504, 503, 102, 101, 66,  65,  18,  0,   0,   0,   0,
    0,   0,   0,   19,  30,  96,  95,  510, 509, 516, 515, 522, 521, 846, 845,
    560, 559, 554, 553, 548, 547, 542, 541, 74,  73,  33,  0,   0,   0,   0,
    0,   0,   11,  68,  67,  116, 115, 536, 535, 530, 529, 524, 523, 847, 0,
    562, 561, 556, 555, 550, 549, 544, 543, 76,  75,  0,   0,   8,   7,   36,
    35,  12,  0,   70,  69,  118, 117, 538, 537, 532, 531, 526, 525, 849, 848,
    564, 563, 558, 557, 552, 551, 546, 545, 78,  77,  0,   34,  10,  9,   26,
    25,  0,   0,   72,  71,  120, 119, 540, 539, 534, 533, 528, 527, 850, 0,
    566, 565, 572, 571, 578, 577, 584, 583, 590, 589, 596, 595, 602, 601, 608,
    607, 614, 613, 620, 619, 626, 625, 632, 631, 638, 637, 644, 643, 852, 851,
    568, 567, 574, 573, 580, 579, 586, 585, 592, 591, 598, 597, 604, 603, 610,
    609, 616, 615, 622, 621, 628, 627, 634, 633, 640, 639, 646, 645, 853, 0,
    570, 569, 576, 575, 582, 581, 588, 587, 594, 593, 600, 599, 606, 605, 612,
    611, 618, 617, 624, 623, 630, 629, 636, 635, 642, 641, 648, 647, 855, 854,
    728, 727, 722, 721, 716, 715, 710, 709, 704, 703, 698, 697, 692, 691, 686,
    685, 680, 679, 674, 673, 668, 667, 662, 661, 656, 655, 650, 649, 856, 0,
    730, 729, 724, 723, 718, 717, 712, 711, 706, 705, 700, 699, 694, 693, 688,
    687, 682, 681, 676, 675, 670, 669, 664, 663, 658, 657, 652, 651, 858, 857,
    732, 731, 726, 725, 720, 719, 714, 713, 708, 707, 702, 701, 696, 695, 690,
    689, 684, 683, 678, 677, 672, 671, 666, 665, 660, 659, 654, 653, 859, 0,
    734, 733, 740, 739, 746, 745, 752, 751, 758, 757, 764, 763, 770, 769, 776,
    775, 782, 781, 788, 787, 794, 793, 800, 799, 806, 805, 812, 811, 861, 860,
    736, 735, 742, 741, 748, 747, 754, 753, 760, 759, 766, 765, 772, 771, 778,
    777, 784, 783, 790, 789, 796, 795, 802, 801, 808, 807, 814, 813, 862, 0,
    738, 737, 744, 743, 750, 749, 756, 755, 762, 761, 768, 767, 774, 773, 780,
    779, 786, 785, 792, 791, 798, 797, 804, 803, 810, 809, 816, 815, 864, 863,
};

/// Per byte, the code sets that have it: A 1, B 2, E 4, C 8, D 16
/// (annex A).
const code_sets = [256]u8{
    0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x05, 0x04, 0x04,
    0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x1F, 0x1F, 0x1F, 0x04,
    0x1F, 0x02, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x03, 0x01, 0x03, 0x03,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x03, 0x02, 0x02, 0x02, 0x02, 0x02,
    0x02, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x02, 0x02, 0x02, 0x02, 0x02,
    0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02,
    0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02,
    0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10,
    0x10, 0x10, 0x10, 0x10, 0x10, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04,
    0x04, 0x10, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x10, 0x04, 0x08, 0x10, 0x08, 0x04, 0x04, 0x10,
    0x10, 0x08, 0x08, 0x08, 0x10, 0x08, 0x04, 0x10, 0x10, 0x08, 0x08, 0x10, 0x08, 0x08, 0x08, 0x10,
    0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08,
    0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08,
    0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10,
    0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10,
};

/// Per byte, its value in its code set (code set A for those in more
/// than one).
const symbol_values = [256]u8{
    0,  1,  2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12, 0,  14, 15,
    16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 30, 28, 29, 30, 35,
    32, 53, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47,
    48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 37, 38, 39, 40, 41,
    52, 1,  2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12, 13, 14, 15,
    16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 42, 43, 44, 45, 46,
    0,  1,  2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12, 13, 14, 15,
    16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 32, 54, 34, 35, 36,
    48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 47, 48, 49, 50, 51, 52,
    53, 54, 55, 56, 57, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 36,
    37, 37, 38, 39, 40, 41, 42, 43, 38, 44, 37, 39, 38, 45, 46, 40,
    41, 39, 40, 41, 42, 42, 47, 43, 44, 43, 44, 45, 45, 46, 47, 46,
    0,  1,  2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12, 13, 14, 15,
    16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 32, 33, 34, 35, 36,
    0,  1,  2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12, 13, 14, 15,
    16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 32, 33, 34, 35, 36,
};
