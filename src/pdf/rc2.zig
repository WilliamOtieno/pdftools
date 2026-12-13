//! RC2 (RFC 2268) block decryption, for PKCS #12 files that older tools
//! and Windows write with pbeWithSHAAnd40BitRC2-CBC. Encryption is here
//! only for the tests.

const std = @import("std");

pub const block_len = 8;

const pi_table = [256]u8{
    0xd9, 0x78, 0xf9, 0xc4, 0x19, 0xdd, 0xb5, 0xed, 0x28, 0xe9, 0xfd, 0x79, 0x4a, 0xa0, 0xd8, 0x9d,
    0xc6, 0x7e, 0x37, 0x83, 0x2b, 0x76, 0x53, 0x8e, 0x62, 0x4c, 0x64, 0x88, 0x44, 0x8b, 0xfb, 0xa2,
    0x17, 0x9a, 0x59, 0xf5, 0x87, 0xb3, 0x4f, 0x13, 0x61, 0x45, 0x6d, 0x8d, 0x09, 0x81, 0x7d, 0x32,
    0xbd, 0x8f, 0x40, 0xeb, 0x86, 0xb7, 0x7b, 0x0b, 0xf0, 0x95, 0x21, 0x22, 0x5c, 0x6b, 0x4e, 0x82,
    0x54, 0xd6, 0x65, 0x93, 0xce, 0x60, 0xb2, 0x1c, 0x73, 0x56, 0xc0, 0x14, 0xa7, 0x8c, 0xf1, 0xdc,
    0x12, 0x75, 0xca, 0x1f, 0x3b, 0xbe, 0xe4, 0xd1, 0x42, 0x3d, 0xd4, 0x30, 0xa3, 0x3c, 0xb6, 0x26,
    0x6f, 0xbf, 0x0e, 0xda, 0x46, 0x69, 0x07, 0x57, 0x27, 0xf2, 0x1d, 0x9b, 0xbc, 0x94, 0x43, 0x03,
    0xf8, 0x11, 0xc7, 0xf6, 0x90, 0xef, 0x3e, 0xe7, 0x06, 0xc3, 0xd5, 0x2f, 0xc8, 0x66, 0x1e, 0xd7,
    0x08, 0xe8, 0xea, 0xde, 0x80, 0x52, 0xee, 0xf7, 0x84, 0xaa, 0x72, 0xac, 0x35, 0x4d, 0x6a, 0x2a,
    0x96, 0x1a, 0xd2, 0x71, 0x5a, 0x15, 0x49, 0x74, 0x4b, 0x9f, 0xd0, 0x5e, 0x04, 0x18, 0xa4, 0xec,
    0xc2, 0xe0, 0x41, 0x6e, 0x0f, 0x51, 0xcb, 0xcc, 0x24, 0x91, 0xaf, 0x50, 0xa1, 0xf4, 0x70, 0x39,
    0x99, 0x7c, 0x3a, 0x85, 0x23, 0xb8, 0xb4, 0x7a, 0xfc, 0x02, 0x36, 0x5b, 0x25, 0x55, 0x97, 0x31,
    0x2d, 0x5d, 0xfa, 0x98, 0xe3, 0x8a, 0x92, 0xae, 0x05, 0xdf, 0x29, 0x10, 0x67, 0x6c, 0xba, 0xc9,
    0xd3, 0x00, 0xe6, 0xcf, 0xe1, 0x9e, 0xa8, 0x2c, 0x63, 0x16, 0x01, 0x3f, 0x58, 0xe2, 0x89, 0xa9,
    0x0d, 0x38, 0x34, 0x1b, 0xab, 0x33, 0xff, 0xb0, 0xbb, 0x48, 0x0c, 0x5f, 0xb9, 0xb1, 0xcd, 0x2e,
    0xc5, 0xf3, 0xdb, 0x47, 0xe5, 0xa5, 0x9c, 0x77, 0x0a, 0xa6, 0x20, 0x68, 0xfe, 0x7f, 0xc1, 0xad,
};

const rot = [4]u4{ 1, 2, 3, 5 };

pub const Rc2 = struct {
    k: [64]u16,

    /// `key` of 1 to 128 bytes; `effective_bits` (1 to 1024) as the
    /// algorithm's parameters give it (40 for the PKCS #12 40-bit cipher).
    pub fn init(key: []const u8, effective_bits: u11) Rc2 {
        std.debug.assert(key.len >= 1 and key.len <= 128 and effective_bits >= 1 and effective_bits <= 1024);
        var l: [128]u8 = @splat(0);
        defer std.crypto.secureZero(u8, &l);
        @memcpy(l[0..key.len], key);
        const t8: usize = (@as(usize, effective_bits) + 7) / 8;
        const tm: u8 = @intCast(@as(u16, 255) % (@as(u16, 1) << @intCast(8 + @as(usize, effective_bits) - 8 * t8)));
        for (key.len..128) |i| l[i] = pi_table[l[i - 1] +% l[i - key.len]];
        l[128 - t8] = pi_table[l[128 - t8] & tm];
        var i: usize = 128 - t8;
        while (i > 0) {
            i -= 1;
            l[i] = pi_table[l[i + 1] ^ l[i + t8]];
        }
        var out: Rc2 = .{ .k = undefined };
        for (&out.k, 0..) |*w, j| w.* = std.mem.readInt(u16, l[2 * j ..][0..2], .little);
        return out;
    }

    pub fn deinit(c: *Rc2) void {
        std.crypto.secureZero(u16, &c.k);
    }

    pub fn decryptBlock(c: Rc2, block: *[8]u8) void {
        var r: [4]u16 = undefined;
        for (&r, 0..) |*w, i| w.* = std.mem.readInt(u16, block[2 * i ..][0..2], .little);
        var j: usize = 64;
        for (0..16) |round| {
            // 5 mixing rounds, a mashing round, 6, a mashing round, 5 (reversed).
            if (round == 5 or round == 11) {
                var i: usize = 4;
                while (i > 0) {
                    i -= 1;
                    r[i] -%= c.k[r[(i + 3) % 4] & 63];
                }
            }
            var i: usize = 4;
            while (i > 0) {
                i -= 1;
                j -= 1;
                r[i] = std.math.rotr(u16, r[i], rot[i]);
                r[i] -%= c.k[j] +% (r[(i + 3) % 4] & r[(i + 2) % 4]) +% (~r[(i + 3) % 4] & r[(i + 1) % 4]);
            }
        }
        for (r, 0..) |w, i| std.mem.writeInt(u16, block[2 * i ..][0..2], w, .little);
    }

    pub fn encryptBlock(c: Rc2, block: *[8]u8) void {
        var r: [4]u16 = undefined;
        for (&r, 0..) |*w, i| w.* = std.mem.readInt(u16, block[2 * i ..][0..2], .little);
        var j: usize = 0;
        for (0..16) |round| {
            if (round == 5 or round == 11) {
                for (0..4) |i| r[i] +%= c.k[r[(i + 3) % 4] & 63];
            }
            for (0..4) |i| {
                r[i] +%= c.k[j] +% (r[(i + 3) % 4] & r[(i + 2) % 4]) +% (~r[(i + 3) % 4] & r[(i + 1) % 4]);
                j += 1;
                r[i] = std.math.rotl(u16, r[i], rot[i]);
            }
        }
        for (r, 0..) |w, i| std.mem.writeInt(u16, block[2 * i ..][0..2], w, .little);
    }
};

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

test "RC2 known answers (RFC 2268 section 5, openssl)" {
    const t = std.testing;
    const cases = [_]struct { key: []const u8, bits: u11, plain: [8]u8, cipher: [8]u8 }{
        .{ .key = &hex("0000000000000000"), .bits = 63, .plain = hex("0000000000000000"), .cipher = hex("ebb773f993278eff") },
        .{ .key = &hex("ffffffffffffffff"), .bits = 64, .plain = hex("ffffffffffffffff"), .cipher = hex("278b27e42e2f0d49") },
        .{ .key = &hex("3000000000000000"), .bits = 64, .plain = hex("1000000000000001"), .cipher = hex("30649edf9be7d2c2") },
        .{ .key = &hex("88"), .bits = 64, .plain = hex("0000000000000000"), .cipher = hex("61a8a244adacccf0") },
        .{ .key = &hex("88bca90e90875a7f0f79c384627bafb2"), .bits = 128, .plain = hex("0000000000000000"), .cipher = hex("2269552ab0f85ca6") },
        // openssl enc -rc2-40-cbc -nopad -K 88bca90e90 -iv 0000000000000000
        .{ .key = &hex("88bca90e90"), .bits = 40, .plain = hex("0000000000000000"), .cipher = hex("116a3d8017ae1fd8") },
    };
    for (cases) |c| {
        var rc2 = Rc2.init(c.key, c.bits);
        defer rc2.deinit();
        var b = c.plain;
        rc2.encryptBlock(&b);
        try t.expectEqualSlices(u8, &c.cipher, &b);
        rc2.decryptBlock(&b);
        try t.expectEqualSlices(u8, &c.plain, &b);
    }
}
