//! DES and triple DES (FIPS 46-3, NIST SP 800-67) block decryption and
//! encryption, for reading keys that older tools encrypted with
//! DES-EDE3-CBC or DES-CBC. Not constant time, and only ever used on keys
//! the user supplies.

const std = @import("std");

pub const block_len = 8;

const ip = [64]u8{
    58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4,
    62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
    57, 49, 41, 33, 25, 17, 9,  1, 59, 51, 43, 35, 27, 19, 11, 3,
    61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
};

const fp = [64]u8{
    40, 8, 48, 16, 56, 24, 64, 32, 39, 7, 47, 15, 55, 23, 63, 31,
    38, 6, 46, 14, 54, 22, 62, 30, 37, 5, 45, 13, 53, 21, 61, 29,
    36, 4, 44, 12, 52, 20, 60, 28, 35, 3, 43, 11, 51, 19, 59, 27,
    34, 2, 42, 10, 50, 18, 58, 26, 33, 1, 41, 9,  49, 17, 57, 25,
};

const expansion = [48]u8{
    32, 1,  2,  3,  4,  5,  4,  5,  6,  7,  8,  9,
    8,  9,  10, 11, 12, 13, 12, 13, 14, 15, 16, 17,
    16, 17, 18, 19, 20, 21, 20, 21, 22, 23, 24, 25,
    24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1,
};

const perm = [32]u8{
    16, 7, 20, 21, 29, 12, 28, 17, 1,  15, 23, 26, 5,  18, 31, 10,
    2,  8, 24, 14, 32, 27, 3,  9,  19, 13, 30, 6,  22, 11, 4,  25,
};

const pc1 = [56]u8{
    57, 49, 41, 33, 25, 17, 9,  1,  58, 50, 42, 34, 26, 18,
    10, 2,  59, 51, 43, 35, 27, 19, 11, 3,  60, 52, 44, 36,
    63, 55, 47, 39, 31, 23, 15, 7,  62, 54, 46, 38, 30, 22,
    14, 6,  61, 53, 45, 37, 29, 21, 13, 5,  28, 20, 12, 4,
};

const pc2 = [48]u8{
    14, 17, 11, 24, 1,  5,  3,  28, 15, 6,  21, 10,
    23, 19, 12, 4,  26, 8,  16, 7,  27, 20, 13, 2,
    41, 52, 31, 37, 47, 55, 30, 40, 51, 45, 33, 48,
    44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32,
};

const shifts = [16]u5{ 1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1 };

const sboxes = [8][64]u8{
    .{
        14, 4,  13, 1, 2,  15, 11, 8,  3,  10, 6,  12, 5,  9,  0, 7,
        0,  15, 7,  4, 14, 2,  13, 1,  10, 6,  12, 11, 9,  5,  3, 8,
        4,  1,  14, 8, 13, 6,  2,  11, 15, 12, 9,  7,  3,  10, 5, 0,
        15, 12, 8,  2, 4,  9,  1,  7,  5,  11, 3,  14, 10, 0,  6, 13,
    },
    .{
        15, 1,  8,  14, 6,  11, 3,  4,  9,  7, 2,  13, 12, 0, 5,  10,
        3,  13, 4,  7,  15, 2,  8,  14, 12, 0, 1,  10, 6,  9, 11, 5,
        0,  14, 7,  11, 10, 4,  13, 1,  5,  8, 12, 6,  9,  3, 2,  15,
        13, 8,  10, 1,  3,  15, 4,  2,  11, 6, 7,  12, 0,  5, 14, 9,
    },
    .{
        10, 0,  9,  14, 6, 3,  15, 5,  1,  13, 12, 7,  11, 4,  2,  8,
        13, 7,  0,  9,  3, 4,  6,  10, 2,  8,  5,  14, 12, 11, 15, 1,
        13, 6,  4,  9,  8, 15, 3,  0,  11, 1,  2,  12, 5,  10, 14, 7,
        1,  10, 13, 0,  6, 9,  8,  7,  4,  15, 14, 3,  11, 5,  2,  12,
    },
    .{
        7,  13, 14, 3, 0,  6,  9,  10, 1,  2, 8, 5,  11, 12, 4,  15,
        13, 8,  11, 5, 6,  15, 0,  3,  4,  7, 2, 12, 1,  10, 14, 9,
        10, 6,  9,  0, 12, 11, 7,  13, 15, 1, 3, 14, 5,  2,  8,  4,
        3,  15, 0,  6, 10, 1,  13, 8,  9,  4, 5, 11, 12, 7,  2,  14,
    },
    .{
        2,  12, 4,  1,  7,  10, 11, 6,  8,  5,  3,  15, 13, 0, 14, 9,
        14, 11, 2,  12, 4,  7,  13, 1,  5,  0,  15, 10, 3,  9, 8,  6,
        4,  2,  1,  11, 10, 13, 7,  8,  15, 9,  12, 5,  6,  3, 0,  14,
        11, 8,  12, 7,  1,  14, 2,  13, 6,  15, 0,  9,  10, 4, 5,  3,
    },
    .{
        12, 1,  10, 15, 9, 2,  6,  8,  0,  13, 3,  4,  14, 7,  5,  11,
        10, 15, 4,  2,  7, 12, 9,  5,  6,  1,  13, 14, 0,  11, 3,  8,
        9,  14, 15, 5,  2, 8,  12, 3,  7,  0,  4,  10, 1,  13, 11, 6,
        4,  3,  2,  12, 9, 5,  15, 10, 11, 14, 1,  7,  6,  0,  8,  13,
    },
    .{
        4,  11, 2,  14, 15, 0, 8,  13, 3,  12, 9, 7,  5,  10, 6, 1,
        13, 0,  11, 7,  4,  9, 1,  10, 14, 3,  5, 12, 2,  15, 8, 6,
        1,  4,  11, 13, 12, 3, 7,  14, 10, 15, 6, 8,  0,  5,  9, 2,
        6,  11, 13, 8,  1,  4, 10, 7,  9,  5,  0, 15, 14, 2,  3, 12,
    },
    .{
        13, 2,  8,  4, 6,  15, 11, 1,  10, 9,  3,  14, 5,  0,  12, 7,
        1,  15, 13, 8, 10, 3,  7,  4,  12, 5,  6,  11, 0,  14, 9,  2,
        7,  11, 4,  1, 9,  12, 14, 2,  0,  6,  10, 13, 15, 3,  5,  8,
        2,  1,  14, 7, 4,  10, 8,  13, 15, 12, 9,  0,  3,  5,  6,  11,
    },
};

/// Bits of `x` (an `n`-bit value, bit 1 the most significant) picked in the
/// order of `table`.
fn permute(x: u64, n: u7, table: []const u8) u64 {
    var out: u64 = 0;
    for (table) |p| out = (out << 1) | ((x >> @intCast(n - p)) & 1);
    return out;
}

fn feistel(r: u32, k: u64) u32 {
    const e = permute(r, 32, &expansion) ^ k;
    var s: u32 = 0;
    for (0..8) |i| {
        const b: u6 = @truncate(e >> @intCast(42 - 6 * i));
        const row = (b >> 4 & 2) | (b & 1);
        const col = (b >> 1) & 0xF;
        s = (s << 4) | sboxes[i][@as(usize, row) * 16 + col];
    }
    return @intCast(permute(s, 32, &perm));
}

/// Single DES with its 16 round keys.
pub const Des = struct {
    subkeys: [16]u64,

    pub fn init(key: [8]u8) Des {
        const k56 = permute(std.mem.readInt(u64, &key, .big), 64, &pc1);
        var c: u28 = @truncate(k56 >> 28);
        var d: u28 = @truncate(k56);
        var out: Des = .{ .subkeys = undefined };
        for (&out.subkeys, shifts) |*sk, s| {
            c = std.math.rotl(u28, c, s);
            d = std.math.rotl(u28, d, s);
            sk.* = permute((@as(u64, c) << 28) | d, 56, &pc2);
        }
        return out;
    }

    fn crypt(des: Des, block: u64, decrypt: bool) u64 {
        const x = permute(block, 64, &ip);
        var l: u32 = @truncate(x >> 32);
        var r: u32 = @truncate(x);
        for (0..16) |i| {
            const k = des.subkeys[if (decrypt) 15 - i else i];
            const next = l ^ feistel(r, k);
            l = r;
            r = next;
        }
        return permute((@as(u64, r) << 32) | l, 64, &fp);
    }

    pub fn encryptBlock(des: Des, block: *[8]u8) void {
        std.mem.writeInt(u64, block, des.crypt(std.mem.readInt(u64, block, .big), false), .big);
    }

    pub fn decryptBlock(des: Des, block: *[8]u8) void {
        std.mem.writeInt(u64, block, des.crypt(std.mem.readInt(u64, block, .big), true), .big);
    }

    pub fn deinit(des: *Des) void {
        std.crypto.secureZero(u64, &des.subkeys);
    }
};

/// Triple DES, encrypt-decrypt-encrypt with three keys (a 16-byte key is
/// the two-key variant, K3 = K1).
pub const TripleDes = struct {
    k: [3]Des,

    pub fn init(key: []const u8) TripleDes {
        std.debug.assert(key.len == 16 or key.len == 24);
        const k3 = if (key.len == 24) key[16..24] else key[0..8];
        return .{ .k = .{ Des.init(key[0..8].*), Des.init(key[8..16].*), Des.init(k3.*) } };
    }

    pub fn encryptBlock(t: TripleDes, block: *[8]u8) void {
        t.k[0].encryptBlock(block);
        t.k[1].decryptBlock(block);
        t.k[2].encryptBlock(block);
    }

    pub fn decryptBlock(t: TripleDes, block: *[8]u8) void {
        t.k[2].decryptBlock(block);
        t.k[1].encryptBlock(block);
        t.k[0].decryptBlock(block);
    }

    pub fn deinit(t: *TripleDes) void {
        for (&t.k) |*k| k.deinit();
    }
};

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

test "DES known answers" {
    const t = std.testing;
    // The worked example of FIPS 46 tutorials, and a NIST SP 800-17 vector.
    var b = hex("0123456789ABCDEF");
    const des = Des.init(hex("133457799BBCDFF1"));
    des.encryptBlock(&b);
    try t.expectEqualSlices(u8, &hex("85E813540F0AB405"), &b);
    des.decryptBlock(&b);
    try t.expectEqualSlices(u8, &hex("0123456789ABCDEF"), &b);
    var z = hex("0000000000000000");
    Des.init(hex("0101010101010101")).encryptBlock(&z);
    try t.expectEqualSlices(u8, &hex("8CA64DE9C1B123A7"), &z);
}

test "triple DES known answers" {
    const t = std.testing;
    // openssl enc -des-ede3 -nopad -K 0123456789abcdef23456789abcdef01456789abcdef0123
    var b = "The qufc".*;
    var three = TripleDes.init(&hex("0123456789abcdef23456789abcdef01456789abcdef0123"));
    defer three.deinit();
    three.encryptBlock(&b);
    try t.expectEqualSlices(u8, &hex("a826fd8ce53b855f"), &b);
    three.decryptBlock(&b);
    try t.expectEqualStrings("The qufc", &b);
}
